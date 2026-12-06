import Foundation
import Testing

@Suite struct SuggestionFilterTests {
    private func video(duration: Double? = 600, live: String? = nil, short: Bool? = false) -> SuggestedVideo {
        var video = SuggestedVideo(id: "x", title: "A video", channelTitle: "C", channelID: "c", thumbnailURL: nil,
                                   publishedAt: nil, duration: duration, source: .subscription)
        video.liveStatus = live
        video.isVerticalShort = short
        return video
    }

    @Test func hidesLivestreamsOnlyWhenAsked() {
        let filter = SuggestionFilter()
        #expect(!filter.allows(video(live: "is_live")))
        #expect(!filter.allows(video(live: "is_upcoming")))
        #expect(!filter.allows(video(live: "was_live")))
        #expect(filter.allows(video(live: "not_live")))
        #expect(SuggestionFilter(hideLivestreams: false).allows(video(live: "was_live")))
    }

    @Test func hidesShortsAndShortClips() {
        let filter = SuggestionFilter(minimumLength: 120)
        #expect(!filter.allows(video(short: true)))
        #expect(!filter.allows(video(duration: 90)))
        #expect(filter.allows(video(duration: 300)))
        #expect(SuggestionFilter(hideShorts: false).allows(video(duration: 20, short: true)))
    }
}

@Suite struct FormatSelectorH264Tests {
    @Test func acceptsH264LabelsAndPortraitVideos() {
        let selector = FormatSelector.video(resolution: .p1080, quality: .balanced)
        #expect(selector.contains("best[vcodec~='^(avc|h264)']"))
        #expect(selector.hasSuffix("bestvideo[vcodec~='^(avc|h264)']+bestaudio"))
    }
}
