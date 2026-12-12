import Foundation
import os.log

/// A single dictionary correction entry: a canonical term plus the
/// misheard/mistranscribed variants that should be replaced with it.
struct DictionaryEntry: Codable, Identifiable, Equatable {
    let id: UUID
    var term: String
    var variants: [String]
    var fixCount: Int
    /// True when this entry was created by `learn(from:to:)` (a History-edit
    /// correction folded in automatically) rather than typed into the
    /// composer by hand. Decodes to `false` for pre-existing persisted
    /// entries that predate this field.
    ///
    /// An auto-learned entry is a *suggestion* until the user approves it:
    /// it rewrites nothing, is no phonetic target and biases no engine.
    /// Approving clears the flag and makes it a normal entry.
    var isAutoLearned: Bool
    /// Learned heard-forms appended to an approved entry that still await the
    /// user's OK. Inert like a pending entry; approving moves them into
    /// `variants`.
    var pendingVariants: [String]

    init(
        id: UUID = UUID(),
        term: String,
        variants: [String],
        fixCount: Int = 0,
        isAutoLearned: Bool = false,
        pendingVariants: [String] = []
    ) {
        self.id = id
        self.term = term
        self.variants = variants
        self.fixCount = fixCount
        self.isAutoLearned = isAutoLearned
        self.pendingVariants = pendingVariants
    }

    /// Whole entry awaits approval (inert everywhere).
    var isPendingApproval: Bool { isAutoLearned }

    /// Something on this entry awaits approval: the whole entry, or learned
    /// heard-forms appended to an approved entry.
    var hasPendingSuggestion: Bool { isAutoLearned || !pendingVariants.isEmpty }

    /// Heard-forms the user has not approved yet.
    var unapprovedVariants: [String] {
        isAutoLearned ? Self.union(variants, pendingVariants) : pendingVariants
    }

    /// Manual action on a pending entry (hand-added same term, merge with a
    /// manual entry): the term becomes the user's, but heard-forms Murmur
    /// learned on its own stay pending until approved.
    func adoptedByUser() -> DictionaryEntry {
        guard isAutoLearned else { return self }
        var result = self
        result.pendingVariants = Self.union(variants, pendingVariants)
        result.variants = []
        result.isAutoLearned = false
        return result
    }

    static func union(_ lhs: [String], _ rhs: [String]) -> [String] {
        var result = lhs
        for value in rhs where !result.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            result.append(value)
        }
        return result
    }

    // Custom decoding so pre-existing persisted entries (written before this
    // field existed) default `isAutoLearned` to `false` instead of failing to
    // decode outright.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        term = try container.decode(String.self, forKey: .term)
        variants = try container.decode([String].self, forKey: .variants)
        fixCount = try container.decode(Int.self, forKey: .fixCount)
        isAutoLearned = try container.decodeIfPresent(Bool.self, forKey: .isAutoLearned) ?? false
        pendingVariants = try container.decodeIfPresent([String].self, forKey: .pendingVariants) ?? []
    }
}

/// A single variant→term mapping recorded by `learn(from:to:)`.
/// Surfaced for toast Reject / Dictionary Revert undo.
struct LearnedCorrection: Identifiable, Equatable {
    let id: UUID
    let variant: String
    let term: String
    let createdNewEntry: Bool
    let entryID: UUID

    init(variant: String, term: String, createdNewEntry: Bool, entryID: UUID) {
        self.id = UUID()
        self.variant = variant
        self.term = term
        self.createdNewEntry = createdNewEntry
        self.entryID = entryID
    }
}

/// Toast-strip identity for a single undone learn line.
/// `entryID` alone is insufficient — one dictionary entry can contribute
/// multiple variant lines in the same (or queued) Learn toast.
struct UnlearnedCorrectionIdentity: Hashable {
    let entryID: UUID
    let variant: String
    let term: String

    init(entryID: UUID, variant: String, term: String) {
        self.entryID = entryID
        self.variant = variant
        self.term = term
    }

    init(_ correction: LearnedCorrection) {
        self.init(entryID: correction.entryID, variant: correction.variant, term: correction.term)
    }

    func matches(_ correction: LearnedCorrection) -> Bool {
        entryID == correction.entryID
            && variant.caseInsensitiveCompare(correction.variant) == .orderedSame
            && term.caseInsensitiveCompare(correction.term) == .orderedSame
    }

    static func == (lhs: UnlearnedCorrectionIdentity, rhs: UnlearnedCorrectionIdentity) -> Bool {
        lhs.entryID == rhs.entryID
            && lhs.variant.caseInsensitiveCompare(rhs.variant) == .orderedSame
            && lhs.term.caseInsensitiveCompare(rhs.term) == .orderedSame
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(entryID)
        hasher.combine(variant.lowercased())
        hasher.combine(term.lowercased())
    }
}

/// One or more corrections learned from a single History Save (or Restore),
/// grouped so toast Reject can undo them together.
struct LearnBatch: Identifiable, Equatable {
    let id: UUID
    let corrections: [LearnedCorrection]

    init(id: UUID = UUID(), corrections: [LearnedCorrection]) {
        self.id = id
        self.corrections = corrections
    }
}

struct BlockedPair: Codable, Hashable {
    let heard: String
    let replaced: String
}

/// Flat (no categories) list of dictionary corrections, persisted to
/// Application Support. Provides literal, whole-word, case-insensitive
/// find/replace correction — no LLM cleanup layer, per scope.
final class DictionaryStore: ObservableObject {

    @Published private(set) var saveFailure = SaveFailureNotice()

    @Published private(set) var entries: [DictionaryEntry] = []
    @Published private(set) var blocklist: Set<BlockedPair> = []

    /// Fired when `learn()` records one or more corrections (including
    /// `announce: false`). Empty learns do not fire. LearnEventsCoordinator
    /// appends `learnAccepted` from this; toast display is separate
    /// (`announce: true` → LearnToastHUD).
    var onLearnBatch: ((LearnBatchEvent) -> Void)?

    /// Fired after dictionary undo that should tear down matching toasts
    /// (`unlearn` and legacy degrade Revert/Never). Not fired from
    /// `rejectLearnedBatch` (toast already owns teardown). Identities are
    /// entryID + variant + term so same-entry siblings stay on the toast.
    var onUnlearn: ((Set<UnlearnedCorrectionIdentity>) -> Void)?

    /// Fired after `rejectLearnedBatch` finishes unlearn + blocklist for at
    /// least one still-present correction.
    var onRejectCompleted: ((LearnBatch) -> Void)?

