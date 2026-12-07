import Foundation

/// Decodes a JSON array one element at a time so a single bad record does not
/// throw away the rest of a store. Elements that fail to decode are counted
/// and skipped. A file that is not an array at all still throws, so callers
/// keep their whole-file quarantine path for that case.
struct LossyArray<Element: Decodable>: Decodable {
    let elements: [Element]
    let skippedCount: Int

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        var skipped = 0
        while !container.isAtEnd {
            do {
                decoded.append(try container.decode(Element.self))
            } catch {
                skipped += 1
                // A failed decode does not advance the cursor; consume the
                // bad element with a value that always decodes.
                _ = try? container.decode(DiscardedValue.self)
            }
        }
        elements = decoded
        skippedCount = skipped
    }

    private struct DiscardedValue: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

enum StoreRecovery {
    /// Copies `url` next to itself as `<name>.corrupt.<unix time>` so records
    /// that could not be decoded stay recoverable after the next save.
    /// Returns the copy's file name, or nil if the copy failed.
    @discardableResult
    static func preserveCopy(of url: URL) -> String? {
        let bak = URL(fileURLWithPath: url.path + ".corrupt.\(Int(Date().timeIntervalSince1970))")
        do {
            if FileManager.default.fileExists(atPath: bak.path) {
                try FileManager.default.removeItem(at: bak)
            }
            try FileManager.default.copyItem(at: url, to: bak)
            return bak.lastPathComponent
        } catch {
            return nil
        }
    }

    /// Banner text for a store that lost records on load.
    static func message(singular: String, plural: String, skipped: Int, backupName: String?) -> String {
        let what = skipped == 1 ? "1 \(singular) couldn't be read and was skipped." : "\(skipped) \(plural) couldn't be read and were skipped."
        if let backupName {
            return "\(what) The original file was kept as \(backupName) in the Murmur data folder."
        }
        return "\(what) A copy of the original file could not be saved."
    }
}
