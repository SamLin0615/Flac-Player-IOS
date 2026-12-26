import Foundation

struct SignalPath: Equatable {
    let codec: String
    let bitDepth: Int
    let sourceRate: Double
    let channels: Int
    let outputName: String
    let outputRoute: String
    let outputRate: Double?
    let exclusive: Bool
    var headphoneTrimDB: Double? = nil
    let alterations: [String]

    var bitPerfect: Bool { alterations.isEmpty }
    var badge: String { bitPerfect ? "Bit-perfect" : "Altered · " + alterations.joined(separator: " · ") }

    static func rateLabel(_ rate: Double) -> String { String(format: "%g", rate / 1000) }

    static func resampling(from source: Double, to destination: Double) -> String? {
        source == destination ? nil : "\(rateLabel(source))→\(rateLabel(destination)) kHz"
    }
}
