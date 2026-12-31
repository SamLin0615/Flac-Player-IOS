import Foundation

struct PlaybackFailure: LocalizedError {
    let reason: String
    let cause: NSError

    init(_ reason: String) {
        self.init(reason, underlying: NSError(domain: "sam.flac-player.Playback", code: 1))
    }

    init(_ reason: String, status: Int32) {
        self.init(reason, underlying: NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
    }

    init(_ reason: String, underlying: Error) {
        self.reason = reason
        cause = underlying as NSError
    }

    var errorDescription: String? { reason }

    static func check(_ status: Int32, _ reason: String) throws {
        guard status == 0 else { throw PlaybackFailure(reason, status: status) }
    }
}
