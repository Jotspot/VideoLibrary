import Foundation
import Testing

@Suite struct AppVersionTests {
    @Test func parsesTagsAndPlainVersions() {
        #expect(AppVersion("v26.12.2")?.description == "26.12.2")
        #expect(AppVersion(" 26.12.2\n")?.description == "26.12.2")
        #expect(AppVersion("26.12") != nil)
        #expect(AppVersion("") == nil)
        #expect(AppVersion("26.x.1") == nil)
        #expect(AppVersion("26..1") == nil)
    }

    @Test func comparesNumericallyPartByPart() throws {
        let v = { (s: String) throws -> AppVersion in try #require(AppVersion(s)) }
        #expect(try v("26.12.10") > v("26.12.9"))
        #expect(try v("27.1.1") > v("26.12.9"))
        #expect(try v("26.12.2") > v("26.12.1"))
        #expect(try v("26.12") == v("26.12.0"))
        #expect(try !(v("26.12.1") < v("v26.12.1")))
    }

    @Test func readsChecksumsFile() {
        let sums = """
        e697a09a909bd409041090e57b26bb38d7944a76a035c1acf0e7630ef3e26d27  VideoLibrary.dmg
        2B111FA473A47B8C4E8B601625ECA13D98FE8161F05685DC8A9B37AE302FF05F *VideoLibrary.zip
        """
        #expect(ReleaseChecksums.sha256(for: "VideoLibrary.zip", in: sums)
                == "2b111fa473a47b8c4e8b601625eca13d98fe8161f05685dc8a9b37ae302ff05f")
        #expect(ReleaseChecksums.sha256(for: "VideoLibrary.dmg", in: sums)?.hasPrefix("e697") == true)
        #expect(ReleaseChecksums.sha256(for: "VideoLibrary.ipa", in: sums) == nil)
        #expect(ReleaseChecksums.sha256(for: "VideoLibrary.zip", in: "nothex  VideoLibrary.zip") == nil)
    }
}
