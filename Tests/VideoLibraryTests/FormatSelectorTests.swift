import Testing
@testable import VideoLibrary

@Suite("FormatSelector")
struct FormatSelectorTests {
    @Test("size and frame rate come from the format sort")
    func sortFields() {
        #expect(FormatSelector.sort(resolution: .p1080, quality: .best) == ["res:1080"])
        #expect(FormatSelector.sort(resolution: .p1080, quality: .balanced) == ["res:1080", "fps:30"])
        #expect(FormatSelector.sort(resolution: .best, quality: .smallerFile) == ["res:720", "fps:30"])
        // No height or fps filter: they picked 480p for 60 fps and vertical videos.
        let selector = FormatSelector.video(resolution: .p1080, quality: .balanced)
        #expect(selector.hasPrefix("bestvideo[vcodec^=avc1][ext=mp4]+bestaudio[ext=m4a]"))
        #expect(!selector.contains("height<=") && !selector.contains("fps<="))
        #expect(FormatSelector.video(resolution: .best, quality: .smallerFile).contains("abr<=128"))
    }

    @Test("lists each fallback once")
    func noDuplicates() {
        let parts = FormatSelector.video(resolution: .best, quality: .best).split(separator: "/")
        #expect(Set(parts).count == parts.count)
    }

    @Test("flags SABR's 360p as low, not a 480p pick")
    func lowResults() {
        #expect(FormatSelector.isLow(shortSide: 360, resolution: .best))
        #expect(!FormatSelector.isLow(shortSide: 720, resolution: .best))
        #expect(!FormatSelector.isLow(shortSide: 480, resolution: .p480))
        #expect(!FormatSelector.isLow(shortSide: nil, resolution: .best))
    }
}
