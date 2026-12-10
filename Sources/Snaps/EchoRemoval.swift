import AVFoundation
import Foundation

/// Takes the computer's sound that the microphone picked up out of a recording's microphone track, and mixes
/// what's left with the computer's sound. See EchoCanceller.swift for how.
///
/// `prepare` reads the recording once to find whether there is an echo and how late it arrives, then fits the
/// filters on a stretch where the computer was playing, so the echo is gone from the first second on.
final class EchoRemoval {
    static let rate = 48_000.0
    static let frameSize = 512
    /// The filter covers 213 ms of echo path: the speakers, the room, and the two sources' latencies.
    static let partitions = 20
    /// It starts this long before the estimated delay, for timestamps that wander a little.
    static let margin = 1920
    /// Below this, the correlation peak could be chance; see `EchoDelayEstimator.Estimate.confidence`.
    static let minimumConfidence: Float = 9
    static let warmUpSeconds = 20.0

    /// Decoded audio as the mix reads it: 48 kHz stereo float, interleaved.
    static let pcmSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    /// How late the echo arrives, in samples.
    let delay: Int
    let microphoneIsMono: Bool
    let systemIsMono: Bool
    /// How far the mixed output trails its input.
    var latency: Int { microphoneDelay + Self.frameSize }

    private let microphoneDelay: Int
    private let removers: [EchoRemover]
    private let microphoneLines: [DelayLine]
    private let referenceLines: [DelayLine]
    private let mixLines: [DelayLine]
    private let microphone: [FloatBuffer]
    private let reference: [FloatBuffer]
    private let system: [FloatBuffer]
    private let cleaned: [FloatBuffer]

    init(delay: Int, microphoneIsMono: Bool, systemIsMono: Bool) {
        self.delay = delay
        self.microphoneIsMono = microphoneIsMono
        self.systemIsMono = systemIsMono
        let N = Self.frameSize
        let shift = delay - Self.margin
        microphoneDelay = max(0, -shift)
        let microphones = microphoneIsMono ? 1 : 2
        let speakers = systemIsMono ? 1 : 2
        removers = (0..<microphones).map { _ in
            EchoRemover(frameSize: N, partitions: Self.partitions, speakers: speakers, rate: Self.rate)
        }
        microphoneLines = (0..<microphones).map { _ in DelayLine(delay: max(0, -shift)) }
        referenceLines = (0..<speakers).map { _ in DelayLine(delay: max(0, shift)) }
        mixLines = (0..<2).map { _ in DelayLine(delay: max(0, -shift) + N) }
        microphone = (0..<microphones).map { _ in FloatBuffer(N) }
        reference = (0..<speakers).map { _ in FloatBuffer(N) }
        system = (0..<2).map { _ in FloatBuffer(N) }
        cleaned = (0..<microphones).map { _ in FloatBuffer(N) }
    }

    /// Takes `frameSize` interleaved stereo frames of each, and writes the microphone without the echo plus
    /// the computer's sound, `latency` frames later.
    func process(microphone mic: UnsafePointer<Float>, system sys: UnsafePointer<Float>, into output: UnsafeMutablePointer<Float>) {
        let N = Self.frameSize
        for i in 0..<N {
            let left = sys[2 * i], right = sys[2 * i + 1]
            system[0][i] = left
            system[1][i] = right
            if systemIsMono {
                reference[0][i] = 0.5 * (left + right)
            } else {
                reference[0][i] = left
                reference[1][i] = right
            }
            if microphoneIsMono {
                microphone[0][i] = 0.5 * (mic[2 * i] + mic[2 * i + 1])
            } else {
                microphone[0][i] = mic[2 * i]
                microphone[1][i] = mic[2 * i + 1]
            }
        }
        for (line, buffer) in zip(referenceLines, reference) { line.process(buffer.pointer, count: N) }
        let references = reference.map { UnsafePointer($0.pointer) }
        for channel in removers.indices {
            microphoneLines[channel].process(microphone[channel].pointer, count: N)
            removers[channel].process(microphone: microphone[channel].pointer, references: references, output: cleaned[channel].pointer)
        }
        for (line, buffer) in zip(mixLines, system) { line.process(buffer.pointer, count: N) }
        let left = cleaned[0], right = cleaned[cleaned.count - 1]
        for i in 0..<N {
            output[2 * i] = left[i] + system[0][i]
            output[2 * i + 1] = right[i] + system[1][i]
        }
    }

    /// Keeps the fitted filters, and forgets the signal, to start again from the beginning.
    func rewind() {
        removers.forEach { $0.rewind() }
        (microphoneLines + referenceLines + mixLines).forEach { $0.reset() }
    }

    // MARK: Planning

