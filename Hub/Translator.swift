import Foundation
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// On-device translation for the Hub's translator and its French mode (H-39), with Apple's Translation
/// framework (iOS 18 and later): free, private, works offline once the languages are downloaded.
///
/// Bridge op `translate {texts: [String], from: "en" | "fr" | "", to: "en" | "fr"}` -> [String], same order.
/// `from: ""` lets iOS detect the language. The first time a language pair is used, iOS may show its own
/// download sheet. On iOS 17, or if anything fails, the op answers an error and the page asks the server.
///
/// The framework only hands out a session through SwiftUI (`translationTask`), so `TranslatorHost`, an
/// invisible view in RootView, holds it: a job sets the configuration, the task runs, the job resolves.
/// Jobs run one at a time.
enum HubTranslation {
    enum Failure: LocalizedError {
        case unavailable, timedOut
        var errorDescription: String? {
            switch self {
            case .unavailable: return "On-device translation needs iOS 18."
            case .timedOut: return "Translation took too long."
            }
        }
    }

    @MainActor
    static func translate(_ texts: [String], from: String, to: String) async throws -> [String] {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            return try await HubTranslator.shared.translate(texts, from: from, to: to)
        }
        #endif
        throw Failure.unavailable
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
@MainActor
final class HubTranslator: ObservableObject {
    static let shared = HubTranslator()

    private struct Job {
        let id = UUID()
        let texts: [String]
        let from: String
        let to: String
        let done: CheckedContinuation<[String], Error>
    }

    @Published var config: TranslationSession.Configuration?
    private var jobs: [Job] = []
    private var current: Job?

    func translate(_ texts: [String], from: String, to: String) async throws -> [String] {
        // nothing to say: nothing to download or ask for
        if texts.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { return texts }
        return try await withCheckedThrowingContinuation { c in
            jobs.append(Job(texts: texts, from: from, to: to, done: c))
            next()
        }
    }

    private func next() {
        guard current == nil, !jobs.isEmpty else { return }
        let job = jobs.removeFirst()
        current = job
        let source = job.from.isEmpty ? nil : Locale.Language(identifier: job.from)
        let cfg = TranslationSession.Configuration(source: source, target: Locale.Language(identifier: job.to))
        if config == cfg { config?.invalidate() } else { config = cfg }
        // The download sheet can wait on him; past 3 minutes the page falls back to the server.
        let id = job.id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180 * 1_000_000_000)
            if self.current?.id == id { self.finish(.failure(HubTranslation.Failure.timedOut)) }
        }
    }

    private func finish(_ result: Result<[String], Error>) {
        guard let job = current else { return }
        current = nil
        job.done.resume(with: result)
        next()
    }

    /// Called by TranslatorHost's translationTask each time the configuration is set or invalidated.
    func run(_ session: TranslationSession) async {
        guard let job = current else { return }
        var out = job.texts
        let requests = job.texts.enumerated()
            .filter { !$0.element.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset)) }
        do {
            for r in try await session.translations(from: requests) {
                if let s = r.clientIdentifier, let i = Int(s), i < out.count { out[i] = r.targetText }
            }
            finish(.success(out))
        } catch {
            finish(.failure(error))
        }
    }
}

/// Invisible: only holds the translation session (and lets iOS show its download sheet).
@available(iOS 18.0, *)
struct TranslatorHost: View {
    @ObservedObject private var translator = HubTranslator.shared

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .translationTask(translator.config) { session in
                await translator.run(session)
            }
    }
}
#endif
