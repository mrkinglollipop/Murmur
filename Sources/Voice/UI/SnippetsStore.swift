import Foundation
import os.log

/// A single voice-triggered text expansion: speak the trigger phrase, get the
/// expansion in its place.
struct Snippet: Codable, Identifiable, Equatable {
    let id: UUID
    var trigger: String
    var expansion: String

    init(id: UUID = UUID(), trigger: String, expansion: String) {
        self.id = id
        self.trigger = trigger
        self.expansion = expansion
    }
}

/// Flat list of trigger→expansion snippets, persisted to Application Support
/// alongside the dictionary. Mirrors `DictionaryStore`'s persistence pattern
/// (same directory, same load/save/thread-hop approach) and provides literal,
/// whole-phrase, case-insensitive find/replace expansion.
final class SnippetsStore: ObservableObject {

    @Published private(set) var saveFailure = SaveFailureNotice()

    @Published private(set) var snippets: [Snippet] = []

    private let fileURL: URL
    private let logger = Logger(subsystem: "com.matt.voice-dictation", category: "snippets-store")

    /// Compiled whole-phrase regexes keyed by trigger string. Rebuilt whenever
    /// `snippets` changes so `expand(_:)` doesn't recompile per call.
    private var triggerRegexCache: [String: NSRegularExpression] = [:]
    private var saveWorkItem: DispatchWorkItem?

