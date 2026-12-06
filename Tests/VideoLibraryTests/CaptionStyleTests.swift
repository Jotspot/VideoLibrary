import Foundation
import Testing

@Suite struct CaptionStyleTests {
    @Test func oldOutlineBackgroundBecomesEdgeStyle() {
        let defaults = UserDefaults(suiteName: "CaptionStyleTests-\(UUID().uuidString)")!
        defaults.set("outline", forKey: CaptionPreference.background)
        CaptionPreference.migrate(defaults)
        #expect(defaults.string(forKey: CaptionPreference.background) == CaptionBackground.none.rawValue)
        #expect(defaults.string(forKey: CaptionPreference.edge) == CaptionEdge.outline.rawValue)
    }

    @Test func otherBackgroundsAreLeftAlone() {
        let defaults = UserDefaults(suiteName: "CaptionStyleTests-\(UUID().uuidString)")!
        defaults.set("box", forKey: CaptionPreference.background)
        CaptionPreference.migrate(defaults)
        #expect(defaults.string(forKey: CaptionPreference.background) == "box")
        #expect(defaults.string(forKey: CaptionPreference.edge) == nil)
    }
}
