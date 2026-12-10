import Accelerate
import AVFoundation
import XCTest
@testable import Snaps

/// Plays made-up speech "through a room" into a made-up microphone and checks that the echo comes out
/// and the voice stays.
final class EchoCancellationTests: XCTestCase {
    private static let rate = 48_000.0

    // MARK: Building blocks

    func testFFTRoundTripsAndIsScaledByItsSize() {
        let fft = RealFFT(size: 1024)
        var noise = Noise(seed: 3)
        let input = (0..<1024).map { _ in noise.next() }
        let re = FloatBuffer(fft.bins), im = FloatBuffer(fft.bins), output = FloatBuffer(1024)
        input.withUnsafeBufferPointer { fft.forward($0.baseAddress!, re: re.pointer, im: im.pointer) }
        fft.inverse(re: re.pointer, im: im.pointer, into: output.pointer)
        for i in 0..<1024 { XCTAssertEqual(output[i], input[i], accuracy: 1e-5) }

        let cosine = (0..<1024).map { Float(cos(2 * Double.pi * 10 * Double($0) / 1024)) }
        cosine.withUnsafeBufferPointer { fft.forward($0.baseAddress!, re: re.pointer, im: im.pointer) }
        XCTAssertEqual(re[10], 0.5, accuracy: 1e-5)
        XCTAssertEqual(re[0], 0, accuracy: 1e-5)
        XCTAssertEqual(re[512], 0, accuracy: 1e-5)
    }

    func testDelayIsFoundUnderSomeoneTalking() throws {
        let reference = speech(seconds: 8, seed: 1)
        let echo = room(reference, delay: 0.037)
        let microphone = sum(echo, speech(seconds: 8, seed: 2, level: 0.2), floor(8))
        let estimate = try XCTUnwrap(estimateDelay(microphone: microphone, reference: reference))
        XCTAssertEqual(Double(estimate.delay) / Self.rate, 0.037, accuracy: 0.001)
        XCTAssertGreaterThan(estimate.confidence, EchoRemoval.minimumConfidence * 2)
    }

    func testEchoThatComesEarlyIsFoundToo() throws {
        // Should the microphone's timestamps run ahead of the computer's sound.
        let reference = speech(seconds: 6, seed: 4)
        let microphone = sum(Array(room(reference, delay: 0.002).dropFirst(Int(0.022 * Self.rate))) + [Float](repeating: 0, count: Int(0.022 * Self.rate)), floor(6))
        let estimate = try XCTUnwrap(estimateDelay(microphone: microphone, reference: reference))
        XCTAssertEqual(Double(estimate.delay) / Self.rate, -0.020, accuracy: 0.001)
        XCTAssertGreaterThan(estimate.confidence, EchoRemoval.minimumConfidence)
    }

    func testUnrelatedSoundIsNotTakenForAnEcho() {
        for seed in 0..<4 {
            let reference = speech(seconds: 10, seed: 10 + UInt64(seed))
            let microphone = sum(speech(seconds: 10, seed: 20 + UInt64(seed)), floor(10))
            let confidence = estimateDelay(microphone: microphone, reference: reference)?.confidence ?? 0
            XCTAssertLessThan(confidence, EchoRemoval.minimumConfidence * 0.75, "seed \(seed)")
        }
    }

    // MARK: Cancelling

    func testEchoIsRemoved() {
        let reference = speech(seconds: 12, seed: 5)
        let echo = room(reference, delay: 0.030)
        let microphone = sum(echo, floor(12))
        let cleaned = cancel(microphone: microphone, reference: reference, delay: Int(0.030 * Self.rate))
        let erle = decibels(energy(echo, from: 1, to: 12) / energy(cleaned, from: 1, to: 12))
        XCTAssertGreaterThan(erle, 30, "echo return loss enhancement")
    }