    /// Fired after a Dictionary-screen Add approves suggestions, so a pop-up
    /// still showing them can drop those lines. Not fired from
    /// `approveLearnedBatch` (the pop-up already owns its teardown).
    var onApprove: ((Set<UnlearnedCorrectionIdentity>) -> Void)?

    /// Entries that change dictation: everything except pending suggestions.
    /// Engine vocabulary/keyterm providers read this, never `entries`.
    var activeEntries: [DictionaryEntry] {
        entries.filter { !$0.isPendingApproval }
    }

    /// Entries with at least one suggestion awaiting the user's OK.
    var pendingEntries: [DictionaryEntry] {
        entries.filter(\.hasPendingSuggestion)
    }

    /// Minimum normalized similarity (1 - editDistance/maxLen) a candidate
    /// variant→term pair must clear to be learned. See `learn(from:to:)`.
    private static let minLearnSimilarity = 0.5

    private let logger = Logger(subsystem: "com.matt.voice-dictation", category: "dictionary-store")

    /// Compiled whole-word regexes keyed by variant string. Rebuilt whenever
    /// `entries` changes so `correct(_:)` doesn't recompile per call.
    private var variantRegexCache: [String: NSRegularExpression] = [:]
    /// Metaphone code → entry IDs for phonetic matching over canonical terms.
    private var phoneticIndex: [String: [UUID]] = [:]
    private let wordTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\b[\\p{L}\\p{N}'‘’-]+\\b",
        options: []
    )
    private var saveWorkItem: DispatchWorkItem?
    private var blocklistSaveWorkItem: DispatchWorkItem?

    private let fileURL: URL
    private let blocklistFileURL: URL
    private let learnCandidatesFileURL: URL
    private let lexicon: RealWordLexicon
    /// Pending (seen once) and user-rejected pairs for automated learning.
    private(set) var learnCandidates = LearnCandidateLedger()
    private var learnCandidatesSavesBlocked = false
    /// Injectable clock for candidate aging (tests).
    var learnClock: () -> Date = Date.init

    /// Set when dictionary.json / blocklist.json exists but could not be read
    /// or moved aside. Saving then would overwrite recoverable user data, so
    /// that file's writes stay off for the rest of the session.
    private var dictionarySavesBlocked = false
    private var blocklistSavesBlocked = false

    /// When `fileURL` is supplied (tests) the blocklist and learn-candidate
    /// files default to siblings of it, never the real Application Support
    /// copies.
    init(
        fileURL: URL? = nil,
        blocklistFileURL: URL? = nil,
        learnCandidatesFileURL: URL? = nil,
        lexicon: RealWordLexicon = .system
    ) {
        self.fileURL = fileURL ?? DictionaryStore.defaultFileURL()
        self.blocklistFileURL = blocklistFileURL
            ?? fileURL.map { URL(fileURLWithPath: $0.path + ".blocklist") }
            ?? DictionaryStore.defaultBlocklistFileURL()
        self.learnCandidatesFileURL = learnCandidatesFileURL
            ?? fileURL.map { URL(fileURLWithPath: $0.path + ".learn-candidates") }
            ?? DictionaryStore.defaultLearnCandidatesFileURL()
        self.lexicon = lexicon
        load()
        loadBlocklist()
        loadLearnCandidates()
        rebuildRegexCache()
    }

    // MARK: - Paths

    private static func defaultFileURL() -> URL {
        VoicePaths.prepareApplicationSupportVoiceDirectory()
        return VoicePaths.applicationSupportVoiceDirectory.appendingPathComponent("dictionary.json")
    }

    private static func defaultBlocklistFileURL() -> URL {
        VoicePaths.prepareApplicationSupportVoiceDirectory()
        return VoicePaths.applicationSupportVoiceDirectory.appendingPathComponent("blocklist.json")
    }

    private static func defaultLearnCandidatesFileURL() -> URL {
        VoicePaths.prepareApplicationSupportVoiceDirectory()
        return VoicePaths.applicationSupportVoiceDirectory.appendingPathComponent("learn-candidates.json")
    }

