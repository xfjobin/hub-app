import Combine
import SwiftUI
import UIKit

// PC Remote, part 3: the live picture of the PC and the touch controls on it.
//
// Trackpad mode (default): drag one finger to move the pointer, tap to click, two-finger tap to
//   right-click, hold then drag to drag (select text, move a window), two fingers to scroll,
//   pinch to zoom (the view follows the pointer).
// Direct mode: tap where you want to click, hold to right-click, hold then drag to drag,
//   two fingers to scroll, pinch to zoom, one finger moves the view when zoomed in.

struct RemoteSurface: UIViewRepresentable {
    @ObservedObject var model: RemoteModel

    func makeUIView(context: Context) -> RemoteCanvas { RemoteCanvas(model: model) }

    func updateUIView(_ v: RemoteCanvas, context: Context) {
        v.mode = model.mode
    }
}

final class RemoteCanvas: UIView, UIGestureRecognizerDelegate {
    private unowned let model: RemoteModel
    var mode: RemoteModel.Mode = .trackpad {
        didSet { if mode != oldValue { cursorView.isHidden = false; layoutContent() } }
    }

    private let baseView = UIImageView()
    private let detailView = UIImageView()
    private let cursorView = PointerView(frame: CGRect(x: 0, y: 0, width: 22, height: 30))
    private let emptyLabel = UILabel()
    private var bag = Set<AnyCancellable>()

    private var box = CGRect.zero        // the screen area the base picture shows (real pixels)
    private var detailBox = CGRect.zero
    private var cursor = CGPoint.zero
    private var zoom: CGFloat = 1
    private var offset = CGPoint.zero    // where the box's top-left corner is drawn, in view points
    private var lastSize = CGSize.zero
    /// The parts of the view under the bars and the keyboard. The picture fits and pans inside the rest.
    private var insets = UIEdgeInsets.zero
    private var freeRect: CGRect {
        let r = bounds.inset(by: insets)
        return r.width > 40 && r.height > 40 ? r : bounds
    }
    /// Where the picture fits at normal size: the free area in portrait; the whole view in
    /// landscape, where the bars float over the picture (panning still reaches every edge).
    /// The picture fits between the bars, so nothing is hidden until you zoom in.
    private var fitArea: CGRect { freeRect }

    private var longPress: UILongPressGestureRecognizer!
    private var pressStart = CGPoint.zero
    private var pressLast = CGPoint.zero
    private var pressDragging = false
    private var scrollRest = CGPoint.zero

    init(model: RemoteModel) {
        self.model = model
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        for v in [baseView, detailView] {
            v.contentMode = .scaleToFill
            v.layer.magnificationFilter = .linear
            v.layer.minificationFilter = .trilinear
            addSubview(v)
        }
        detailView.isHidden = true
        addSubview(cursorView)
        emptyLabel.text = "Connecting to your PC…"
        emptyLabel.textColor = UIColor(white: 1, alpha: 0.5)
        emptyLabel.font = .preferredFont(forTextStyle: .subheadline)
        emptyLabel.textAlignment = .center
        addSubview(emptyLabel)
        setUpGestures()

        model.frames.receive(on: DispatchQueue.main).sink { [weak self] in self?.show($0) }.store(in: &bag)
        model.cursor.receive(on: DispatchQueue.main).sink { [weak self] p in
            guard let self else { return }
            self.cursor = p
            self.placeCursor()
        }.store(in: &bag)
        model.zoomReset.receive(on: DispatchQueue.main).sink { [weak self] in self?.setZoom(1, at: nil) }.store(in: &bag)
        model.zoomFill.receive(on: DispatchQueue.main).sink { [weak self] in self?.fill() }.store(in: &bag)
        model.showPointer.receive(on: DispatchQueue.main).sink { [weak self] in self?.centerOnPointer() }.store(in: &bag)
        model.$freeArea.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.updateInsets() }.store(in: &bag)
        model.visibleRegion = { [weak self] in self?.visibleRegion() }
        if let f = model.lastFrame { show(f) }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - mapping between the view (points) and the PC screen (pixels)

