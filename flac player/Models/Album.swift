import Foundation

struct Album: Identifiable {
    struct ID: Hashable {
        let artist: String
        let title: String
        let compilation: Bool
    }
    let id: ID
    let title: String
    let artist: String
    let year: Int?
    let artworkSong: Song?
    let songs: [Song]
}
