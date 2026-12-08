import Foundation
import Testing

@Suite struct InstallLocationTests {
    private let home = "/Users/sam"

    private func destination(_ path: String, translocated: Bool = false) -> String? {
        InstallLocation.preferredDestination(appPath: path, home: home, isTranslocated: translocated)
    }

    @Test func staysInApplicationsFolders() {
        #expect(destination("/Applications/VideoLibrary.app") == nil)
        #expect(destination("/Users/sam/Applications/VideoLibrary.app") == nil)
        #expect(destination("/Applications/Media/VideoLibrary.app") == nil)
    }

    @Test func movesTemporaryPlacesToApplications() {
        #expect(destination("/Users/sam/Downloads/VideoLibrary.app") == InstallLocation.applicationsApp)
        #expect(destination("/Users/sam/Downloads/VideoLibrary 2/VideoLibrary.app") == InstallLocation.applicationsApp)
        #expect(destination("/Users/sam/Desktop/VideoLibrary.app") == InstallLocation.applicationsApp)
        #expect(destination("/Volumes/VideoLibrary/VideoLibrary.app") == InstallLocation.applicationsApp)
        #expect(destination("/private/var/folders/x/AppTranslocation/1/d/VideoLibrary.app", translocated: true)
                == InstallLocation.applicationsApp)
    }

    @Test func leavesOtherPlacesAlone() {
        #expect(destination("/Users/sam/Projects/video library/VideoLibrary.app") == nil)
        #expect(destination("/Users/samuel/Downloads/VideoLibrary.app") == nil)   // someone else's home
    }

    @Test func diskImagesAreNotRemoved() {
        #expect(!InstallLocation.canRemoveOriginal(at: "/Volumes/VideoLibrary/VideoLibrary.app"))
        #expect(InstallLocation.canRemoveOriginal(at: "/Users/sam/Downloads/VideoLibrary.app"))
    }

    @Test func quotesForTheShell() {
        #expect(InstallLocation.shellQuoted("/Applications/Video Library.app") == "'/Applications/Video Library.app'")
        #expect(InstallLocation.shellQuoted("it's") == "'it'\\''s'")
    }
}
