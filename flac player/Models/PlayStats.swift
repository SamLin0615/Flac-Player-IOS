import Foundation

struct PlayStats: Codable, Equatable {
    var playCount: Int = 0
    var lastPlayed: Date?
}
