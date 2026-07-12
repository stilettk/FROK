import AVFoundation
import Foundation

enum SoundNormalization {
    static let targetDBFS = -20.0
    static let maxUserVolume = 1.5
    static let gainCeiling = 4.0
    static let rmsEpsilon = 1e-4

    static func analyze(buffer: AVAudioPCMBuffer) -> Double {
        let (rms, peak) = measure(buffer: buffer)
        return computeGain(rms: rms, peak: peak)
    }

    static func computeGain(rms: Double, peak: Double) -> Double {
        guard rms >= rmsEpsilon else { return 1.0 }

        let rmsDBFS = 20 * log10(rms)
        let rawGain = pow(10, (targetDBFS - rmsDBFS) / 20)
        let peakSafeGain = peak > 0 ? 1.0 / (peak * maxUserVolume) : Double.infinity

        return min(min(rawGain, peakSafeGain), gainCeiling)
    }

    private static func measure(buffer: AVAudioPCMBuffer) -> (rms: Double, peak: Double) {
        guard let channelData = buffer.floatChannelData else { return (0, 0) }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return (0, 0) }

        var sumOfSquares = 0.0
        var peak = 0.0

        for channel in 0..<channelCount {
            let samples = channelData[channel]
            for frame in 0..<frameCount {
                let sample = Double(samples[frame])
                sumOfSquares += sample * sample
                peak = max(peak, abs(sample))
            }
        }

        let sampleCount = frameCount * channelCount
        let rms = sqrt(sumOfSquares / Double(sampleCount))
        return (rms, peak)
    }
}
