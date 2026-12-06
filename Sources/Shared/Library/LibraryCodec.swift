import Foundation

/// The one place that reads and writes `{library}/.VideoLibrary/library.json`,
/// shared by the Mac and iOS apps so both produce byte-compatible files.
///
/// The format is a bare JSON array of `VideoItem` written with a plain
/// `JSONEncoder`, so dates are seconds since 2001-01-01. Don't add encoder
/// strategies: older Mac builds read these files.
enum LibraryCodec {
    struct NotALibrary: Error {}

    static func encode(_ items: [VideoItem]) throws -> Data {
        try JSONEncoder().encode(items)
    }

    /// Decodes each item on its own, so one malformed item (say, written by a
    /// newer or buggy build) is skipped instead of emptying the whole library.
    /// Throws only when the data isn't a JSON array at all.
    static func decodeItems(_ data: Data) throws -> (items: [VideoItem], skipped: Int) {
        let elements: [LenientItem]
        do {
            elements = try JSONDecoder().decode([LenientItem].self, from: data)
        } catch {
            throw NotALibrary()
        }
        let items = elements.compactMap(\.item)
        return (items, elements.count - items.count)
    }

    /// Reads a library.json; a missing or unreadable file gives an empty list.
    static func readItems(at url: URL) -> [VideoItem] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decodeItems(data) else { return [] }
        return decoded.items
    }

    /// Before starting over from a library.json that can't be read at all, keep
    /// a copy next to it rather than letting the next save overwrite it.
    static func preserveUnreadableFile(at url: URL) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("library.unreadable-\(stamp).json")
        try? FileManager.default.copyItem(at: url, to: backup)
    }

    private struct LenientItem: Decodable {
        let item: VideoItem?
        init(from decoder: Decoder) throws {
            item = try? VideoItem(from: decoder)
        }
    }
}
