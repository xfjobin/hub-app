// Hub widgets (H-18 spike): one small widget with "Hub" and today's date.
// No network, no App Group, no entitlements: it only proves an extension
// survives CI and TestFlight. Colours follow roadmap/DESIGN.md (Cobalt).
import SwiftUI
import UIKit
import WidgetKit

private extension Color {
    /// A colour that follows the phone's light/dark setting (hex RGB values).
    init(light: UInt32, dark: UInt32) {
        func ui(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                    green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255,
                    alpha: 1)
        }
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? ui(dark) : ui(light) })
    }

    static let hubBackground = Color(light: 0xF4F5F8, dark: 0x000000)  // LaunchBackground
    static let hubAccent = Color(light: 0x2563F0, dark: 0x3D7BFF)      // Accent (fills, non-text)
    static let hubAccentText = Color(light: 0x1D5EEB, dark: 0x4D86FF)  // --accent-tx
    static let hubText = Color(light: 0x101218, dark: 0xEEF0F5)        // --tx
    static let hubMuted = Color(light: 0x5C6170, dark: 0x9A9EA9)       // --mu
}

struct DayEntry: TimelineEntry {
    let date: Date
}

struct DayProvider: TimelineProvider {
    func placeholder(in context: Context) -> DayEntry { DayEntry(date: Date()) }

    func getSnapshot(in context: Context, completion: @escaping (DayEntry) -> Void) {
        completion(DayEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<DayEntry>) -> Void) {
        let now = Date()
        let cal = Calendar.current
        let midnight = cal.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime)
            ?? cal.startOfDay(for: now.addingTimeInterval(86_400))
        completion(Timeline(entries: [DayEntry(date: now)], policy: .after(midnight)))
    }
}

struct HubDayView: View {
    let entry: DayEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.hubAccent)
                    .frame(width: 4, height: 16)
                Text("Hub")
                    .font(.headline)
                    .foregroundStyle(Color.hubAccentText)
            }
            Spacer(minLength: 0)
            Text(entry.date, format: .dateTime.weekday(.wide))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.hubMuted)
            Text(entry.date, format: .dateTime.day().month(.abbreviated))
                .font(.title2.weight(.bold))
                .foregroundStyle(Color.hubText)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(Color.hubBackground, for: .widget)
    }
}

struct HubDayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "HubDay", provider: DayProvider()) { entry in
            HubDayView(entry: entry)
        }
        .configurationDisplayName("Hub")
        .description("Today's date.")
        .supportedFamilies([.systemSmall])
    }
}

@main
struct HubWidgets: WidgetBundle {
    var body: some Widget {
        HubDayWidget()
    }
}