    /// Set when snippets.json exists but could not be read or moved aside. Saving then
    /// would overwrite recoverable user data, so writes stay off for the
    /// rest of the session.
    private var savesBlocked = false

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? SnippetsStore.defaultFileURL()
        load()
        rebuildRegexCache()
    }

    // MARK: - Paths

    private static func defaultFileURL() -> URL {
        VoicePaths.prepareApplicationSupportVoiceDirectory()
        return VoicePaths.applicationSupportVoiceDirectory.appendingPathComponent("snippets.json")
    }

    // MARK: - Load / save

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        guard let data = try? Data(contentsOf: fileURL) else {
            savesBlocked = true
            reportSaveFailure()
            logger.error("snippets.json exists but is unreadable — saves disabled this session")
            return
        }
        do {
            let lossy = try JSONDecoder().decode(LossyArray<Snippet>.self, from: data)
            snippets = lossy.elements
            if lossy.skippedCount > 0 {
                let backup = StoreRecovery.preserveCopy(of: fileURL)
                saveFailure.announce(StoreRecovery.message(singular: "snippet", plural: "snippets", skipped: lossy.skippedCount, backupName: backup))
                logger.error("snippets.json: skipped \(lossy.skippedCount) unreadable records")
                if backup != nil { save() } else { savesBlocked = true }
            }
        } catch {
            quarantineCorruptFile(error: error)
        }
    }

    private func quarantineCorruptFile(error: Error) {
        let bak = URL(fileURLWithPath: fileURL.path + ".corrupt.\(Int(Date().timeIntervalSince1970))")
        do {
            if FileManager.default.fileExists(atPath: bak.path) {
                try FileManager.default.removeItem(at: bak)
            }
            try FileManager.default.moveItem(at: fileURL, to: bak)
            logger.error("Quarantined corrupt snippets.json → \(bak.lastPathComponent): \(error.localizedDescription)")
            saveFailure.announce("Snippets couldn't be read. The original file was kept as \(bak.lastPathComponent) in the Murmur data folder.")
        } catch {
            savesBlocked = true
            reportSaveFailure()
            logger.error("Failed to quarantine corrupt snippets.json: \(error.localizedDescription)")
        }
        snippets = []
    }

    private func reportSaveFailure() {
        saveFailure.report("Snippets could not be saved. Copy any changes you want to keep before quitting.")
    }

    func dismissSaveFailure() {
        saveFailure.dismiss()
    }

    private func save() {
        guard !savesBlocked else { return }
        rebuildRegexCache()
        do {
            let data = try JSONEncoder().encode(snippets)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            reportSaveFailure()
        }
    }

    private func scheduleSave() {
        rebuildRegexCache()
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.save()
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func flush() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        save()
    }

    private func rebuildRegexCache() {
        var cache: [String: NSRegularExpression] = [:]
        for snippet in snippets {
            let trigger = snippet.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty else { continue }
            let pattern = PhraseBoundaryPattern.wholePhrase(for: trigger)
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                cache[trigger] = regex
            }
        }
        triggerRegexCache = cache
    }

    // MARK: - CRUD

    /// Whether a snippet already uses this trigger (case-insensitive).
    func hasTrigger(_ trigger: String, excluding id: UUID? = nil) -> Bool {
        let wanted = trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return snippets.contains {
            $0.id != id &&
            $0.trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted
        }
    }

    /// True when an edit moves this snippet's trigger onto another snippet's.
    /// Keeping an existing (legacy) duplicate trigger unchanged stays editable.
    func triggerChangedToDuplicate(_ snippet: Snippet) -> Bool {
        func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if let existing = snippets.first(where: { $0.id == snippet.id }),
           norm(existing.trigger) == norm(snippet.trigger) {
            return false
        }
        return hasTrigger(snippet.trigger, excluding: snippet.id)
    }

    func add(trigger: String, expansion: String) {
        let cleanTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExpansion = expansion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTrigger.isEmpty, !cleanExpansion.isEmpty else { return }
        // Backstop: a second snippet with the same trigger would never fire.
        guard !hasTrigger(cleanTrigger) else { return }
        let newSnippet = Snippet(trigger: cleanTrigger, expansion: cleanExpansion)
        let mutate = {
            self.snippets.append(newSnippet)
            self.scheduleSave()
        }
        Thread.isMainThread ? mutate() : DispatchQueue.main.async(execute: mutate)
    }

    func update(_ snippet: Snippet) {
        // Backstop: an empty trigger/expansion turns expand() into a phrase
        // deleter (trigger replaced with ""). The edit UI guards this too.
        guard !snippet.trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !snippet.expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard !triggerChangedToDuplicate(snippet) else { return }
        let mutate = {
            guard let idx = self.snippets.firstIndex(where: { $0.id == snippet.id }) else { return }
            self.snippets[idx] = snippet
            self.scheduleSave()
        }
        Thread.isMainThread ? mutate() : DispatchQueue.main.async(execute: mutate)
    }

    func delete(_ snippet: Snippet) {
        let mutate = {
            self.snippets.removeAll { $0.id == snippet.id }
            self.scheduleSave()
        }
        Thread.isMainThread ? mutate() : DispatchQueue.main.async(execute: mutate)
    }

    // MARK: - Expansion

    /// Replaces every occurrence of each snippet's trigger phrase in `text`
    /// with its expansion — case-insensitive, whole-phrase (word-boundary
    /// matched, same regex shape as `DictionaryStore.correct`). Longest
    /// triggers are applied first so a short trigger (e.g. "see") can't
    /// partially shadow a longer one (e.g. "see you soon") before the more
    /// specific trigger gets a chance to match the full phrase.
    func expand(_ text: String) -> String {
        guard !snippets.isEmpty else { return text }

        let longestFirst = snippets.sorted { $0.trigger.count > $1.trigger.count }

        // Match every trigger against the ORIGINAL text, longest first, and
        // keep only non-overlapping matches. Replacing in place would let one
        // snippet's expansion contain a trigger that a later snippet then
        // expands again (cascading).
        var claimed: [(range: NSRange, expansion: String)] = []
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for snippet in longestFirst {
            let trigger = snippet.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty else { continue }
            guard let regex = triggerRegexCache[trigger] else { continue }
            for match in regex.matches(in: text, options: [], range: fullRange) {
                let overlaps = claimed.contains { NSIntersectionRange($0.range, match.range).length > 0 }
                if !overlaps { claimed.append((match.range, snippet.expansion)) }
            }
        }

        let result = NSMutableString(string: text)
        for item in claimed.sorted(by: { $0.range.location > $1.range.location }) {
            result.replaceCharacters(in: item.range, with: item.expansion)
        }
        return result as String
    }
}