    private var fitScale: CGFloat {
        guard box.width > 0, box.height > 0, bounds.width > 0 else { return 1 }
        let f = fitArea
        return min(f.width / box.width, f.height / box.height)
    }

    private var scale: CGFloat { fitScale * zoom }

    func toView(_ p: CGPoint) -> CGPoint {
        CGPoint(x: offset.x + (p.x - box.minX) * scale, y: offset.y + (p.y - box.minY) * scale)
    }

    func toScreen(_ v: CGPoint) -> CGPoint {
        CGPoint(x: box.minX + (v.x - offset.x) / scale, y: box.minY + (v.y - offset.y) / scale)
    }

    private func viewRect(_ r: CGRect) -> CGRect {
        let a = toView(r.origin)
        return CGRect(x: a.x, y: a.y, width: r.width * scale, height: r.height * scale)
    }

    func visibleRegion() -> CGRect? {
        guard zoom > 1.3, box.width > 0 else { return nil }
        let f = freeRect
        let a = toScreen(f.origin), b = toScreen(CGPoint(x: f.maxX, y: f.maxY))
        let r = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).intersection(box)
        return r.isNull || r.width < 16 ? nil : r.insetBy(dx: -r.width * 0.06, dy: -r.height * 0.06).intersection(box)
    }

    // MARK: - pictures

    private func show(_ f: RemoteFrame) {
        emptyLabel.isHidden = true
        if f.target != box && !f.detail {
            box = f.target          // another screen or window: start at normal size
            zoom = 1
            offset = .zero
            detailView.isHidden = true
            detailView.image = nil
            centerContent()
            model.update(\.zoomed, false)
        }
        cursor = f.cursor
        if f.detail {
            guard f.target == box else { return }
            detailView.image = f.image
            detailBox = f.box
            detailView.isHidden = false
        } else if f.box == box {
            baseView.image = f.image
        } else {
            // A part of the target sent as the base (only happens if the zoom changed meanwhile).
            detailView.image = f.image
            detailBox = f.box
            detailView.isHidden = false
        }
        layoutContent()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        emptyLabel.frame = bounds
        if bounds.size != lastSize {
            lastSize = bounds.size
            updateInsets()
            centerContent()
        }
        layoutContent()
    }

    private func centerContent() {
        let size = CGSize(width: box.width * scale, height: box.height * scale), f = fitArea
        offset = CGPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2)
    }

    /// Every edge of the PC screen can be brought into the free area (none stays under a bar).
    private func clampOffset() {
        let w = box.width * scale, h = box.height * scale, f = freeRect
        offset.x = w <= f.width ? f.midX - w / 2 : min(f.minX, max(f.maxX - w, offset.x))
        offset.y = h <= f.height ? f.midY - h / 2 : min(f.minY, max(f.maxY - h, offset.y))
    }

    /// The model holds the free area in window points (measured by the SwiftUI bars).
    private func updateInsets() {
        guard let window, let a = model.freeArea else { return }
        let mine = convert(bounds, to: window)
        setInsets(UIEdgeInsets(top: max(0, a.minY - mine.minY), left: 0,
                               bottom: max(0, mine.maxY - a.maxY), right: 0))
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateInsets()
    }

    private func setInsets(_ new: UIEdgeInsets) {
        guard new != insets else { return }
        let old = freeRect
        let keep = box.width > 0 ? toScreen(CGPoint(x: old.midX, y: old.midY)) : nil
        let wasZoomed = zoom > 1.05
        insets = new
        if wasZoomed, let keep {
            let f = freeRect
            offset = CGPoint(x: f.midX - (keep.x - box.minX) * scale, y: f.midY - (keep.y - box.minY) * scale)
        } else {
            centerContent()
        }
        layoutContent()
    }

    /// Find the pointer: when zoomed in, bring it to the middle of the view.
    private func centerOnPointer() {
        guard zoom > 1.05 else { return }
        let v = toView(cursor), f = freeRect
        offset.x += f.midX - v.x
        offset.y += f.midY - v.y
        layoutContent()
    }

    /// Portrait: zoom so the screen fills the free area's height, around the pointer.
    private func fill() {
        guard box.width > 0 else { return }
        let f = freeRect
        let z: CGFloat
        if bounds.width > bounds.height {
            // Landscape: fill the whole width (the bars sit over the picture, as when zoomed).
            z = max(bounds.width / (box.width * fitScale), 1.25)
        } else {
            let byHeight = f.height / (box.height * fitScale)
            z = byHeight > 1.25 ? byHeight : 2
        }
        setZoom(z, at: nil)
        let v = toView(cursor)
        offset.x += f.midX - v.x
        offset.y += f.midY - v.y
        layoutContent()
    }

    private func layoutContent() {
        guard box.width > 0 else { return }
        clampOffset()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseView.frame = viewRect(box)
        if !detailView.isHidden { detailView.frame = viewRect(detailBox) }
        CATransaction.commit()
        placeCursor()
    }

    private func placeCursor() {
        let v = toView(cursor)
        let inside = box.insetBy(dx: -2, dy: -2).contains(cursor)
        cursorView.isHidden = !inside || box.width == 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorView.frame.origin = CGPoint(x: v.x - 2, y: v.y - 1)   // the arrow's tip sits on the point
        CATransaction.commit()
    }

    private func setZoom(_ z: CGFloat, at anchor: CGPoint?) {
        let a = anchor ?? CGPoint(x: freeRect.midX, y: freeRect.midY)
        let fixed = toScreen(a)
        zoom = min(max(z, 1), 10)
        offset = CGPoint(x: a.x - (fixed.x - box.minX) * scale, y: a.y - (fixed.y - box.minY) * scale)
        if zoom == 1 { detailView.isHidden = true }
        model.update(\.zoomed, zoom > 1.05)
        layoutContent()
    }

    /// Trackpad mode, zoomed in: keep the pointer in view.
    private func follow() {
        guard zoom > 1.05 else { return }
        let v = toView(cursor), m: CGFloat = 40, f = freeRect
        if v.x < f.minX + m { offset.x += f.minX + m - v.x }
        if v.x > f.maxX - m { offset.x -= v.x - (f.maxX - m) }
        if v.y < f.minY + m { offset.y += f.minY + m - v.y }
        if v.y > f.maxY - m { offset.y -= v.y - (f.maxY - m) }
        layoutContent()
    }

    // MARK: - gestures

    private func setUpGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(onTwoTap(_:)))
        twoTap.numberOfTouchesRequired = 2
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        let twoPan = UIPanGestureRecognizer(target: self, action: #selector(onTwoPan(_:)))
        twoPan.minimumNumberOfTouches = 2
        twoPan.maximumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))
        longPress = UILongPressGestureRecognizer(target: self, action: #selector(onLongPress(_:)))
        longPress.minimumPressDuration = 0.32
        longPress.allowableMovement = 12
        for g in [tap, twoTap, pan, twoPan, pinch, longPress!] as [UIGestureRecognizer] { addGestureRecognizer(g) }
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g is UIPanGestureRecognizer, (g as? UIPanGestureRecognizer)?.maximumNumberOfTouches == 1 {
            return !(longPress.state == .began || longPress.state == .changed)
        }
        return true
    }

    /// Finger movement (points) to pointer movement (pixels), faster when the finger moves fast.
    private func pointerDelta(_ d: CGPoint, velocity: CGPoint) -> CGPoint {
        let speed = hypot(velocity.x, velocity.y)
        let accel = 1.4 + min(speed / 650, 2.8)
        let k = accel / (fitScale * max(1, zoom * 0.5))
        return CGPoint(x: d.x * k, y: d.y * k)
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        switch mode {
        case .trackpad: model.click()
        case .direct: model.click(at: toScreen(g.location(in: self)))
        }
    }

    @objc private func onTwoTap(_ g: UITapGestureRecognizer) {
        switch mode {
        case .trackpad: model.click(button: "right")
        case .direct: model.click(at: toScreen(g.location(in: self)), button: "right")
        }
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let d = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        switch mode {
        case .trackpad:
            let m = pointerDelta(d, velocity: g.velocity(in: self))
            model.moveCursor(to: CGPoint(x: cursor.x + m.x, y: cursor.y + m.y))
            follow()
        case .direct:
            if zoom > 1.05 {
                // A quick swipe pans further, so one motion crosses the whole screen.
                let v = g.velocity(in: self)
                let gain = 1.3 + min(hypot(v.x, v.y) / 700, 2.2)
                offset.x += d.x * gain
                offset.y += d.y * gain
                layoutContent()
            } else if g.state == .changed || g.state == .began {
                model.moveCursor(to: toScreen(g.location(in: self)))
            }
        }
    }

    @objc private func onTwoPan(_ g: UIPanGestureRecognizer) {
        let d = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        if g.state == .began { scrollRest = .zero }
        // Natural scrolling: content follows the fingers. 120 is one notch of a mouse wheel.
        scrollRest.y += d.y * 3.2
        scrollRest.x += -d.x * 3.2
        let dy = Int(scrollRest.y), dx = Int(scrollRest.x)
        if abs(dy) >= 20 || abs(dx) >= 20 || g.state == .ended {
            scrollRest.y -= CGFloat(dy)
            scrollRest.x -= CGFloat(dx)
            model.scroll(dy: dy, dx: dx)
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        guard g.state == .changed || g.state == .began else { return }
        setZoom(zoom * g.scale, at: g.location(in: self))
        g.scale = 1
    }

    @objc private func onLongPress(_ g: UILongPressGestureRecognizer) {
        let loc = g.location(in: self)
        switch g.state {
        case .began:
            pressStart = loc
            pressLast = loc
            pressDragging = false
            if mode == .trackpad {
                pressDragging = true
                model.press(true)
            } else {
                model.haptic(.medium)
            }
        case .changed:
            let d = CGPoint(x: loc.x - pressLast.x, y: loc.y - pressLast.y)
            pressLast = loc
            if mode == .trackpad {
                let m = pointerDelta(d, velocity: .zero)
                model.moveCursor(to: CGPoint(x: cursor.x + m.x, y: cursor.y + m.y))
                follow()
            } else {
                if !pressDragging, hypot(loc.x - pressStart.x, loc.y - pressStart.y) > 8 {
                    pressDragging = true
                    model.press(true, at: toScreen(pressStart))
                }
                if pressDragging { model.moveCursor(to: toScreen(loc)) }
            }
        case .ended, .cancelled, .failed:
            if pressDragging {
                model.press(false)
            } else if mode == .direct, g.state == .ended {
                model.click(at: toScreen(pressStart), button: "right")   // hold without moving = right-click
            }
            pressDragging = false
        default:
            break
        }
    }
}

/// The mouse pointer drawn over the picture (screen grabs don't include it).
final class PointerView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.45
        layer.shadowRadius = 1.5
        layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        let p = UIBezierPath()
        p.move(to: CGPoint(x: 2, y: 1))
        p.addLine(to: CGPoint(x: 2, y: 21))
        p.addLine(to: CGPoint(x: 7, y: 16.5))
        p.addLine(to: CGPoint(x: 10.5, y: 24.5))
        p.addLine(to: CGPoint(x: 13.5, y: 23.2))
        p.addLine(to: CGPoint(x: 10, y: 15.3))
        p.addLine(to: CGPoint(x: 16.5, y: 15.3))
        p.close()
        UIColor.white.setFill()
        p.fill()
        UIColor.black.setStroke()
        p.lineWidth = 1.2
        p.lineJoinStyle = .round
        p.stroke()
    }
}