    func testVoiceSurvivesTalkingOverTheEcho() {
        let reference = speech(seconds: 12, seed: 6)
        let echo = room(reference, delay: 0.025, gain: 1)
        let voice = speech(seconds: 12, seed: 7)
        let microphone = sum(echo, voice, floor(12))
        let cleaned = cancel(microphone: microphone, reference: reference, delay: Int(0.025 * Self.rate))
        let before = decibels(energy(voice, from: 1, to: 12) / energy(subtract(microphone, voice), from: 1, to: 12))
        let after = decibels(energy(voice, from: 1, to: 12) / energy(subtract(cleaned, voice), from: 1, to: 12))
        XCTAssertLessThan(before, 3)
        XCTAssertGreaterThan(after, 17, "the voice, over what's left of the echo and any damage to it")
    }

    func testMicrophoneWithoutEchoIsHardlyTouched() {
        // A recording like this is mixed without echo removal; see testRecordingWithoutEchoIsMixedAsItWas.
        // Should the estimate ever be fooled, the voice still comes through nearly intact.
        let reference = speech(seconds: 10, seed: 8)
        let voice = sum(speech(seconds: 10, seed: 9), floor(10))
        let cleaned = cancel(microphone: voice, reference: reference, delay: 1440)
        let fidelity = decibels(energy(voice, from: 0.5, to: 10) / energy(subtract(cleaned, voice), from: 0.5, to: 10))
        XCTAssertGreaterThan(fidelity, 22)
    }

    func testMicrophoneIsUntouchedWhileTheComputerIsSilent() {
        let reference = sum(speech(seconds: 4, seed: 17), [Float](repeating: 0, count: 6 * 48_000))
        let voice = sum([Float](repeating: 0, count: 4 * 48_000) + speech(seconds: 6, seed: 18), floor(10))
        let cleaned = cancel(microphone: sum(room(reference, delay: 0.03), voice), reference: reference, delay: 1440)
        // From half a second after the computer goes quiet, when the room has too.
        let fidelity = decibels(energy(voice, from: 4.5, to: 10) / energy(subtract(cleaned, voice), from: 4.5, to: 10))
        XCTAssertGreaterThan(fidelity, 60)
    }

    func testEchoFromADistortingSpeakerIsReduced() {
        // Pushed hard, a speaker adds harmonics no linear filter can predict; the residual suppressor takes some of them.
        let reference = speech(seconds: 12, seed: 19)
        let echo = room(reference.map { tanh(4 * $0) / 4 }, delay: 0.025, gain: 1)
        let cleaned = cancel(microphone: sum(echo, floor(12)), reference: reference, delay: Int(0.025 * Self.rate))
        XCTAssertGreaterThan(decibels(energy(echo, from: 1, to: 12) / energy(cleaned, from: 1, to: 12)), 13)
    }

    func testEchoFromStereoSpeakersIsRemoved() {
        let left = speech(seconds: 12, seed: 11), right = speech(seconds: 12, seed: 12)
        let echo = sum(room(left, delay: 0.028, seed: 1), room(right, delay: 0.031, seed: 2))
        let microphone = sum(echo, floor(12))
        let removal = EchoRemoval(delay: Int(0.028 * Self.rate), microphoneIsMono: true, systemIsMono: false)
        let cleaned = runRemoval(removal, microphone: microphone, system: (left, right), warmUp: true)
        let erle = decibels(energy(echo, from: 1, to: 12) / energy(cleaned, from: 1, to: 12))
        XCTAssertGreaterThan(erle, 20)
    }

    // MARK: Recordings

