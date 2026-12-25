import SwiftUI
import Translation

/// Translates the Korean on reader pages into English with Apple's on-device translation.
///
/// Apple hands out a translation session only while a view is on screen, so the reader lends its session to `serve`,
/// and pages queue their text for it.
@MainActor
@Observable
final class PageTranslator {
    static let shared = PageTranslator()

    /// Why translating stopped, for the reader to show.
    var problem: String?
    /// Pages being read or translated right now.
    private(set) var working = 0

    /// Titles translation was turned on for since the app started. Not saved: it would name titles outside the encrypted library.
    @ObservationIgnored var titles: Set<String> = []

    private struct Job {
        var texts: [String]
        var continuation: CheckedContinuation<[String], Error>
    }

    @ObservationIgnored private var jobs: [Job] = []
    @ObservationIgnored private var wake: AsyncStream<Void>.Continuation?
    /// Off while no reader is translating: text queued then would wait for ever.
    @ObservationIgnored private var accepting = false
    /// Counts sessions, so one that ends late doesn't stop the one that replaced it.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var inFlight: [String: Task<[TranslatedBubble], Error>] = [:]

    static var configuration: TranslationSession.Configuration {
        .init(source: Locale.Language(identifier: "ko"), target: Locale.Language(identifier: "en"))
    }

    /// The translated bubbles of a page. Empty when it has no Korean on it.
    func bubbles(for page: Page, image: UIImage, manga: Manga) async throws -> [TranslatedBubble] {
        let key = ImageLoader.cacheKey(page)
        if let known = TranslationStore.peek(key) { return known }
        if let running = inFlight[key] { return try await running.value }
        let task = Task<[TranslatedBubble], Error> {
            working += 1
            defer {
                working -= 1
                inFlight[key] = nil
            }
            if let saved = await TranslationStore.load(key) { return saved }
            let found = try await PageTextReader.bubbles(in: image)
            let texts = found.isEmpty ? [] : try await translate(found.map(\.text))
            let result = zip(found, texts).map { bubble, text in
                TranslatedBubble(box: bubble.box, original: bubble.text, text: text,
                                 lineHeight: bubble.lineHeight, background: bubble.background)
            }
            // Throws when the key for this title isn't loaded: then it is only kept in memory.
            do {
                TranslationStore.save(result, for: key, sealing: try Vault.shared.sealing(for: manga))
            } catch {
                TranslationStore.keep(result, for: key)
            }
            return result
        }
        inFlight[key] = task
        return try await task.value
    }

    /// Prepares pages that are about to be read, one after the other.
    func translateAhead(_ pages: [Page], headers: [String: String], manga: Manga) async {
        for page in pages {
            if Task.isCancelled { return }
            guard TranslationStore.peek(ImageLoader.cacheKey(page)) == nil,
                  let image = try? await ImageLoader.shared.image(for: page, headers: headers), !Task.isCancelled else { continue }
            _ = try? await bubbles(for: page, image: image, manga: manga)
        }
    }

    // MARK: Session

    /// Called when translation is turned on. The session itself arrives a moment later.
    func start() {
        problem = nil
        accepting = true
    }

    /// Translates queued text for as long as the reader keeps the session open.
    func serve(_ session: TranslationSession) async {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake?.finish()
        wake = continuation
        turn += 1
        let mine = turn
        continuation.yield()
        do {
            // Asks to download the two languages the first time.
            try await session.prepareTranslation()
        } catch {
            guard mine == turn else { return }
            stop()
            if !Task.isCancelled {
                problem = "Apple's Korean and English languages are needed for this. You can download them here or in Settings › Apps › Translate."
            }
            return
        }
        for await _ in stream {
            while !Task.isCancelled, !jobs.isEmpty {
                let job = jobs.removeFirst()
                do {
                    let requests = job.texts.enumerated().map {
                        TranslationSession.Request(sourceText: $1, clientIdentifier: String($0))
                    }
                    var answers = job.texts
                    for answer in try await session.translations(from: requests) {
                        if let index = answer.clientIdentifier.flatMap(Int.init), answers.indices.contains(index) {
                            answers[index] = answer.targetText
                        }
                    }
                    job.continuation.resume(returning: answers)
                } catch {
                    job.continuation.resume(throwing: error)
                    // In the background the system may refuse; the page is asked for again when it is next shown.
                    if !Task.isCancelled, UIApplication.shared.applicationState == .active {
                        problem = "The page couldn't be translated: \(error.localizedDescription)"
                    }
                }
            }
        }
        if mine == turn { stop() }
    }

    /// Gives up on everything still queued. The reader calls it when translation is turned off or the reader closes.
    func stop() {
        accepting = false
        wake?.finish()
        wake = nil
        let left = jobs
        jobs = []
        for job in left { job.continuation.resume(throwing: CancellationError()) }
    }

    private func translate(_ texts: [String]) async throws -> [String] {
        guard accepting else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            jobs.append(Job(texts: texts, continuation: continuation))
            wake?.yield()
        }
    }
}
