import Foundation
import Testing

@Suite struct MusicSearchTests {
    private func song(_ title: String, artist: String = "Blue Band", album: String = "First Album",
                      genre: String = "Rock", path: String = "/Music/song.mp3") -> Song {
        Song(id: UUID(), path: path, sourceID: UUID(), title: title, artist: artist, album: album,
             albumArtist: "", genre: genre, duration: 180, dateAdded: Date())
    }

    @Test func emptyQueryMatchesEverything() {
        let songs = [song("Alpha"), song("Bravo")]
        #expect(songs.matching(search: "").count == 2)
        #expect(songs.matching(search: "   ").count == 2)
    }

    @Test func matchesAnyFieldIgnoringCaseAndAccents() {
        #expect(song("Bravo Tune").matches(search: "bravo"))
        #expect(song("x", artist: "Beyoncé").matches(search: "beyonce"))
        #expect(song("x", album: "Night Drive").matches(search: "NIGHT"))
        #expect(song("x", genre: "Jazz").matches(search: "jazz"))
        #expect(song("Untitled", path: "/Music/Secret Track.mp3").matches(search: "secret"))
        #expect(!song("Bravo Tune").matches(search: "charlie"))
    }

    @Test func everyWordMustMatchSomewhere() {
        let s = song("Bravo Tune", artist: "Blue Band")
        #expect(s.matches(search: "band bravo"))
        #expect(s.matches(search: " tune  blue "))
        #expect(!s.matches(search: "bravo red"))
    }
}