    /// Reads the recording's computer sound (`system`) and microphone. Nil if the microphone didn't pick up
    /// the computer's sound, such as with headphones, or if the computer was silent.
    static func prepare(asset: AVAsset, system: AVAssetTrack, microphone: AVAssetTrack) throws -> EchoRemoval? {
        let reader = try AVAssetReader(asset: asset)
        let systemOutput = AVAssetReaderAudioMixOutput(audioTracks: [system], audioSettings: pcmSettings)
        let microphoneOutput = AVAssetReaderAudioMixOutput(audioTracks: [microphone], audioSettings: pcmSettings)
        guard reader.canAdd(systemOutput), reader.canAdd(microphoneOutput) else { throw MediaExportError.cannotRead }
        reader.add(systemOutput)
        reader.add(microphoneOutput)
        guard reader.startReading() else { throw reader.error ?? MediaExportError.cannotRead }
        let systemPCM = PCMReader(systemOutput)
        let microphonePCM = PCMReader(microphoneOutput)

        let chunk = 4800
        let sys = FloatBuffer(2 * chunk), mic = FloatBuffer(2 * chunk)
        let sysMono = FloatBuffer(chunk), micMono = FloatBuffer(chunk)
        let estimator = EchoDelayEstimator()
        var micSum = 0.0, micDifference = 0.0, sysSum = 0.0, sysDifference = 0.0
        var firstSound: Int?
        var position = 0
        while systemPCM.hasMore || microphonePCM.hasMore {
            systemPCM.read(chunk, into: sys.pointer)
            microphonePCM.read(chunk, into: mic.pointer)
            var energy: Float = 0
            for i in 0..<chunk {
                let sl = sys[2 * i], sr = sys[2 * i + 1], ml = mic[2 * i], mr = mic[2 * i + 1]
                sysMono[i] = 0.5 * (sl + sr)
                micMono[i] = 0.5 * (ml + mr)
                energy += sysMono[i] * sysMono[i]
                sysSum += Double((sl + sr) * (sl + sr))
                sysDifference += Double((sl - sr) * (sl - sr))
                micSum += Double((ml + mr) * (ml + mr))
                micDifference += Double((ml - mr) * (ml - mr))
            }
            // −60 dBFS: the computer is playing something.
            if firstSound == nil, energy / Float(chunk) > 1e-6 { firstSound = position }
            estimator.add(microphone: micMono.pointer, reference: sysMono.pointer, count: chunk)
            position += chunk
        }
        guard reader.status != .failed else { throw reader.error ?? MediaExportError.cannotRead }

        guard let firstSound, let estimate = estimator.finish() else { return nil }
        NSLog("Snaps: echo delay %.1f ms, confidence %.1f over %.0f s", Double(estimate.delay) / rate * 1000, estimate.confidence, estimate.activeSeconds)
        guard estimate.confidence >= minimumConfidence else { return nil }

        // Channels that differ by less than −30 dB are one channel.
        let removal = EchoRemoval(
            delay: estimate.delay,
            microphoneIsMono: micDifference <= 1e-3 * micSum,
            systemIsMono: sysDifference <= 1e-3 * sysSum
        )
        try removal.warmUp(asset: asset, system: system, microphone: microphone, from: max(0, Double(firstSound) / rate - 0.25))
        return removal
    }

    /// Fits the filters on the stretch from `start`, then rewinds.
    private func warmUp(asset: AVAsset, system: AVAssetTrack, microphone: AVAssetTrack, from start: Double) throws {
        let reader = try AVAssetReader(asset: asset)
        let origin = CMTime(seconds: start, preferredTimescale: 48_000)
        reader.timeRange = CMTimeRange(start: origin, duration: CMTime(seconds: Self.warmUpSeconds, preferredTimescale: 48_000))
        let systemOutput = AVAssetReaderAudioMixOutput(audioTracks: [system], audioSettings: Self.pcmSettings)
        let microphoneOutput = AVAssetReaderAudioMixOutput(audioTracks: [microphone], audioSettings: Self.pcmSettings)
        guard reader.canAdd(systemOutput), reader.canAdd(microphoneOutput) else { throw MediaExportError.cannotRead }
        reader.add(systemOutput)
        reader.add(microphoneOutput)
        guard reader.startReading() else { throw reader.error ?? MediaExportError.cannotRead }
        let systemPCM = PCMReader(systemOutput, origin: origin)
        let microphonePCM = PCMReader(microphoneOutput, origin: origin)
        let N = Self.frameSize
        let sys = FloatBuffer(2 * N), mic = FloatBuffer(2 * N), out = FloatBuffer(2 * N)
        while systemPCM.hasMore || microphonePCM.hasMore {
            systemPCM.read(N, into: sys.pointer)
            microphonePCM.read(N, into: mic.pointer)
            process(microphone: mic.pointer, system: sys.pointer, into: out.pointer)
        }
        guard reader.status != .failed else { throw reader.error ?? MediaExportError.cannotRead }
        rewind()
    }
}

/// The recording's microphone and computer sound mixed into one stereo stream, as sample buffers.
final class EchoFreeMix {
    private let removal: EchoRemoval
    private let microphone: PCMReader
    private let system: PCMReader
    private let format: CMAudioFormatDescription
    private let mic = FloatBuffer(2 * EchoRemoval.frameSize)
    private let sys = FloatBuffer(2 * EchoRemoval.frameSize)
    private let out = FloatBuffer(2 * EchoRemoval.frameSize)
    /// Output frames still to drop, while the processing's latency fills.
    private var skip: Int
    private var produced: Int64 = 0
    /// The length of the longer track, once both have run out.
    private var total: Int64?

