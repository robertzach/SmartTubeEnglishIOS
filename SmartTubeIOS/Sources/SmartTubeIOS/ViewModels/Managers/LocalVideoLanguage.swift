#if os(iOS)
import AVFoundation
import CoreMedia
import Ear
import Foundation
import os

actor LocalVideoLanguage {
    static let shared = LocalVideoLanguage()
    private let ear = Ear()
    private let log = Logger(subsystem: "SmartTubeEnglish", category: "Ear")

    // Only analyze a single actual audio track. Never use a different CDN
    // audio rendition to authorize the current player item.
    func identify(asset: AVAsset) async -> String? {
        do {
            try Task.checkCancellation()
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard tracks.count == 1, let track = tracks.first else {
                log.notice("Skipped: ambiguous or unavailable audio tracks")
                return nil
            }
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 30, preferredTimescale: 600))
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            guard reader.startReading() else { return nil }
            defer { reader.cancelReading() }
            var samples: [Float] = []
            samples.reserveCapacity(480000)
            while samples.count < 480000, let buffer = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                let count = min(CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size, 480000 - samples.count)
                guard count > 0 else { continue }
                var chunk = [Float](repeating: 0, count: count)
                let status = chunk.withUnsafeMutableBytes { bytes in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { return nil }
                samples.append(contentsOf: chunk)
            }
            guard samples.count >= 160000 else {
                log.notice("Skipped: less than ten seconds of decoded audio")
                return nil
            }
            let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
            guard energy > 0.000064 else { return nil }
            let detection = try await ear.identify(samples: samples, sampleRate: 16000)
            try Task.checkCancellation()
            log.notice("Ear: language=\(detection.language ?? "unknown", privacy: .public) confidence=\(detection.confidence, privacy: .public) reliable=\(detection.isReliable, privacy: .public)")
            guard detection.isReliable, detection.confidence >= 0.90 else { return nil }
            return detection.language
        } catch {
            log.notice("Ear analysis unavailable: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
#endif