    // MARK: - Load / save

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        guard let data = try? Data(contentsOf: fileURL) else {
            dictionarySavesBlocked = true
            reportSaveFailure()
            logger.error("dictionary.json exists but is unreadable — saves disabled this session")
            return
        }
        do {
            let lossy = try JSONDecoder().decode(LossyArray<DictionaryEntry>.self, from: data)
            let decoded = lossy.elements
            if lossy.skippedCount > 0 {
                let backup = StoreRecovery.preserveCopy(of: fileURL)
                saveFailure.announce(StoreRecovery.message(singular: "dictionary entry", plural: "dictionary entries", skipped: lossy.skippedCount, backupName: backup))
                logger.error("dictionary.json: skipped \(lossy.skippedCount) unreadable records")
                if backup == nil { dictionarySavesBlocked = true }
            }
            let cleaned = decoded.filter { entry in
                !entry.isAutoLearned || entry.variants.isEmpty || !entry.variants.allSatisfy {
                    CorrectionExtractor.normalizingTypography($0) == CorrectionExtractor.normalizingTypography(entry.term)
                }
            }
            let merged = Self.mergingDuplicateTerms(cleaned)
            entries = merged
            if merged != decoded || (lossy.skippedCount > 0 && !dictionarySavesBlocked) {
                save()
            }
        } catch {
            quarantineCorruptFile(at: fileURL, label: "dictionary.json", error: error, blockSaves: { self.dictionarySavesBlocked = true }) {
                self.entries = []
            }
        }
    }

    private func loadBlocklist() {
        guard FileManager.default.fileExists(atPath: blocklistFileURL.path) else { return }
        guard let data = try? Data(contentsOf: blocklistFileURL) else {
            blocklistSavesBlocked = true
            reportSaveFailure()
            logger.error("blocklist.json exists but is unreadable — saves disabled this session")
            return
        }
        do {
            let pairs = try JSONDecoder().decode([BlockedPair].self, from: data)
            blocklist = Set(pairs)
        } catch {
            quarantineCorruptFile(at: blocklistFileURL, label: "blocklist.json", error: error, blockSaves: { self.blocklistSavesBlocked = true }) {
                self.blocklist = []
            }
        }
    }

    private func loadLearnCandidates() {
        guard FileManager.default.fileExists(atPath: learnCandidatesFileURL.path) else { return }
        guard let data = try? Data(contentsOf: learnCandidatesFileURL) else {
            learnCandidatesSavesBlocked = true
            logger.error("learn-candidates.json exists but is unreadable — saves disabled this session")
            return
        }
        do {
            learnCandidates = try JSONDecoder().decode(LearnCandidateLedger.self, from: data)
        } catch {
            quarantineCorruptFile(
                at: learnCandidatesFileURL,
                label: "learn-candidates.json",
                error: error,
                blockSaves: { self.learnCandidatesSavesBlocked = true }
            ) {
                self.learnCandidates = LearnCandidateLedger()
            }
        }
    }

    private func saveLearnCandidates() {
        guard !learnCandidatesSavesBlocked else { return }
        do {
            let data = try JSONEncoder().encode(learnCandidates)
            try data.write(to: learnCandidatesFileURL, options: .atomic)
        } catch {
            logger.error("Failed to save learn-candidates.json: \(error.localizedDescription)")
        }
    }

    /// Stops automated learning from ever re-proposing `heard` → `term`.
    /// Does not touch `correct()` (unlike the blocklist), so a later hand-added
    /// entry for the same pair still applies.
    func rejectLearnCandidate(heard: String, term: String) {
        let mutate = {
            guard !self.learnCandidates.isRejected(heard: heard, term: term) else { return }
            self.learnCandidates.reject(heard: heard, term: term)
            self.saveLearnCandidates()
        }
        Thread.isMainThread ? mutate() : DispatchQueue.main.async(execute: mutate)
    }

    private func quarantineCorruptFile(at url: URL, label: String, error: Error, blockSaves: () -> Void, reset: () -> Void) {
        let bak = URL(fileURLWithPath: url.path + ".corrupt.\(Int(Date().timeIntervalSince1970))")
        do {
            if FileManager.default.fileExists(atPath: bak.path) {
                try FileManager.default.removeItem(at: bak)
            }
            try FileManager.default.moveItem(at: url, to: bak)
            logger.error("Quarantined corrupt \(label) → \(bak.lastPathComponent): \(error.localizedDescription)")
            saveFailure.announce("\(label) couldn't be read. The original file was kept as \(bak.lastPathComponent) in the Murmur data folder.")
        } catch {
            blockSaves()
            reportSaveFailure()
            logger.error("Failed to quarantine corrupt \(label): \(error.localizedDescription)")
        }
        reset()
    }

    private func reportSaveFailure() {
        saveFailure.report("Dictionary changes could not be saved. Copy any changes you want to keep before quitting.")
    }

    func dismissSaveFailure() {
        saveFailure.dismiss()
    }

    private func save() {
        rebuildRegexCache()
        guard !dictionarySavesBlocked else { return }
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            reportSaveFailure()
        }
    }

    private func saveBlocklist() {
        guard !blocklistSavesBlocked else { return }
        let pairs = Array(blocklist)
        do {
            let data = try JSONEncoder().encode(pairs)
            try data.write(to: blocklistFileURL, options: .atomic)
        } catch {
            reportSaveFailure()
        }
    }

    private func scheduleSave() {
        // Rebuild caches immediately so correct()/expand() see new entries
        // before the debounced disk write lands.
        rebuildRegexCache()
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.save()
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func scheduleBlocklistSave() {
        blocklistSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.saveBlocklist()
        }
        blocklistSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func flush() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        blocklistSaveWorkItem?.cancel()
        blocklistSaveWorkItem = nil
        save()
        saveBlocklist()
    }

    func blocklistPair(heard: String, replaced: String) {
        let pair = BlockedPair(
            heard: heard.lowercased(),
            replaced: replaced.lowercased()
        )
        let mutate = {
            self.blocklist.insert(pair)
            self.scheduleBlocklistSave()
        }
        Thread.isMainThread ? mutate() : DispatchQueue.main.async(execute: mutate)
    }

    /// Removes a blocklisted pair. Lowercases both sides; idempotent if absent.
    func unblockPair(heard: String, replaced: String) {
        let pair = BlockedPair(
            heard: heard.lowercased(),
            replaced: replaced.lowercased()
        )
        let mutate = {
            self.blocklist.remove(pair)
            self.scheduleBlocklistSave()
        }
        Thread.isMainThread ? mutate() : DispatchQueue.main.async(execute: mutate)
    }

    func isBlocklisted(heard: String, replaced: String) -> Bool {
        blocklist.contains(BlockedPair(heard: heard.lowercased(), replaced: replaced.lowercased()))
    }

    /// Toast Reject: unlearn each still-present correction, blocklist only
    /// those pairs, then notify coordinator to append `learnRejected` for the
    /// corrections that were actually removed. Already-unlearned (e.g.
    /// Dictionary Revert first) → no blocklist, no `learnRejected` row.
    func rejectLearnedBatch(_ batch: LearnBatch) {
        let work = {
            var rejected: [LearnedCorrection] = []
            for correction in batch.corrections {
                guard self.applyUnlearn(correction) else { continue }
                self.blocklistPair(heard: correction.variant, replaced: correction.term)
                rejected.append(correction)
            }
            guard !rejected.isEmpty else { return }
            self.onRejectCompleted?(LearnBatch(corrections: rejected))
        }
        Thread.isMainThread ? work() : DispatchQueue.main.async(execute: work)
    }

    /// Pop-up Add: approve each still-pending correction. Corrections already
    /// approved, rejected or unlearned are skipped.
    func approveLearnedBatch(_ batch: LearnBatch) {
        let work = {
            for correction in batch.corrections {
                _ = self.applyApprove(correction)
            }
        }
        Thread.isMainThread ? work() : DispatchQueue.main.async(execute: work)
    }

    /// Dictionary Add: approve every pending suggestion on `entry`.
    func approvePending(_ entry: DictionaryEntry) {
        let work = {
            guard let current = self.entries.first(where: { $0.id == entry.id }),
                  current.hasPendingSuggestion else { return }
            let identities = Set(self.pendingCorrections(for: current).map(UnlearnedCorrectionIdentity.init))
            var approved = current
            approved.variants = DictionaryEntry.union(current.variants, current.pendingVariants)
            approved.pendingVariants = []
            approved.isAutoLearned = false
            self.update(approved)
            if !identities.isEmpty {
                self.onApprove?(identities)
            }
        }
        Thread.isMainThread ? work() : DispatchQueue.main.async(execute: work)
    }

    /// Dictionary Never: reject + blocklist every pending suggestion on
    /// `entry` (same path as pop-up Never), and drop them from any pop-up.
    func rejectPending(_ entry: DictionaryEntry) {
        let work = {
            guard let current = self.entries.first(where: { $0.id == entry.id }),
                  current.hasPendingSuggestion else { return }
            let corrections = self.pendingCorrections(for: current)
            self.rejectLearnedBatch(LearnBatch(corrections: corrections))
            self.notifyUnlearned(Set(corrections.map(UnlearnedCorrectionIdentity.init)))
        }
        Thread.isMainThread ? work() : DispatchQueue.main.async(execute: work)
    }

    /// The pending suggestions on `entry`, shaped like learned corrections so
    /// approve / reject reuse the pop-up paths.
    func pendingCorrections(for entry: DictionaryEntry) -> [LearnedCorrection] {
        if entry.isAutoLearned {
            return entry.unapprovedVariants.map {
                LearnedCorrection(variant: $0, term: entry.term, createdNewEntry: true, entryID: entry.id)
            }
        }
        return entry.pendingVariants.map {
            LearnedCorrection(variant: $0, term: entry.term, createdNewEntry: false, entryID: entry.id)
        }
    }

    /// Approves one correction. Approving one suggestion on a pending entry
    /// activates only that variant and keeps any other unapproved heard-forms
    /// in `pendingVariants`; on an already-approved entry it moves just that
    /// pending heard-form into `variants`.
    @discardableResult
    private func applyApprove(_ correction: LearnedCorrection) -> Bool {
        guard let entry = entries.first(where: { $0.id == correction.entryID })
            ?? entries.first(where: { $0.term.caseInsensitiveCompare(correction.term) == .orderedSame })
        else { return false }
        var approved = entry
        if entry.isAutoLearned {
            var remaining = entry.unapprovedVariants
            guard let index = remaining.firstIndex(where: {
                $0.caseInsensitiveCompare(correction.variant) == .orderedSame
            }) else { return false }
            let variant = remaining.remove(at: index)
            approved.variants = [variant]
            approved.pendingVariants = remaining
            approved.isAutoLearned = false
        } else {
            guard let index = entry.pendingVariants.firstIndex(where: {
                $0.caseInsensitiveCompare(correction.variant) == .orderedSame
            }) else { return false }
            let variant = approved.pendingVariants.remove(at: index)
            approved.variants = DictionaryEntry.union(approved.variants, [variant])
        }
        update(approved)
        return true
    }

    private func rebuildRegexCache() {
        var cache: [String: NSRegularExpression] = [:]
        var index: [String: [UUID]] = [:]
        // Pending suggestions are inert: no literal regex, no phonetic target.
        for entry in entries where !entry.isPendingApproval {
            for variant in entry.variants where !variant.isEmpty {
                let pattern = PhraseBoundaryPattern.wholePhrase(for: variant)
                if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                    cache[variant] = regex
                }
            }
            // The phonetic pass swaps a bare word token for the term verbatim,
            // so a term with edge punctuation would duplicate punctuation the
            // text already has (".net" -> "..NET"). Those terms are reachable
            // through the literal variant pass above only.
            guard PhraseBoundaryPattern.hasWordCharacterEdges(entry.term) else { continue }
            // A contraction is never jargon. A term the user added or approved
            // stays a target even when it is also an English word ("Aegis",
            // "Manna", "Tauri" are all in the system word list).
            guard !PhoneticMatcher.isContraction(entry.term),
                  !PhoneticMatcher.isProtectedHeardToken(entry.term) else { continue }
            let encoded = PhoneticMatcher.encode(entry.term)
            for code in [encoded.primary, encoded.secondary].compactMap({ $0 }) where !code.isEmpty {
                index[code, default: []].append(entry.id)
            }
        }
        variantRegexCache = cache
        phoneticIndex = index
    }

    // MARK: - CRUD

    func add(term: String, variants: [String]) {
        _ = addReturningID(term: term, variants: variants, isAutoLearned: false)
    }

    /// Same as `add`, but hands back the id of the created or merged-into
    /// entry so callers (namely `recordLearnedVariant`) can track what they
    /// just wrote without re-searching `entries` by term after the fact.
    /// Returns `nil` if the term was empty and nothing was created.
    @discardableResult
    private func addReturningID(term: String, variants: [String], isAutoLearned: Bool) -> UUID? {
        let cleanTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTerm.isEmpty else { return nil }
        let cleanVariants = variants
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !PhoneticMatcher.isProtectedEnglishPhrase($0) }

        var resultID: UUID?
        let mutate = {
            if let idx = self.entries.firstIndex(where: {
                $0.term.caseInsensitiveCompare(cleanTerm) == .orderedSame
            }) {
                var updated = self.entries[idx]
                var changed = false
                if !isAutoLearned && updated.isAutoLearned {
                    // Hand-adding the same term adopts it; Murmur's own
                    // heard-forms stay pending unless typed here too.
                    updated = updated.adoptedByUser()
                    changed = true
                }
                if !isAutoLearned {
                    let before = updated.pendingVariants.count
                    updated.pendingVariants.removeAll { pending in
                        cleanVariants.contains { $0.caseInsensitiveCompare(pending) == .orderedSame }
                    }
                    changed = changed || updated.pendingVariants.count != before
                }
                for variant in cleanVariants where !updated.variants.contains(where: {
                    $0.caseInsensitiveCompare(variant) == .orderedSame
                }) {
                    updated.variants.append(variant)
                    changed = true
                }
                if changed {
                    self.entries[idx] = updated
                    self.scheduleSave()
                }
                resultID = updated.id
                return
            }
            let newEntry = DictionaryEntry(
                term: cleanTerm,
                variants: cleanVariants,
                isAutoLearned: isAutoLearned
            )
            self.entries.append(newEntry)
            self.scheduleSave()
            resultID = newEntry.id
        }
        if Thread.isMainThread {
            mutate()
        } else {
            DispatchQueue.main.sync(execute: mutate)
        }
        return resultID
    }

    func update(_ entry: DictionaryEntry) {
        // Backstop: an empty term turns correct() into a word deleter
        // (variants replaced with ""). The edit UI guards this too.
        let cleanTerm = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTerm.isEmpty else { return }
        var cleaned = entry
        cleaned.term = cleanTerm
        cleaned.variants = entry.variants
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !PhoneticMatcher.isProtectedEnglishPhrase($0) }
        cleaned.pendingVariants = entry.pendingVariants
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { pending in
                !pending.isEmpty && !PhoneticMatcher.isProtectedEnglishPhrase(pending)
                    && !cleaned.variants.contains { $0.caseInsensitiveCompare(pending) == .orderedSame }
            }
        let mutate = {
            guard let idx = self.entries.firstIndex(where: { $0.id == cleaned.id }) else { return }
            if let otherIdx = self.entries.firstIndex(where: {
                $0.id != cleaned.id
                    && $0.term.caseInsensitiveCompare(cleaned.term) == .orderedSame
            }) {
                self.entries[otherIdx] = Self.absorbing(cleaned, into: self.entries[otherIdx])
                self.entries.removeAll { $0.id == cleaned.id }
            } else {
                self.entries[idx] = cleaned
            }
            self.scheduleSave()
        }
        Thread.isMainThread ? mutate() : DispatchQueue.main.async(execute: mutate)
    }

    /// Collapses entries that share a canonical term (case-insensitive) so
    /// "Khipu / Keepu" and "Khipu / Keefu" become one row with both variants.
    /// Keeps the first-seen id and casing; sums `fixCount`; manual wins over auto.
    static func mergingDuplicateTerms(_ entries: [DictionaryEntry]) -> [DictionaryEntry] {
        var result: [DictionaryEntry] = []
        var indexByTerm: [String: Int] = [:]
        for entry in entries {
            let key = entry.term.lowercased()
            if let idx = indexByTerm[key] {
                result[idx] = absorbing(entry, into: result[idx])
            } else {
                indexByTerm[key] = result.count
                result.append(entry)
            }
        }
        return result
    }

    private static func absorbing(_ donor: DictionaryEntry, into survivor: DictionaryEntry) -> DictionaryEntry {
        // Manual wins over auto, but a pending side's heard-forms stay
        // pending: a merge is not the user's OK.
        let bothPending = survivor.isAutoLearned && donor.isAutoLearned
        let survivorSide = bothPending ? survivor : survivor.adoptedByUser()
        let donorSide = bothPending ? donor : donor.adoptedByUser()
        var result = survivorSide
        result.variants = DictionaryEntry.union(survivorSide.variants, donorSide.variants)
        result.pendingVariants = DictionaryEntry.union(survivorSide.pendingVariants, donorSide.pendingVariants)
            .filter { pending in
                !result.variants.contains { $0.caseInsensitiveCompare(pending) == .orderedSame }
            }
        result.fixCount = survivor.fixCount + donor.fixCount
        result.isAutoLearned = bothPending
        return result
    }

    func delete(_ entry: DictionaryEntry) {
        let mutate = {
            // Deleting a rule Murmur learned on its own (never approved) is a
            // rejection: automated learning must not bring it back.
            let current = self.entries.first { $0.id == entry.id } ?? entry
            for variant in current.unapprovedVariants {
                self.rejectLearnCandidate(heard: variant, term: current.term)
            }
            self.entries.removeAll { $0.id == entry.id }
            self.scheduleSave()
        }
        Thread.isMainThread ? mutate() : DispatchQueue.main.async(execute: mutate)
    }

    // MARK: - Correction (literal, whole-word, MVP — no LLM layer)

    private struct LiteralMatch {
        let range: Range<String.Index>
        let utf16Location: Int
        let utf16Length: Int
        let ruleOrder: Int
        let entryID: UUID
        let term: String
    }

    /// Applies case-insensitive, whole-word replacement of each entry's
    /// variants with its canonical term. Increments `fixCount` per
    /// replacement actually performed and persists. Safe to call from any
    /// thread (mutation is hopped to main synchronously via a semaphore-free
    /// approach: callers on a background queue should tolerate the persisted
    /// counts landing slightly after return — the returned corrected string
    /// is always computed synchronously and correct immediately).
    func correct(_ text: String) -> (text: String, records: [CorrectionRecord]) {
        let active = activeEntries
        guard !active.isEmpty else { return (text, []) }

        var fixCounts: [UUID: Int] = [:]
        var records: [CorrectionRecord] = []

        // Collect all literal matches against the original text so one
        // replacement's output is never re-scanned and rewritten by another.
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var candidates: [LiteralMatch] = []
        var ruleOrder = 0

        // `variants` only: pending heard-forms and pending entries are inert.
        for entry in active {
            for variant in entry.variants {
                defer { ruleOrder += 1 }
                guard !variant.isEmpty else { continue }
                guard !PhoneticMatcher.isProtectedEnglishPhrase(variant) else { continue }
                guard !isBlocklisted(heard: variant, replaced: entry.term) else { continue }
                guard let regex = variantRegexCache[variant] else { continue }
                let matches = regex.matches(in: text, options: [], range: nsRange)
                for match in matches {
                    guard let range = Range(match.range, in: text) else { continue }
                    candidates.append(
                        LiteralMatch(
                            range: range,
                            utf16Location: match.range.location,
                            utf16Length: match.range.length,
                            ruleOrder: ruleOrder,
                            entryID: entry.id,
                            term: entry.term
                        )
                    )
                }
            }
        }

        var result: String
        var substitutedRanges: [NSRange] = []

        if candidates.isEmpty {
            result = text
        } else {
            candidates.sort { lhs, rhs in
                if lhs.utf16Location != rhs.utf16Location {
                    return lhs.utf16Location < rhs.utf16Location
                }
                if lhs.utf16Length != rhs.utf16Length {
                    return lhs.utf16Length > rhs.utf16Length
                }
                return lhs.ruleOrder < rhs.ruleOrder
            }

            result = ""
            var lastIndex = text.startIndex
            var utf16Offset = 0

            for candidate in candidates {
                guard candidate.range.lowerBound >= lastIndex else { continue }
                let unchanged = text[lastIndex..<candidate.range.lowerBound]
                result += unchanged
                utf16Offset += unchanged.utf16.count

                let heard = String(text[candidate.range])
                result += candidate.term
                let termUTF16Length = candidate.term.utf16.count
                if termUTF16Length > 0 {
                    substitutedRanges.append(NSRange(location: utf16Offset, length: termUTF16Length))
                }
                utf16Offset += termUTF16Length
                lastIndex = candidate.range.upperBound

                if CorrectionExtractor.normalizingTypography(heard) != CorrectionExtractor.normalizingTypography(candidate.term) {
                    fixCounts[candidate.entryID, default: 0] += 1
                    records.append(CorrectionRecord(heard: heard, replaced: candidate.term, source: .dictionary))
                }
            }

            result += text[lastIndex...]
        }

        result = applyPhoneticPass(
            to: result,
            excluding: substitutedRanges,
            fixCounts: &fixCounts,
            records: &records
        )

        guard !fixCounts.isEmpty else { return (result, records) }

        let apply = {
            for (id, count) in fixCounts {
                if let idx = self.entries.firstIndex(where: { $0.id == id }) {
                    self.entries[idx].fixCount += count
                }
            }
            self.scheduleSave()
        }
        Thread.isMainThread ? apply() : DispatchQueue.main.async(execute: apply)

        return (result, records)
    }

    private func applyPhoneticPass(
        to text: String,
        excluding excludedRanges: [NSRange] = [],
        fixCounts: inout [UUID: Int],
        records: inout [CorrectionRecord]
    ) -> String {
        guard let regex = wordTokenRegex else { return text }

        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: nsRange)
        guard !matches.isEmpty else { return text }

        var output = ""
        var lastIndex = text.startIndex

        for match in matches {
            guard let matchRange = Range(match.range, in: text) else { continue }
            output += text[lastIndex..<matchRange.lowerBound]
            let token = String(text[matchRange])

            let overlapsExcluded = excludedRanges.contains { excluded in
                excluded.location < match.range.location + match.range.length
                    && match.range.location < excluded.location + excluded.length
            }

            if !overlapsExcluded, let replacement = phoneticReplacement(for: token) {
                output += replacement.term
                fixCounts[replacement.entryID, default: 0] += 1
                records.append(
                    CorrectionRecord(
                        heard: token,
                        replaced: replacement.term,
                        source: replacement.source
                    )
                )
            } else {
                output += token
            }

            lastIndex = matchRange.upperBound
        }

        output += text[lastIndex...]
        return output
    }

    private struct PhoneticReplacement {
        let term: String
        let entryID: UUID
        let source: CorrectionSource
    }

    private func phoneticReplacement(for token: String) -> PhoneticReplacement? {
        guard !token.isEmpty else { return nil }
        guard !token.contains(where: \.isNumber) else { return nil }
        guard !PhoneticMatcher.isProtectedHeardToken(token, lexicon: lexicon) else { return nil }

        if activeEntries.contains(where: { $0.term.caseInsensitiveCompare(token) == .orderedSame }) {
            return nil
        }

        let encoded = PhoneticMatcher.encode(token)
        var tokenCodes = Set([encoded.primary])
        if let secondary = encoded.secondary { tokenCodes.insert(secondary) }

        var candidateIDs = Set<UUID>()
        for code in tokenCodes {
            if let ids = phoneticIndex[code] {
                candidateIDs.formUnion(ids)
            }
        }
        guard !candidateIDs.isEmpty else { return nil }

        var best: (entry: DictionaryEntry, distance: Int)?
        for entry in entries where candidateIDs.contains(entry.id) && !entry.isPendingApproval {
            guard !isBlocklisted(heard: token, replaced: entry.term) else { continue }
            let primaryKeyMatch = PhoneticMatcher.encode(entry.term).primary == encoded.primary
            guard PhoneticMatcher.guardAccepts(
                heard: token,
                candidate: entry.term,
                primaryKeyMatch: primaryKeyMatch,
                lexicon: lexicon
            ) else { continue }
            let distance = PhoneticMatcher.levenshteinDistance(token, entry.term)
            if let current = best {
                if distance < current.distance {
                    best = (entry, distance)
                }
            } else {
                best = (entry, distance)
            }
        }

        guard let winner = best else { return nil }
        return PhoneticReplacement(term: winner.entry.term, entryID: winner.entry.id, source: .phonetic)
    }

    // MARK: - Learn from corrections (History edit → Dictionary)

    /// Folds a user's manual History edit into the dictionary as one or more
    /// variant→term mappings, reusing `add`/`update`'s persistence path.
    ///
    /// When `userInitiated` is true (History Save), every changed word pair is
    /// learned — the user explicitly corrected the transcript and can undo via
    /// toast Reject or Dictionary Revert. The similarity gate only applies to
    /// automated callers.
    ///
    /// User-initiated learning also handles word-count changes when ASR splits
    /// one term into several words (e.g. "Get ignore" → "gitignore") or vice
    /// versa, by aligning unchanged suffixes around the changed run.
    /// - Parameter announce: When true (default), LearnEventsCoordinator shows
    ///   the system toast. Restore uses `announce: false` so no toast fires.
    @discardableResult
    func learn(
        from oldText: String,
        to newText: String,
        userInitiated: Bool = false,
        announce: Bool = true,
        observationID: UUID = UUID()
    ) -> [LearnedCorrection] {
        let old = oldText.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CorrectionExtractor.normalizingTypography(old) != CorrectionExtractor.normalizingTypography(new) else { return [] }

        let oldWords = tokenizeWords(old)
        let newWords = tokenizeWords(new)
        guard !oldWords.isEmpty, !newWords.isEmpty else { return [] }

        let recorded: [LearnedCorrection]
        if oldWords.count == newWords.count {
            recorded = learnSameWordCount(
                oldWords: oldWords,
                newWords: newWords,
                userInitiated: userInitiated,
                observationID: observationID
            )
        } else if userInitiated {
            recorded = learnAligned(oldWords: oldWords, newWords: newWords, userInitiated: true)
        } else {
            recorded = []
        }

        let batch = LearnBatch(corrections: recorded)
        // Skip empty batches (no-op learn / identical text) — coordinator
        // would ignore them; callers should not observe empty events.
        if !recorded.isEmpty {
            emitLearnBatch(batch, announce: announce)
        }

        return recorded
    }

    private func emitLearnBatch(_ batch: LearnBatch, announce: Bool) {
        let event = LearnBatchEvent(batch: batch, announce: announce)
        let fire: () -> Void = {
            self.onLearnBatch?(event)
        }
        Thread.isMainThread ? fire() : DispatchQueue.main.async(execute: fire)
    }

    private func learnSameWordCount(
        oldWords: [String],
        newWords: [String],
        userInitiated: Bool,
        observationID: UUID
    ) -> [LearnedCorrection] {
        let punctuation = CharacterSet.punctuationCharacters
        var recorded: [LearnedCorrection] = []
        var observedThisCall = false

        for (oldWord, newWord) in zip(oldWords, newWords) {
            guard oldWord != newWord else { continue }

            let strippedOld = oldWord.trimmingCharacters(in: punctuation)
            let strippedNew = newWord.trimmingCharacters(in: punctuation)
            guard isLearnableVariant(strippedOld), !strippedNew.isEmpty else { continue }
            // Case-only or typography-only ("it's" → "it’s") is presentation.
            guard CorrectionExtractor.normalizingTypography(strippedOld)
                .caseInsensitiveCompare(CorrectionExtractor.normalizingTypography(strippedNew)) != .orderedSame else { continue }

            if !userInitiated {
                let maxLen = max(strippedOld.count, strippedNew.count)
                let similarity = maxLen == 0 ? 0 : 1.0 - Double(editDistance(strippedOld, strippedNew)) / Double(maxLen)
                guard similarity >= Self.minLearnSimilarity else { continue }
                guard !isOrdinaryEnglish(strippedOld) else { continue }
                guard !isBlocklisted(heard: strippedOld, replaced: strippedNew),
                      !learnCandidates.isRejected(heard: strippedOld, term: strippedNew),
                      !hasVariant(strippedOld, forTerm: strippedNew) else { continue }
                // One sighting is never enough: promote only on the second
                // independent dictation (same observation never counts twice).
                let promoted = learnCandidates.observe(
                    heard: strippedOld,
                    term: strippedNew,
                    observationID: observationID,
                    now: learnClock()
                )
                observedThisCall = true
                guard promoted else { continue }
            }

            if let correction = recordLearnedVariant(
                strippedOld,
                mapsTo: strippedNew,
                respectBlocklist: !userInitiated
            ) {
                recorded.append(correction)
            }
        }

        if observedThisCall {
            saveLearnCandidates()
        }
        return recorded
    }

    /// Automated learning never treats an ordinary English word (or
    /// contraction) as a mishearing: "mark" → "Mock" or "we've" → "I've"
    /// would rewrite that word in every future dictation. Reuses the phonetic
    /// matcher's protected-token check and lexicon.
    private func isOrdinaryEnglish(_ heard: String) -> Bool {
        let words = CorrectionExtractor.normalizingTypography(heard)
            .split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return true }
        return words.allSatisfy { PhoneticMatcher.isProtectedHeardToken($0, lexicon: lexicon) }
    }

    private func hasVariant(_ variant: String, forTerm term: String) -> Bool {
        entries.contains { entry in
            entry.term.caseInsensitiveCompare(term) == .orderedSame
                && (entry.variants + entry.pendingVariants).contains { $0.caseInsensitiveCompare(variant) == .orderedSame }
        }
    }

    /// Aligns word sequences when counts differ — handles ASR splitting one term
    /// into multiple words (merge) or joining multiple heard words into one.
    private func learnAligned(
        oldWords: [String],
        newWords: [String],
        userInitiated: Bool
    ) -> [LearnedCorrection] {
        var recorded: [LearnedCorrection] = []
        var i = 0
        var j = 0

        while i < oldWords.count && j < newWords.count {
            if wordsMatch(oldWords[i], newWords[j]) {
                i += 1
                j += 1
                continue
            }

            if let merge = findMerge(oldWords: oldWords, newWords: newWords, startOld: i, startNew: j) {
                if isLearnableVariant(merge.variant),
                   let correction = recordLearnedVariant(
                    merge.variant,
                    mapsTo: merge.term,
                    respectBlocklist: !userInitiated
                ) {
                    recorded.append(correction)
                }
                i += merge.oldCount
                j += 1
                continue
            }

            if let split = findSplit(oldWords: oldWords, newWords: newWords, startOld: i, startNew: j) {
                if isLearnableVariant(split.variant),
                   let correction = recordLearnedVariant(
                    split.variant,
                    mapsTo: split.term,
                    respectBlocklist: !userInitiated
                ) {
                    recorded.append(correction)
                }
                i += 1
                j += split.newCount
                continue
            }

            let strippedOld = stripWord(oldWords[i])
            let strippedNew = stripWord(newWords[j])
            if isLearnableVariant(strippedOld),
               !strippedNew.isEmpty,
               strippedOld.caseInsensitiveCompare(strippedNew) != .orderedSame {
                if userInitiated,
                   let correction = recordLearnedVariant(
                    strippedOld,
                    mapsTo: strippedNew,
                    respectBlocklist: false
                   ) {
                    recorded.append(correction)
                }
            }
            i += 1
            j += 1
        }

        return recorded
    }

    private struct WordRunMapping {
        let variant: String
        let term: String
        let oldCount: Int
        let newCount: Int
    }

    /// Multiple heard words → one corrected word (e.g. "Get ignore" → "gitignore").
    private func findMerge(
        oldWords: [String],
        newWords: [String],
        startOld: Int,
        startNew: Int
    ) -> WordRunMapping? {
        let maxRun = min(4, oldWords.count - startOld)
        guard maxRun >= 2 else { return nil }

        for runLength in (2...maxRun).reversed() {
            let run = Array(oldWords[startOld..<(startOld + runLength)])
            let variant = run.map(stripWord).filter { !$0.isEmpty }.joined(separator: " ")
            let term = stripWord(newWords[startNew])
            guard !variant.isEmpty, !term.isEmpty else { continue }
            guard suffixesMatch(
                oldWords: oldWords,
                fromOld: startOld + runLength,
                newWords: newWords,
                fromNew: startNew + 1
            ) else { continue }

            return WordRunMapping(variant: variant, term: term, oldCount: runLength, newCount: 1)
        }

        return nil
    }

    /// One heard word → multiple corrected words (rare; symmetric to merge).
    private func findSplit(
        oldWords: [String],
        newWords: [String],
        startOld: Int,
        startNew: Int
    ) -> WordRunMapping? {
        let maxRun = min(4, newWords.count - startNew)
        guard maxRun >= 2 else { return nil }

        for runLength in (2...maxRun).reversed() {
            let run = Array(newWords[startNew..<(startNew + runLength)])
            let term = run.map(stripWord).filter { !$0.isEmpty }.joined(separator: " ")
            let variant = stripWord(oldWords[startOld])
            guard !variant.isEmpty, !term.isEmpty else { continue }
            guard suffixesMatch(
                oldWords: oldWords,
                fromOld: startOld + 1,
                newWords: newWords,
                fromNew: startNew + runLength
            ) else { continue }

            return WordRunMapping(variant: variant, term: term, oldCount: 1, newCount: runLength)
        }

        return nil
    }

    private func suffixesMatch(
        oldWords: [String],
        fromOld: Int,
        newWords: [String],
        fromNew: Int
    ) -> Bool {
        let restOld = Array(oldWords[fromOld...])
        let restNew = Array(newWords[fromNew...])
        guard restOld.count == restNew.count else { return false }
        guard !restOld.isEmpty else { return true }
        return zip(restOld, restNew).allSatisfy { wordsMatch($0, $1) }
    }

    private func stripWord(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet.punctuationCharacters)
    }

    private func wordsMatch(_ a: String, _ b: String) -> Bool {
        CorrectionExtractor.normalizingTypography(stripWord(a))
            .caseInsensitiveCompare(CorrectionExtractor.normalizingTypography(stripWord(b))) == .orderedSame
    }

    private func isLearnableVariant(_ stripped: String) -> Bool {
        // A one-letter variant ("I") would rewrite every occurrence of that
        // letter/pronoun from a single edit.
        let compact = stripped.filter { !$0.isWhitespace }
        guard compact.count > 1 else { return false }
        guard compact.rangeOfCharacter(from: .decimalDigits.inverted) != nil else { return false }
        return true
    }

    /// Records a single learned variant→term mapping: appends to an existing
    /// entry whose `term` matches `newWord` case-insensitively (deduping the
    /// variant case-insensitively), or creates a new entry. Returns the
    /// `LearnedCorrection` describing what happened (and where), or `nil` if
    /// the variant was already present and nothing changed.
    private func recordLearnedVariant(
        _ variant: String,
        mapsTo term: String,
        respectBlocklist: Bool = false
    ) -> LearnedCorrection? {
        guard CorrectionExtractor.normalizingTypography(variant)
            .caseInsensitiveCompare(CorrectionExtractor.normalizingTypography(term)) != .orderedSame else { return nil }
        if respectBlocklist, isBlocklisted(heard: variant, replaced: term) {
            return nil
        }
        if PhoneticMatcher.isProtectedEnglishPhrase(variant) {
            return nil
        }
        if let existing = entries.first(where: { $0.term.caseInsensitiveCompare(term) == .orderedSame }) {
            let alreadyPresent = (existing.variants + existing.pendingVariants)
                .contains { $0.caseInsensitiveCompare(variant) == .orderedSame }
            guard !alreadyPresent else { return nil }
            var updated = existing
            // A pending entry is inert as a whole; on an approved entry the
            // learned heard-form waits in `pendingVariants` for the user's OK.
            if existing.isAutoLearned {
                updated.variants.append(variant)
            } else {
                updated.pendingVariants.append(variant)
            }
            update(updated)
            return LearnedCorrection(variant: variant, term: term, createdNewEntry: false, entryID: existing.id)
        } else {
            guard let newID = addReturningID(term: term, variants: [variant], isAutoLearned: true) else { return nil }
            return LearnedCorrection(variant: variant, term: term, createdNewEntry: true, entryID: newID)
        }
    }

    /// Notifies toast teardown for correction identities undone outside
    /// `rejectLearnedBatch` (Revert / Never / degrade).
    func notifyUnlearned(_ identities: Set<UnlearnedCorrectionIdentity>) {
        guard !identities.isEmpty else { return }
        let fire: () -> Void = { self.onUnlearn?(identities) }
        Thread.isMainThread ? fire() : DispatchQueue.main.async(execute: fire)
    }

    /// Reverses a single learned correction: deletes the entry it created, or
    /// removes just the variant it appended to a pre-existing entry (keeping
    /// the entry and its other variants intact). Fires `onUnlearn` when a
    /// change was applied so LearnToastHUD can tear down matching toasts.
    @discardableResult
    func unlearn(_ correction: LearnedCorrection) -> Bool {
        let work = { () -> Bool in
            guard self.applyUnlearn(correction) else { return false }
            self.notifyUnlearned([UnlearnedCorrectionIdentity(correction)])
            return true
        }
        if Thread.isMainThread {
            return work()
        }
        var changed = false
        DispatchQueue.main.sync { changed = work() }
        return changed
    }

    /// Applies unlearn without `onUnlearn` (used by toast Reject).
    @discardableResult
    private func applyUnlearn(_ correction: LearnedCorrection) -> Bool {
        guard applyUnlearnRemovingVariant(correction) else { return false }
        rejectLearnCandidate(heard: correction.variant, term: correction.term)
        return true
    }

    private func applyUnlearnRemovingVariant(_ correction: LearnedCorrection) -> Bool {
        if let existing = entries.first(where: { $0.id == correction.entryID }) {
            return applyUnlearnToEntry(correction, existing, deleteIfCreatedAndEmpty: true)
        }
        // Duplicate-term merge drops absorbed ids; strip the variant on the
        // survivor instead of no-op. Never delete-by-term on a fallback hit.
        guard let fallback = entries.first(where: {
            $0.term.caseInsensitiveCompare(correction.term) == .orderedSame
        }) else {
            return false
        }
        return applyUnlearnToEntry(correction, fallback, deleteIfCreatedAndEmpty: false)
    }

    /// `createdNewEntry` used to mean "delete this whole row". After same-term
    /// merge the row may have gained other variants — strip only then.
    private func applyUnlearnToEntry(
        _ correction: LearnedCorrection,
        _ existing: DictionaryEntry,
        deleteIfCreatedAndEmpty: Bool
    ) -> Bool {
        if let index = existing.pendingVariants.firstIndex(where: {
            $0.caseInsensitiveCompare(correction.variant) == .orderedSame
        }) {
            var updated = existing
            updated.pendingVariants.remove(at: index)
            update(updated)
            return true
        }
        if correction.createdNewEntry {
            let others = existing.variants.filter {
                $0.caseInsensitiveCompare(correction.variant) != .orderedSame
            }
            if others.isEmpty {
                if deleteIfCreatedAndEmpty && existing.isAutoLearned {
                    delete(existing)
                    return true
                }
                var emptied = existing
                emptied.variants = []
                update(emptied)
                return true
            }
            var updated = existing
            updated.variants = others
            update(updated)
            return true
        }
        let before = existing.variants.count
        var updated = existing
        updated.variants.removeAll { $0.caseInsensitiveCompare(correction.variant) == .orderedSame }
        guard updated.variants.count != before else { return false }
        update(updated)
        return true
    }

    // MARK: - Tokenization

    private func tokenizeWords(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    // MARK: - Edit distance (similarity gate for `learn`)

    /// Damerau–Levenshtein distance (optimal string alignment variant: single
    /// transpositions of adjacent characters count as one edit, same as an
    /// insertion/deletion/substitution). Case-insensitive by comparing
    /// lowercased character arrays. This is the standard metric for "is this
    /// a typo of that" — it's what makes "teh"→"the" (distance 1, a
    /// transposition) and "wispr"→"whisper" (distance 2) read as near
    /// neighbors, while unrelated words score far apart.
    private func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a.lowercased())
        let b = Array(b.lowercased())
        let (m, n) = (a.count, b.count)
        guard m > 0 else { return n }
        guard n > 0 else { return m }

        // dp[i][j] = edit distance between a[0..<i] and b[0..<j]
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { dp[i][0] = i }
        for j in 0...n { dp[0][j] = j }

        for i in 1...m {
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var best = min(
                    dp[i - 1][j] + 1,      // deletion
                    dp[i][j - 1] + 1,      // insertion
                    dp[i - 1][j - 1] + cost // substitution (or match)
                )
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    best = min(best, dp[i - 2][j - 2] + cost) // transposition
                }
                dp[i][j] = best
            }
        }

        return dp[m][n]
    }
}