    func testRecordingWithEchoIsMixedWithoutIt() async throws {
        let system = speech(seconds: 10, seed: 13)
        let echo = room(system, delay: 0.033)
        let tone = (0..<system.count).map { Float(0.1 * sin(2 * Double.pi * 1000 * Double($0) / Self.rate)) }
        let url = try makeRecording(system: system, microphone: sum(echo, tone, floor(10)))
        defer { try? FileManager.default.removeItem(at: url) }

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let removal = try XCTUnwrap(try EchoRemoval.prepare(asset: asset, system: tracks[0], microphone: tracks[1]))
        XCTAssertEqual(Double(removal.delay) / Self.rate, 0.033, accuracy: 0.001)
        XCTAssertTrue(removal.microphoneIsMono)
        XCTAssertTrue(removal.systemIsMono)

        let decodedSystem = try await decode(url, track: 0)
        let decodedMicrophone = try await decode(url, track: 1)
        try await MediaExport.mixAudioTracks(url)
        let mixed = try await decode(url, track: 0)
        XCTAssertEqual(mixed.count, decodedSystem.count, accuracy: 2048)

        // What the mix adds to the computer's sound should be the tone, and not the echo. (A mono source
        // is written to both channels 3 dB down, so the tone is measured rather than assumed.)
        let toneLevel = level(of: 1000, in: decodedMicrophone, from: 1, to: 9)
        let decodedTone = tone.map { $0 * Float(toneLevel / 0.1) }
        // Re-encoding the mix adds noise of its own, so look for the echo by its likeness to the recorded one.
        let added = subtract(subtract(mixed, decodedSystem), decodedTone)
        let recordedEcho = subtract(decodedMicrophone, decodedTone)
        let start = 48_000, end = Int(9.5 * 48_000)
        var likeness: Float = 0, size: Float = 0
        vDSP_dotpr(Array(added[start..<end]), 1, Array(recordedEcho[start..<end]), 1, &likeness, vDSP_Length(end - start))
        vDSP_svesq(Array(recordedEcho[start..<end]), 1, &size, vDSP_Length(end - start))
        XCTAssertLessThan(abs(likeness / size), 0.05, "the share of the echo left in the mix")
        XCTAssertEqual(level(of: 1000, in: mixed, from: 1, to: 9), toneLevel, accuracy: toneLevel * 0.06, "the voice keeps its level")
    }

    func testEchoIsRemovedFromCompressedTracks() async throws {
        // The mix works on the recording's AAC tracks, whose coding noise no filter can predict.
        let system = speech(seconds: 10, seed: 13)
        let echo = room(system, delay: 0.033)
        let url = try makeRecording(system: system, microphone: sum(echo, floor(10)))
        defer { try? FileManager.default.removeItem(at: url) }
        let decodedSystem = try await decode(url, track: 0)
        let decodedMicrophone = try await decode(url, track: 1)
        let cleaned = cancel(microphone: decodedMicrophone, reference: decodedSystem, delay: Int(0.033 * Self.rate))
        XCTAssertGreaterThan(decibels(energy(decodedMicrophone, from: 1, to: 9.5) / energy(cleaned, from: 1, to: 9.5)), 25)
    }

    func testRecordingWithoutEchoIsMixedAsItWas() async throws {
        let url = try makeRecording(system: speech(seconds: 6, seed: 14), microphone: sum(speech(seconds: 6, seed: 15), floor(6)))
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertNil(try EchoRemoval.prepare(asset: asset, system: tracks[0], microphone: tracks[1]))
    }

    func testRecordingWithSilentComputerIsMixedAsItWas() async throws {
        let url = try makeRecording(system: [Float](repeating: 0, count: 4 * 48_000), microphone: sum(speech(seconds: 4, seed: 16), floor(4)))
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertNil(try EchoRemoval.prepare(asset: asset, system: tracks[0], microphone: tracks[1]))
    }
}

// MARK: - Made-up signals

private struct Noise {
    var state: UInt64

    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

    /// Uniform in −1…1.
    mutating func next() -> Float {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return Float(Double((state &* 0x2545_F491_4F6C_DD1D) >> 11) / Double(1 << 53) * 2 - 1)
    }
}

/// Something with speech's rhythm and spectrum: a gliding voice with harmonics, breath and hiss,
/// in syllables, with pauses.
private func speech(seconds: Double, seed: UInt64, level: Float = 0.1) -> [Float] {
    let rate = 48_000.0
    var noise = Noise(seed: seed)
    let count = Int(seconds * rate)
    var output = [Float](repeating: 0, count: count)
    var phase = 0.0, low: Float = 0, previous: Float = 0
    let offset = Double(seed % 7) * 0.37
    for i in 0..<count {
        let t = Double(i) / rate
        let pitch = 140 + 45 * sin(2 * .pi * 0.6 * t + offset) + 15 * sin(2 * .pi * 2.3 * t)
        phase += 2 * .pi * pitch / rate
        var voiced = 0.0
        for harmonic in 1...8 { voiced += sin(Double(harmonic) * phase) / Double(harmonic) }
        let white = noise.next()
        low = 0.95 * low + 0.05 * white
        let hiss = white - previous
        previous = white
        let syllable = max(0, sin(2 * .pi * (3.1 + offset) * t + offset * 3))
        let pause = Int(t / 1.3 + offset).isMultiple(of: 4) ? 0.0 : 1.0
        let envelope = syllable * syllable * pause
        output[i] = Float(envelope) * (Float(0.5 * voiced) + 2 * low + 0.15 * hiss * Float(1 - syllable))
    }
    var rms: Float = 0
    vDSP_rmsqv(output, 1, &rms, vDSP_Length(count))
    return output.map { $0 * level / max(rms, 1e-9) }
}

