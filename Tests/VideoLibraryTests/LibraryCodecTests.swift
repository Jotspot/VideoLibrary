import Foundation
import Testing
@testable import VideoLibrary

@Suite("LibraryCodec")
struct LibraryCodecTests {
    private func item(_ id: String, path: String? = nil) -> VideoItem {
        VideoItem(ytdlpID: id, title: "Title \(id)", uploader: "Uploader", uploaderID: "u",
                  duration: 60, videoFilePath: path, status: .downloaded,
                  watchProgress: 12, watchProgressUpdatedAt: Date(timeIntervalSinceReferenceDate: 1000))
    }

    @Test("round-trips items, including the progress timestamp")
    func roundTrip() throws {
        let items = [item("a"), item("b", path: "/x/Uploader/b.mp4")]
        let decoded = try LibraryCodec.decodeItems(LibraryCodec.encode(items))
        #expect(decoded.items == items)
        #expect(decoded.skipped == 0)
    }

    @Test("writes dates as seconds since 2001, like older Mac builds")
    func dateFormat() throws {
        let json = try #require(String(data: LibraryCodec.encode([item("a")]), encoding: .utf8))
        #expect(json.contains("\"watchProgressUpdatedAt\":1000"))
    }

    @Test("reads a file written before watchProgressUpdatedAt existed")
    func oldFile() throws {
        let json = """
        [{"id":"7E9E1F4C-6A0B-4F4B-9C8E-2B1D7B0E8A11","ytdlpID":"abc","title":"Old","uploader":"U",
          "uploaderID":"u","duration":10,"description":"","tags":[],"subtitlePaths":{},
          "status":"downloaded","watchProgress":5,"dateAdded":700000000}]
        """
        let decoded = try LibraryCodec.decodeItems(Data(json.utf8))
        #expect(decoded.items.count == 1)
        #expect(decoded.items[0].watchProgress == 5)
        #expect(decoded.items[0].watchProgressUpdatedAt == nil)
    }

    @Test("skips one malformed item instead of emptying the library")
    func skipsBadItem() throws {
        var array = try JSONSerialization.jsonObject(with: LibraryCodec.encode([item("a"), item("b")])) as! [Any]
        array.insert(["title": "missing everything"], at: 1)
        let data = try JSONSerialization.data(withJSONObject: array)
        let decoded = try LibraryCodec.decodeItems(data)
        #expect(decoded.items.map(\.ytdlpID) == ["a", "b"])
        #expect(decoded.skipped == 1)
    }

    @Test("rejects data that isn't a library at all")
    func rejectsGarbage() {
        #expect(throws: LibraryCodec.NotALibrary.self) {
            try LibraryCodec.decodeItems(Data("{\"not\":\"an array\"}".utf8))
        }
    }
}

@Suite("LibraryPaths")
struct LibraryPathsTests {
    @Test("relativizes and absolutizes against a root")
    func relative() {
        #expect(LibraryPaths.relativize("/Movies/VL/Up/v.mp4", root: "/Movies/VL") == "Up/v.mp4")
        #expect(LibraryPaths.relativize("/Movies/VL/Up/v.mp4", root: "/Movies/VL/") == "Up/v.mp4")
        #expect(LibraryPaths.relativize("/Movies/VLX/Up/v.mp4", root: "/Movies/VL") == nil)
        #expect(LibraryPaths.absolutize("Up/v.mp4", root: "/Movies/VL/") == "/Movies/VL/Up/v.mp4")
    }

    @Test("rebases downloads by their uploader/file tail")
    func rebaseDownload() {
        let old = "/var/mobile/Containers/Data/Application/OLD/Documents/VideoLibrary/Uploader/Title [id].mp4"
        #expect(LibraryPaths.rebase(old, onto: "/new/root") == "/new/root/Uploader/Title [id].mp4")
    }

    @Test("rebases app data and imports by their folder")
    func rebaseAppFolders() {
        #expect(LibraryPaths.rebase("/Volumes/Old/VL/.VideoLibrary/imported/x.jpg", onto: "/Volumes/New/Lib")
                == "/Volumes/New/Lib/.VideoLibrary/imported/x.jpg")
        #expect(LibraryPaths.rebase("/Users/a/Movies/VL/Imported/sub/clip.mov", onto: "/r")
                == "/r/Imported/sub/clip.mov")
    }

    @Test("leaves paths already under the root alone")
    func alreadyUnderRoot() {
        #expect(LibraryPaths.rebase("/r/Up/v.mp4", onto: "/r") == "/r/Up/v.mp4")
    }

    @Test("rebases an item's missing files but keeps linked files that exist")
    func rebaseItem() {
        var item = VideoItem(ytdlpID: "local-1", title: "t", uploader: "Imported", uploaderID: "imported", duration: 1)
        item.videoFilePath = "/Users/a/Desktop/clip.mov"          // linked import, still there
        item.thumbnailPath = "/old/root/.VideoLibrary/imported/1.jpg"   // moved with the library
        item.subtitlePaths = ["en": "/old/root/Up/clip.en.vtt"]
        let existing: Set<String> = ["/Users/a/Desktop/clip.mov"]
        let rebased = LibraryPaths.rebase(item, onto: "/new", fileExists: existing.contains)
        #expect(rebased.videoFilePath == "/Users/a/Desktop/clip.mov")
        #expect(rebased.thumbnailPath == "/new/.VideoLibrary/imported/1.jpg")
        #expect(rebased.subtitlePaths["en"] == "/new/Up/clip.en.vtt")
    }
}
