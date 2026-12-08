import Foundation

/// Lifetime dictation counters behind the Insights tab. Kept apart from the
/// history list so they survive the history cap, deleted rows, and failed
/// rows never counting as words. Only successful dictations are recorded;
/// voice edits and failed transcriptions are skipped.
struct UsageStats: Codable, Equatable {
    /// Words per local calendar day, keyed "yyyy-MM-dd".
    var wordsByDayKey: [String: Int] = [:]
    /// Successful dictations ever recorded.
    var dictations: Int = 0

    var totalWords: Int { wordsByDayKey.values.reduce(0, +) }

    static func wordCount(_ text: String) -> Int {
        // Whitespace tokens, except that unspaced scripts (Chinese, Japanese,
        // Korean) are segmented, otherwise a whole sentence counts as 1 word.
        var count = 0
        for token in text.split(whereSeparator: \.isWhitespace) {
            if token.unicodeScalars.contains(where: isUnspacedScript) {
                var words = 0
                let string = String(token)
                string.enumerateSubstrings(in: string.startIndex..., options: .byWords) { _, _, _, _ in words += 1 }
                count += max(words, 1)
            } else {
                count += 1
            }
        }
        return count
    }

    private static func isUnspacedScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Words per day keyed by local start-of-day, for Insights.
    func wordsByDay(calendar: Calendar = .current) -> [Date: Int] {
        var result: [Date: Int] = [:]
        for (key, words) in wordsByDayKey {
            let parts = key.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3,
                  let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
            else { continue }
            result[calendar.startOfDay(for: date), default: 0] += words
        }
        return result
    }

    mutating func record(text: String, date: Date, calendar: Calendar = .current) {
        dictations += 1
        wordsByDayKey[Self.dayKey(for: date, calendar: calendar), default: 0] += Self.wordCount(text)
    }

    /// Rebuilds counters from retained history. Used once, when no counter
    /// file exists yet, so existing users keep what history still holds.
    static func seeded(from entries: [HistoryEntry], calendar: Calendar = .current) -> UsageStats {
        var stats = UsageStats()
        for entry in entries where entry.kind == .dictation && !entry.failed && entry.text != HistoryEntry.failedPlaceholderText {
            stats.record(text: entry.text, date: entry.date, calendar: calendar)
        }
        return stats
    }
}
