import Foundation
import CoreGraphics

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
    let artwork: CGImage?
    let songs: [Song]
}
