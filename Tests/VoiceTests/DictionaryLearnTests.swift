import XCTest
@testable import Voice

final class DictionaryLearnTests: XCTestCase {

    private func makeStore() -> DictionaryStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dict-test-\(UUID().uuidString).json")
        return DictionaryStore(fileURL: url, blocklistFileURL: url.appendingPathExtension("blocklist"))
    }

    func testUserInitiatedLearnsDissimilarWords() {
        let store = makeStore()
        let learned = store.learn(
            from: "I met with banana yesterday",
            to: "I met with Schwartz yesterday",
            userInitiated: true
        )
        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned.first?.variant, "banana")
        XCTAssertEqual(learned.first?.term, "Schwartz")
        XCTAssertTrue(store.entries.contains { $0.term == "Schwartz" && $0.variants.contains("banana") })
    }

    func testAutomatedLearnSkipsDissimilarWords() {
        let store = makeStore()
        let learned = store.learn(
            from: "I met with banana yesterday",
            to: "I met with Schwartz yesterday",
            userInitiated: false
        )
        XCTAssertTrue(learned.isEmpty)
    }

    func testUserInitiatedLearnsMergedPhraseForDotFix() {
        let store = makeStore()
        let learned = store.learn(
            from: "foo dot bar",
            to: "foo.bar",
            userInitiated: true
        )
        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned.first?.variant, "foo dot bar")
        XCTAssertEqual(learned.first?.term, "foo.bar")
        XCTAssertEqual(store.correct("use foo dot bar here").text, "use foo dot bar here")
        store.approveLearnedBatch(LearnBatch(corrections: learned))
        XCTAssertEqual(store.correct("use foo dot bar here").text, "use foo.bar here")
    }

    func testUserInitiatedLearnsTypoFix() {
        let store = makeStore()
        let learned = store.learn(
            from: "fix teh spelling",
            to: "fix the spelling",
            userInitiated: true
        )
        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned.first?.variant, "teh")
        XCTAssertEqual(learned.first?.term, "the")
    }

    func testUserInitiatedLearnsSplitWordMerge() {
        let store = makeStore()
        let learned = store.learn(
            from: "Get ignore it.",
            to: "gitignore it",
            userInitiated: true
        )
        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned.first?.variant, "Get ignore")
        XCTAssertEqual(learned.first?.term, "gitignore")
        store.approveLearnedBatch(LearnBatch(corrections: learned))
        XCTAssertEqual(store.correct("Get ignore it.").text, "gitignore it.")
    }

    func testAutomatedLearnSkipsWordCountMismatch() {
        let store = makeStore()
        let learned = store.learn(
            from: "Get ignore it.",
            to: "gitignore it",
            userInitiated: false
        )
        XCTAssertTrue(learned.isEmpty)
    }

    func testAddSameTermMergesVariants() {
        let store = makeStore()
        store.add(term: "Khipu", variants: ["Keepu"])
        store.add(term: "khipu", variants: ["Keefu"])
        XCTAssertEqual(store.entries.count, 1)
        let entry = store.entries.first
        XCTAssertEqual(entry?.term, "Khipu")
        XCTAssertEqual(Set(entry?.variants.map { $0.lowercased() } ?? []), ["keepu", "keefu"])
    }

    func testAddSameTermDoesNotDuplicateVariant() {
        let store = makeStore()
        store.add(term: "Khipu", variants: ["Keepu"])
        store.add(term: "Khipu", variants: ["keepu"])
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.variants, ["Keepu"])
    }

    func testLoadMergesPersistedDuplicates() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dict-load-merge-\(UUID().uuidString).json")
        let keepuID = UUID()
        let payload: [DictionaryEntry] = [
            DictionaryEntry(id: keepuID, term: "Khipu", variants: ["Keepu"], fixCount: 4),
            DictionaryEntry(id: UUID(), term: "Khipu", variants: ["Keefu"], fixCount: 0)
        ]
        try JSONEncoder().encode(payload).write(to: url)

        let store = DictionaryStore(fileURL: url, blocklistFileURL: url.appendingPathExtension("blocklist"))
        XCTAssertEqual(store.entries.count, 1)
        let entry = try XCTUnwrap(store.entries.first)
        XCTAssertEqual(entry.id, keepuID)
        XCTAssertEqual(Set(entry.variants.map { $0.lowercased() }), ["keepu", "keefu"])
        XCTAssertEqual(entry.fixCount, 4)

        let reloaded = DictionaryStore(fileURL: url, blocklistFileURL: url.appendingPathExtension("blocklist"))
        XCTAssertEqual(reloaded.entries.count, 1)
        XCTAssertEqual(reloaded.entries.first?.id, keepuID)
    }

    func testUpdateRenamesIntoExistingMerges() {
        let store = makeStore()
        store.add(term: "Khipu", variants: ["Keepu"])
        store.add(term: "Keepoo", variants: ["Keefu"])
        XCTAssertEqual(store.entries.count, 2)
        guard var duplicate = store.entries.first(where: { $0.term == "Keepoo" }) else {
            return XCTFail("missing Keepoo entry")
        }
        duplicate.term = "Khipu"
        store.update(duplicate)
        XCTAssertEqual(store.entries.count, 1)
        let entry = store.entries.first
        XCTAssertEqual(entry?.term, "Khipu")
        XCTAssertEqual(Set(entry?.variants.map { $0.lowercased() } ?? []), ["keepu", "keefu"])
    }

    func testManualAddClearsAutoLearnedFlag() {
        let store = makeStore()
        _ = store.learn(from: "Keepu", to: "Khipu", userInitiated: true)
        XCTAssertEqual(store.entries.first?.isAutoLearned, true)
        store.add(term: "Khipu", variants: ["Keefu"])
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.isAutoLearned, false)
        // The hand-typed heard-form applies; Murmur's own stays a suggestion.
        XCTAssertEqual(store.entries.first?.variants, ["Keefu"])
        XCTAssertEqual(store.entries.first?.pendingVariants, ["Keepu"])
    }

    func testUnlearnCreatedNewPreservesOtherMergedVariants() {
        let store = makeStore()
        let learned = store.learn(from: "Keepu", to: "Khipu", userInitiated: true)
        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned.first?.createdNewEntry, true)
        store.add(term: "Khipu", variants: ["Keefu"])
        XCTAssertTrue(store.unlearn(learned[0]))
        XCTAssertEqual(store.entries.count, 1)
        let entry = store.entries.first
        XCTAssertEqual(entry?.term, "Khipu")
        XCTAssertEqual(Set(entry?.variants.map { $0.lowercased() } ?? []), ["keefu"])
    }

    func testUnlearnCreatedNewStillDeletesSoleVariantEntry() {
        let store = makeStore()
        let learned = store.learn(from: "Keepu", to: "Khipu", userInitiated: true)
        XCTAssertEqual(learned.count, 1)
        XCTAssertTrue(store.unlearn(learned[0]))
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testUnlearnFallsBackAfterDuplicateTermMerge() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dict-unlearn-merge-\(UUID().uuidString).json")
        let survivorID = UUID()
        let absorbedID = UUID()
        let payload: [DictionaryEntry] = [
            DictionaryEntry(
                id: survivorID,
                term: "Khipu",
                variants: ["Keepu"],
                fixCount: 1,
                isAutoLearned: true
            ),
            DictionaryEntry(
                id: absorbedID,
                term: "Khipu",
                variants: ["Keefu"],
                fixCount: 2,
                isAutoLearned: false
            )
        ]
        try JSONEncoder().encode(payload).write(to: url)

        let store = DictionaryStore(fileURL: url, blocklistFileURL: url.appendingPathExtension("blocklist"))
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.id, survivorID)

        let correction = LearnedCorrection(
            variant: "Keefu",
            term: "Khipu",
            createdNewEntry: true,
            entryID: absorbedID
        )
        XCTAssertTrue(store.unlearn(correction))
        let entry = try XCTUnwrap(store.entries.first)
        XCTAssertEqual(entry.id, survivorID)
        // Merging with a manual entry is not approval: Keepu stays pending.
        XCTAssertTrue(entry.variants.isEmpty)
        XCTAssertEqual(entry.pendingVariants, ["Keepu"])
        XCTAssertFalse(entry.isAutoLearned)
    }

    /// 2026-08-25 incident: ASR wrote "Type" for "the"; the user's hand-fix
    /// was offered as a learned rule mapping "Type" -> "the", which would have
    /// rewritten every legitimate "type" from then on. "type" is protected
    /// heard-side, so neither direction of that pair can be learned.
    /// (Typo fixes TO a function word, like "teh" -> "the", stay learnable.)
    func testLearnRefusesProtectedEnglishTerm() {
        let store = makeStore()
        for userInitiated in [true, false] {
            let learned = store.learn(
                from: "I like Type keyboard",
                to: "I like the keyboard",
                userInitiated: userInitiated
            )
            XCTAssertTrue(learned.isEmpty, "userInitiated=\(userInitiated)")
        }
        XCTAssertFalse(store.entries.contains { $0.term.caseInsensitiveCompare("the") == .orderedSame })
    }

    /// "type" is protected on the heard side too: no learned or phonetic rule
    /// may steal it as a variant of some jargon term.
    func testTypeIsProtectedHeardToken() {
        XCTAssertTrue(PhoneticMatcher.isProtectedHeardToken("type"))
        XCTAssertTrue(PhoneticMatcher.isProtectedHeardToken("Type"))
        let store = makeStore()
        let learned = store.learn(
            from: "use type here",
            to: "use Tauri here",
            userInitiated: true
        )
        XCTAssertTrue(learned.isEmpty)
    }

    func testSingleLetterEditDoesNotLearnPronounVariant() {
        let store = makeStore()
        let learned = store.learn(from: "I think", to: "We think", userInitiated: true)
        XCTAssertTrue(learned.isEmpty)
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testSplitLearningRefusesSingleLetterNumericAndPronounVariants() {
        let store = makeStore()
        for (old, new) in [("x", "ex axis"), ("42", "forty two"), ("we", "the team"), ("I", "the speaker")] {
            XCTAssertTrue(store.learn(from: old, to: new, userInitiated: true).isEmpty, old)
        }
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testMergeLearningRefusesNumericAndProtectedPronounPhrases() {
        let store = makeStore()
        for (old, new) in [("12 34", "1234"), ("we are", "weare"), ("I am", "iam")] {
            XCTAssertTrue(store.learn(from: old, to: new, userInitiated: true).isEmpty, old)
        }
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testSplitLearningStillLearnsOrdinaryVariant() {
        let store = makeStore()
        let learned = store.learn(from: "gitignore", to: "git ignore", userInitiated: true)
        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned.first?.variant, "gitignore")
        XCTAssertEqual(learned.first?.term, "git ignore")
    }

    func testRejectKeepsManuallyAdoptedEntryWithSoleLearnedVariant() throws {
        let store = makeStore()
        let learned = store.learn(from: "Keepu", to: "Khipu", userInitiated: true)
        XCTAssertEqual(learned.count, 1)
        store.add(term: "Khipu", variants: ["Keepu"])
        store.rejectLearnedBatch(LearnBatch(corrections: learned))
        let entry = try XCTUnwrap(store.entries.first)
        XCTAssertEqual(entry.id, learned.first?.entryID)
        XCTAssertEqual(entry.term, "Khipu")
        XCTAssertFalse(entry.isAutoLearned)
        XCTAssertTrue(entry.variants.isEmpty)
    }

    func testRejectStillDeletesUnadoptedLearnedEntry() {
        let store = makeStore()
        let learned = store.learn(from: "Keepu", to: "Khipu", userInitiated: true)
        XCTAssertEqual(learned.count, 1)
        store.rejectLearnedBatch(LearnBatch(corrections: learned))
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testCommonPronounsAreProtectedHeardTokens() {
        for word in ["i", "I", "us", "our", "your", "his", "her", "its", "them", "their", "me", "my", "we", "he", "she", "it"] {
            XCTAssertTrue(PhoneticMatcher.isProtectedHeardToken(word), word)
        }
    }

    // MARK: - Single-pass replacement, selective approval, numeric phonetic guard

    func testCorrectIsSinglePassAndDoesNotRewriteSubstitutedOutput() {
        let store = makeStore()
        store.add(term: "Beta", variants: ["Alpha"])
        store.add(term: "Gamma", variants: ["Beta"])

        let single = store.correct("Alpha")
        XCTAssertEqual(single.text, "Beta")
        XCTAssertEqual(single.records.count, 1)
        XCTAssertEqual(single.records.first?.heard, "Alpha")
        XCTAssertEqual(single.records.first?.replaced, "Beta")

        let both = store.correct("Alpha and Beta")
        XCTAssertEqual(both.text, "Beta and Gamma")
    }

    func testCorrectHandlesSwapCycleInSinglePass() {
        let store = makeStore()
        store.add(term: "Beta", variants: ["Alpha"])
        store.add(term: "Alpha", variants: ["Beta"])

        XCTAssertEqual(store.correct("Alpha Beta").text, "Beta Alpha")
    }

    func testCorrectPrefersLongestOverlappingMatchAtSameStart() {
        let store = makeStore()
        store.add(term: "Short", variants: ["foo"])
        store.add(term: "Long", variants: ["foo bar"])

        XCTAssertEqual(store.correct("foo bar").text, "Long")
    }

    func testCorrectDoesNotPhoneticRewriteLiteralReplacementOutput() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dict-single-pass-phonetic-\(UUID().uuidString).json")
        let store = DictionaryStore(
            fileURL: url,
            blocklistFileURL: url.appendingPathExtension("blocklist"),
            lexicon: RealWordLexicon { _ in false }
        )
        store.add(term: "Kipu Bar", variants: ["foob"])
        store.add(term: "Khipu", variants: [])

        XCTAssertEqual(store.correct("foob and Kipu").text, "Kipu Bar and Khipu")
    }

    func testApprovingOneSuggestionLeavesOtherAutoLearnedVariantsPending() throws {
        let store = makeStore()
        let first = store.learn(from: "banana", to: "Schwartz", userInitiated: true)
        let second = store.learn(from: "orange", to: "Schwartz", userInitiated: true)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.isAutoLearned, true)

        // Approving only "banana" must not approve "orange".
        store.approveLearnedBatch(LearnBatch(corrections: first))
        let afterFirst = try XCTUnwrap(store.entries.first)
        XCTAssertFalse(afterFirst.isAutoLearned)
        XCTAssertEqual(afterFirst.variants, ["banana"])
        XCTAssertEqual(afterFirst.pendingVariants, ["orange"])
        XCTAssertTrue(afterFirst.hasPendingSuggestion)
        XCTAssertEqual(store.correct("banana orange").text, "Schwartz orange")

        // The remaining suggestion can still be approved independently.
        store.approveLearnedBatch(LearnBatch(corrections: second))
        let afterSecond = try XCTUnwrap(store.entries.first)
        XCTAssertEqual(afterSecond.variants, ["banana", "orange"])
        XCTAssertTrue(afterSecond.pendingVariants.isEmpty)
        XCTAssertFalse(afterSecond.hasPendingSuggestion)
        XCTAssertEqual(store.correct("banana orange").text, "Schwartz Schwartz")
    }

    func testRejectingUnapprovedSiblingAfterApprovingOneSuggestionKeepsApprovedVariant() throws {
        let store = makeStore()
        let first = store.learn(from: "banana", to: "Schwartz", userInitiated: true)
        let second = store.learn(from: "orange", to: "Schwartz", userInitiated: true)

        store.approveLearnedBatch(LearnBatch(corrections: first))
        store.rejectLearnedBatch(LearnBatch(corrections: second))

        let entry = try XCTUnwrap(store.entries.first)
        XCTAssertEqual(entry.variants, ["banana"])
        XCTAssertTrue(entry.pendingVariants.isEmpty)
        XCTAssertTrue(store.isBlocklisted(heard: "orange", replaced: "Schwartz"))
        XCTAssertFalse(store.isBlocklisted(heard: "banana", replaced: "Schwartz"))
    }

    func testPhoneticCorrectionSkipsTokensContainingDigits() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dict-numeric-phonetic-\(UUID().uuidString).json")
        let store = DictionaryStore(
            fileURL: url,
            blocklistFileURL: url.appendingPathExtension("blocklist"),
            lexicon: RealWordLexicon { _ in false }
        )
        store.add(term: "IPv4", variants: [])
        store.add(term: "HTTP2", variants: [])
        store.add(term: "Khipu", variants: [])

        let result = store.correct("Switch from IPv6 to HTTP3 and Kipu")
        XCTAssertEqual(result.text, "Switch from IPv6 to HTTP3 and Khipu")
        XCTAssertEqual(result.records.map(\.heard), ["Kipu"])
        XCTAssertEqual(result.records.map(\.replaced), ["Khipu"])

        // Explicit literal variants containing digits still work.
        store.add(term: "IPv6", variants: ["ipv6-old"])
        XCTAssertEqual(store.correct("use ipv6-old").text, "use IPv6")
    }
}