/// `signal` through a room: a direct path `delay` seconds late, a few reflections, and a decaying tail.
private func room(_ signal: [Float], delay: Double, seed: UInt64 = 0, gain: Float = 0.4) -> [Float] {
    let start = Int(delay * 48_000)
    let tail = 9600
    var response = [Float](repeating: 0, count: start + tail)
    var noise = Noise(seed: 100 + seed)
    response[start] = 1
    response[start + 37 + Int(seed) * 5] += -0.4
    response[start + 91] += 0.3
    for i in 1..<tail {
        response[start + i] += 0.015 * noise.next() * exp(-Float(i) / 2400)
    }
    response = response.map { $0 * gain }
    let padded = [Float](repeating: 0, count: response.count - 1) + signal
    var output = [Float](repeating: 0, count: signal.count)
    response.withUnsafeBufferPointer { filter in
        vDSP_conv(padded, 1, filter.baseAddress! + filter.count - 1, -1, &output, 1, vDSP_Length(signal.count), vDSP_Length(filter.count))
    }
    return output
}

/// A microphone's own hiss, at −70 dBFS.
private func floor(_ seconds: Double) -> [Float] {
    var noise = Noise(seed: 999)
    return (0..<Int(seconds * 48_000)).map { _ in 0.000_55 * noise.next() }
}

private func sum(_ signals: [Float]...) -> [Float] {
    let count = signals.map(\.count).max() ?? 0
    var sum = [Float](repeating: 0, count: count)
    for signal in signals { for i in signal.indices { sum[i] += signal[i] } }
    return sum
}

private func subtract(_ a: [Float], _ b: [Float]) -> [Float] {
    (0..<min(a.count, b.count)).map { a[$0] - b[$0] }
}

private func energy(_ signal: [Float], from: Double, to: Double) -> Float {
    let start = Int(from * 48_000), end = min(Int(to * 48_000), signal.count)
    guard end > start else { return 0 }
    var sum: Float = 0
    signal.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + start, 1, &sum, vDSP_Length(end - start)) }
    return sum
}

private func decibels(_ ratio: Float) -> Float { 10 * log10(ratio) }

/// How loud `frequency` is, 1 for a full-scale sine.
private func level(of frequency: Double, in samples: [Float], from: Double, to: Double) -> Double {
    let start = Int(from * 48_000), count = Int((to - from) * 48_000)
    let coefficient = 2 * cos(2 * .pi * frequency / 48_000)
    var previous = 0.0, beforeThat = 0.0
    for index in start..<start + count {
        let current = Double(samples[index]) + coefficient * previous - beforeThat
        beforeThat = previous
        previous = current
    }
    let power = previous * previous + beforeThat * beforeThat - coefficient * previous * beforeThat
    return 2 * max(power, 0).squareRoot() / Double(count)
}

private func estimateDelay(microphone: [Float], reference: [Float]) -> EchoDelayEstimator.Estimate? {
    let estimator = EchoDelayEstimator()
    let count = min(microphone.count, reference.count)
    for start in stride(from: 0, to: count, by: 4800) {
        let length = min(4800, count - start)
        microphone.withUnsafeBufferPointer { mic in
            reference.withUnsafeBufferPointer { ref in
                estimator.add(microphone: mic.baseAddress! + start, reference: ref.baseAddress! + start, count: length)
            }
        }
    }
    return estimator.finish()
}