    init(removal: EchoRemoval, microphone: AVAssetReaderOutput, system: AVAssetReaderOutput) throws {
        self.removal = removal
        self.microphone = PCMReader(microphone)
        self.system = PCMReader(system)
        skip = removal.latency
        var description = AudioStreamBasicDescription(
            mSampleRate: EchoRemoval.rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        var format: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &description,
            layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        )
        guard status == noErr, let format else { throw MediaExportError.cannotWrite }
        self.format = format
    }

    /// The next stretch of the mix, or nil at the end.
    func next() throws -> CMSampleBuffer? {
        let N = EchoRemoval.frameSize
        while true {
            if let total, produced >= total { return nil }
            microphone.read(N, into: mic.pointer)
            system.read(N, into: sys.pointer)
            if total == nil, !microphone.hasMore, !system.hasMore {
                total = max(microphone.end, system.end)
            }
            removal.process(microphone: mic.pointer, system: sys.pointer, into: out.pointer)
            let start = min(skip, N)
            skip -= start
            var count = N - start
            if let total { count = Int(min(Int64(count), total - produced)) }
            guard count > 0 else { continue }
            let time = CMTime(value: produced, timescale: CMTimeScale(EchoRemoval.rate))
            produced += Int64(count)
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(count * 8), mData: out.pointer + 2 * start)
            )
            guard let buffer = CMSampleBuffer.pcm(format, frames: count, at: time, copying: &list) else {
                throw MediaExportError.cannotWrite
            }
            return buffer
        }
    }
}

/// Decoded audio from a reader output, as interleaved stereo frames counted from `origin`, with silence
/// before the first sample, in any gap, and after the end.
final class PCMReader {
    private let output: AVAssetReaderOutput
    private let origin: CMTime
    private var pending: [Float] = []
    private var pendingIndex = 0
    private var pendingCount = 0
    /// The frame number of the first pending frame, and of the next frame to hand out.
    private var pendingStart: Int64 = 0
    private var position: Int64 = 0
    private var isFinished = false
    /// One past the last frame of actual audio.
    private(set) var end: Int64 = 0

    init(_ output: AVAssetReaderOutput, origin: CMTime = .zero) {
        self.output = output
        self.origin = origin
    }

    var hasMore: Bool {
        while pendingCount == 0, !isFinished { fetch() }
        return pendingCount > 0
    }

    /// Writes `frames` frames to `destination`.
    func read(_ frames: Int, into destination: UnsafeMutablePointer<Float>) {
        var filled = 0
        while filled < frames {
            if pendingCount > 0 {
                if pendingStart > position {
                    let gap = Int(min(Int64(frames - filled), pendingStart - position))
                    (destination + 2 * filled).update(repeating: 0, count: 2 * gap)
                    filled += gap
                    position += Int64(gap)
                    continue
                }
                let count = min(frames - filled, pendingCount)
                pending.withUnsafeBufferPointer {
                    (destination + 2 * filled).update(from: $0.baseAddress! + 2 * pendingIndex, count: 2 * count)
                }
                pendingIndex += count
                pendingCount -= count
                pendingStart += Int64(count)
                filled += count
                position += Int64(count)
            } else if isFinished {
                (destination + 2 * filled).update(repeating: 0, count: 2 * (frames - filled))
                position += Int64(frames - filled)
                filled = frames
            } else {
                fetch()
            }
        }
    }

    private func fetch() {
        guard let buffer = output.copyNextSampleBuffer() else {
            isFinished = true
            return
        }
        let frames = CMSampleBufferGetNumSamples(buffer)
        guard frames > 0, let data = CMSampleBufferGetDataBuffer(buffer),
              CMBlockBufferGetDataLength(data) >= frames * 8
        else { return }
        if pending.count < 2 * frames { pending = [Float](repeating: 0, count: 2 * frames) }
        let status = pending.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: frames * 8, destination: $0.baseAddress!)
        }
        guard status == noErr else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(buffer) - origin
        var start = time.isNumeric ? Int64((time.seconds * EchoRemoval.rate).rounded()) : position
        // A frame or two either way is rounding, not a gap.
        if abs(start - position) <= 2 { start = position }
        let skip = Int(min(Int64(frames), max(0, position - start)))
        pendingIndex = skip
        pendingCount = frames - skip
        pendingStart = start + Int64(skip)
        if pendingCount > 0 { end = max(end, pendingStart + Int64(pendingCount)) }
    }
}

/// Delays a signal by a fixed number of samples.
final class DelayLine {
    private let buffer: FloatBuffer
    private let delay: Int
    private var index = 0

    init(delay: Int) {
        self.delay = delay
        buffer = FloatBuffer(max(delay, 1))
    }

    func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        guard delay > 0 else { return }
        for i in 0..<count {
            let value = samples[i]
            samples[i] = buffer[index]
            buffer[index] = value
            index += 1
            if index == delay { index = 0 }
        }
    }

    func reset() {
        buffer.zero()
        index = 0
    }
}
