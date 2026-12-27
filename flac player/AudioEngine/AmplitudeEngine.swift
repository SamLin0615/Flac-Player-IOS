import Foundation
import AVFAudio

struct AmplitudeEngine {
    static func compute(for url: URL, bins: Int = 120, rms: Bool = false) -> [Float] {
        #if os(iOS)
        AudioLog.activity("waveform computation start")
        defer { AudioLog.activity("waveform computation end") }
        #endif
        guard bins > 0,
              let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false),
              file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return [] }
        var peaks = [Float](repeating: 0, count: bins)
        var squares = rms ? [Double](repeating: 0, count: bins) : []
        var samples = rms ? [Int](repeating: 0, count: bins) : []
        let total = file.length
        var position: AVAudioFramePosition = 0
        do {
            while position < total {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(65_536, total - position)))
                let count = Int(buffer.frameLength)
                guard count > 0, let channels = buffer.floatChannelData else { return [] }
                for frame in 0..<count {
                    let bin = min(bins - 1, Int(Double(position + Int64(frame)) / Double(total) * Double(bins)))
                    for channel in 0..<Int(buffer.format.channelCount) {
                        let value = abs(channels[channel][frame])
                        if value.isFinite {
                            if rms {
                                squares[bin] += Double(value) * Double(value)
                                samples[bin] += 1
                            } else {
                                peaks[bin] = max(peaks[bin], value)
                            }
                        }
                    }
                }
                position += Int64(count)
            }
        } catch { return [] }
        if rms {
            let levels = squares.indices.map { sqrt(squares[$0] / Double(max(1, samples[$0]))) }
            let maximum = levels.max() ?? 0
            return levels.map { maximum > 0 ? Float(max(0.08, sqrt($0 / maximum))) : 0.08 }
        }
        if let maximum = peaks.max(), maximum > 0 { return peaks.map { min(1, $0 / maximum) } }
        return peaks
    }
}