/// The microphone with the echo taken out, as a recording's mix would have it, lined up with the input.
private func cancel(microphone: [Float], reference: [Float], delay: Int) -> [Float] {
    let removal = EchoRemoval(delay: delay, microphoneIsMono: true, systemIsMono: true)
    return runRemoval(removal, microphone: microphone, system: (reference, reference), warmUp: true)
}

/// Runs mono `microphone` and stereo `system` through `removal`, optionally twice like the mix does, and
/// returns the cleaned microphone (the mix less the computer's sound).
private func runRemoval(_ removal: EchoRemoval, microphone: [Float], system: ([Float], [Float]), warmUp: Bool) -> [Float] {
    let N = EchoRemoval.frameSize
    let count = microphone.count
    let blocks = (count + removal.latency) / N + 1
    let out = FloatBuffer(2 * N), mic = FloatBuffer(2 * N), sys = FloatBuffer(2 * N)
    func pass(keep: Bool) -> [Float] {
        var mixed: [Float] = []
        for block in 0..<blocks {
            for i in 0..<N {
                let index = block * N + i
                let m = index < count ? microphone[index] : 0
                mic[2 * i] = m
                mic[2 * i + 1] = m
                sys[2 * i] = index < system.0.count ? system.0[index] : 0
                sys[2 * i + 1] = index < system.1.count ? system.1[index] : 0
            }
            removal.process(microphone: mic.pointer, system: sys.pointer, into: out.pointer)
            if keep { for i in 0..<N { mixed.append(out[2 * i]) } }
        }
        return mixed
    }
    if warmUp {
        _ = pass(keep: false)
        removal.rewind()
    }
    let mixed = Array(pass(keep: true).dropFirst(removal.latency).prefix(count))
    return subtract(mixed, system.0)
}

// MARK: - Files

/// An MP4 like a recording before its mix: a still picture, the computer's sound, then the microphone.
private func makeRecording(system: [Float], microphone: [Float]) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("SnapsEcho-\(UUID().uuidString).mp4")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
    ])
    let audio = (0..<2).map { _ in
        AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000,
        ])
    }
    for input in [video] + audio { writer.add(input) }
    XCTAssertTrue(writer.startWriting())
    writer.startSession(atSourceTime: .zero)

    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    let count = max(system.count, microphone.count)
    let chunk = 1024
    func wait(_ input: AVAssetWriterInput) { while !input.isReadyForMoreMediaData { usleep(1000) } }
    func frame(at seconds: Double) -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &pixels)
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels!, formatDescriptionOut: &description)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 600), decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels!, formatDescription: description!, sampleTiming: &timing, sampleBufferOut: &buffer)
        return buffer!
    }
    var nextFrame = 0.0
    for start in stride(from: 0, to: count, by: chunk) {
        let time = Double(start) / 48_000
        while nextFrame <= time {
            wait(video)
            video.append(frame(at: nextFrame))
            nextFrame += 0.5
        }
        for (input, samples) in zip(audio, [system, microphone]) {
            let length = min(chunk, count - start)
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length))!
            pcm.frameLength = AVAudioFrameCount(length)
            for i in 0..<length { pcm.floatChannelData![0][i] = start + i < samples.count ? samples[start + i] : 0 }
            let buffer = CMSampleBuffer.pcm(format.formatDescription, frames: length, at: CMTime(value: Int64(start), timescale: 48_000), copying: pcm.audioBufferList)!
            wait(input)
            input.append(buffer)
        }
    }
    for input in [video] + audio { input.markAsFinished() }
    writer.endSession(atSourceTime: CMTime(value: Int64(count), timescale: 48_000))
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
    return url
}

/// The left channel of audio track `track`, decoded at 48 kHz.
private func decode(_ url: URL, track: Int) async throws -> [Float] {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderAudioMixOutput(audioTracks: [tracks[track]], audioSettings: EchoRemoval.pcmSettings)
    reader.add(output)
    reader.startReading()
    let pcm = PCMReader(output)
    var samples: [Float] = []
    let chunk = FloatBuffer(2 * 4800)
    while pcm.hasMore {
        pcm.read(4800, into: chunk.pointer)
        for i in 0..<4800 { samples.append(chunk[2 * i]) }
    }
    return Array(samples.prefix(Int(pcm.end)))
}
