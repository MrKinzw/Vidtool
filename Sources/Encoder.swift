import AVFoundation
import VideoToolbox

enum Encoder {
    /// Returns true when the output was written as HDR (HEVC 10-bit HLG).
    @discardableResult
    static func encode(_ src: URL, to dst: URL, fps: Int, hdr: Bool) throws -> Bool {
        try? FileManager.default.removeItem(at: dst)
        let asset = AVURLAsset(url: src)
        guard let video = asset.tracks(withMediaType: .video).first else { throw ToolError("ما فيه فيديو") }
        let comp = AVMutableVideoComposition(propertiesOf: asset)
        if fps > 0 {
            comp.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            comp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        }
        // HDR only when asked for and the source really is HDR
        let keepHDR = hdr && video.hasMediaCharacteristic(.containsHDRVideo)
        let primaries = keepHDR ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2
        let transfer = keepHDR ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2
        let matrix = keepHDR ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
        comp.colorPrimaries = primaries
        comp.colorTransferFunction = transfer
        comp.colorYCbCrMatrix = matrix

        var audioAsset: AVAsset = asset
        if asset.tracks(withMediaType: .audio).isEmpty {
            audioAsset = AVURLAsset(url: try silence(seconds: asset.duration.seconds))
        }

        let reader = try AVAssetReader(asset: asset)
        let audioReader = try AVAssetReader(asset: audioAsset)
        let videoOut = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings:
            [kCVPixelBufferPixelFormatTypeKey as String: keepHDR
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        videoOut.videoComposition = comp
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        let audioOut = AVAssetReaderAudioMixOutput(audioTracks: Array(audioAsset.tracks(withMediaType: .audio).prefix(1)), audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            AVChannelLayoutKey: layoutData, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        reader.add(videoOut)
        audioReader.add(audioOut)

        // short side capped at 1080, even dimensions
        let size = comp.renderSize
        let ratio = min(1, 1080 / min(size.width, size.height))
        func even(_ v: CGFloat) -> Int { Int(v * ratio / 2) * 2 }

        let writer = try AVAssetWriter(outputURL: dst, fileType: .mp4)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: keepHDR ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: primaries,
                AVVideoTransferFunctionKey: transfer,
                AVVideoYCbCrMatrixKey: matrix],
            AVVideoWidthKey: even(size.width), AVVideoHeightKey: even(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 18_000_000,
                AVVideoProfileLevelKey: keepHDR
                    ? kVTProfileLevel_HEVC_Main10_AutoLevel as String
                    : AVVideoProfileLevelH264MainAutoLevel]])
        videoIn.mediaTimeScale = 90000
        let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000])
        writer.add(videoIn)
        writer.add(audioIn)

        guard reader.startReading(), audioReader.startReading(), writer.startWriting() else {
            throw reader.error ?? audioReader.error ?? writer.error ?? ToolError("تعذر بدء الترميز")
        }
        writer.startSession(atSourceTime: .zero)
        let group = DispatchGroup()
        func pump(_ input: AVAssetWriterInput, _ output: AVAssetReaderOutput, _ label: String) {
            group.enter()
            var done = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: label)) {
                while !done && input.isReadyForMoreMediaData {
                    if let buffer = output.copyNextSampleBuffer(), input.append(buffer) { continue }
                    done = true
                    input.markAsFinished()
                    group.leave()
                }
            }
        }
        pump(videoIn, videoOut, "video")
        pump(audioIn, audioOut, "audio")
        group.wait()
        if let error = reader.error ?? audioReader.error { throw error }
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        if writer.status != .completed { throw writer.error ?? ToolError("فشل الترميز") }
        return keepHDR
    }

    static func silence(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("silence.caf")
        try? FileManager.default.removeItem(at: url)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        var left = Int(seconds * 48000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
        for c in 0..<2 { buffer.floatChannelData![c].initialize(repeating: 0, count: 48000) }
        while left > 0 {
            buffer.frameLength = AVAudioFrameCount(min(left, 48000))
            try file.write(from: buffer)
            left -= Int(buffer.frameLength)
        }
        return url
    }
}
