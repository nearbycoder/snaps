import Accelerate
import Foundation

// Echo cancellation for recordings that have both the computer's sound and the microphone.
//
// Played through speakers, the computer's sound reaches the microphone a few dozen milliseconds later,
// colored by the room. Mixed with the clean copy ScreenCaptureKit captured, it sounds like an echo.
// ScreenCaptureKit doesn't cancel it, and Apple's voice processing only cancels the app's own playback
// (and turns every other app down), so Snaps takes the echo out after recording, when the clean copy is
// available as the reference: it finds how late the echo arrives, then an adaptive filter learns the path
// from the speakers to the microphone and subtracts what it predicts, and a gentle spectral stage takes
// out what's left. The microphone is left alone when no echo is found, such as with headphones.
//
// The adaptive filter follows Speex's MDF echo canceller (Jean-Marc Valin, "On Adjusting the Learning Rate
// in Frequency Domain Echo Cancellation With Double-Talk", 2007): a multidelay block frequency-domain filter
// whose learning rate follows how much echo is left, so talking over the computer's sound doesn't throw it
// off, and a second "foreground" filter that only takes over from the adapting one when it does better.

/// Zeroed floats on the heap, for vDSP.
final class FloatBuffer {
    let pointer: UnsafeMutablePointer<Float>
    let count: Int

    init(_ count: Int) {
        self.count = count
        pointer = .allocate(capacity: max(count, 1))
        pointer.initialize(repeating: 0, count: max(count, 1))
    }

    deinit { pointer.deallocate() }

    subscript(index: Int) -> Float {
        get { pointer[index] }
        set { pointer[index] = newValue }
    }

    func zero() { pointer.update(repeating: 0, count: count) }
}

/// Complex spectra of `bins` bins each, stored as separate real and imaginary parts.
final class Spectra {
    let re: FloatBuffer
    let im: FloatBuffer
    let bins: Int
    let count: Int

    init(count: Int, bins: Int) {
        self.count = count
        self.bins = bins
        re = FloatBuffer(count * bins)
        im = FloatBuffer(count * bins)
    }

    func split(_ index: Int = 0) -> DSPSplitComplex {
        DSPSplitComplex(realp: re.pointer + index * bins, imagp: im.pointer + index * bins)
    }

    func copy(from other: Spectra) {
        re.pointer.update(from: other.re.pointer, count: count * bins)
        im.pointer.update(from: other.im.pointer, count: count * bins)
    }

    func zero() {
        re.zero()
        im.zero()
    }
}

/// A real FFT of a power-of-two size. `forward` divides by the size and `inverse` doesn't, so each undoes
/// the other. Spectra have `size / 2 + 1` bins, from DC to Nyquist.
final class RealFFT {
    let size: Int
    let bins: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let packedRe: FloatBuffer
    private let packedIm: FloatBuffer

    init(size: Int) {
        precondition(size >= 4 && size & (size - 1) == 0, "FFT size must be a power of two")
        self.size = size
        bins = size / 2 + 1
        log2n = vDSP_Length(size.trailingZeroBitCount)
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        packedRe = FloatBuffer(size / 2)
        packedIm = FloatBuffer(size / 2)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// `size` samples in, `bins` bins out.
    func forward(_ input: UnsafePointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        let half = size / 2
        var split = DSPSplitComplex(realp: re, imagp: im)
        input.withMemoryRebound(to: DSPComplex.self, capacity: half) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
        // vDSP packs the (real) Nyquist bin into DC's imaginary part.
        re[half] = im[0]
        im[0] = 0
        im[half] = 0
        // vDSP's forward transform comes out doubled.
        var scale = 1 / Float(2 * size)
        vDSP_vsmul(re, 1, &scale, re, 1, vDSP_Length(bins))
        vDSP_vsmul(im, 1, &scale, im, 1, vDSP_Length(bins))
    }

    func forward(_ input: UnsafePointer<Float>, into spectra: Spectra, at index: Int = 0) {
        let split = spectra.split(index)
        forward(input, re: split.realp, im: split.imagp)
    }

    /// `bins` bins in, `size` samples out.
    func inverse(re: UnsafePointer<Float>, im: UnsafePointer<Float>, into output: UnsafeMutablePointer<Float>) {
        let half = size / 2
        packedRe.pointer.update(from: re, count: half)
        packedIm.pointer.update(from: im, count: half)
        packedIm[0] = re[half]
        var split = DSPSplitComplex(realp: packedRe.pointer, imagp: packedIm.pointer)
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
        output.withMemoryRebound(to: DSPComplex.self, capacity: half) {
            vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half))
        }
    }

    func inverse(_ spectra: Spectra, at index: Int = 0, into output: UnsafeMutablePointer<Float>) {
        let split = spectra.split(index)
        inverse(re: split.realp, im: split.imagp, into: output)
    }
}

// MARK: - Adaptive filter

/// Subtracts the echo of one or more reference channels (the speakers) from one microphone channel,
/// a block of `frameSize` samples at a time, with no delay.
final class EchoCanceller {
    let frameSize: Int
    let speakers: Int
    let partitions: Int

    /// How much of the echo the filter's estimate leaves behind, 0.005…1. The residual suppressor uses it.
    private(set) var leak: Float = 1
    /// Whether the filter has learned enough to be trusted.
    private(set) var isAdapted = false

    // Signals are handled at 16-bit scale, which the constants below (Speex's) are tuned for.
    private static let scale: Float = 32768
    private static let preemphasis: Float = 0.9
    private static let minimumLeak: Float = 0.005

    private let bins: Int
    private let windowSize: Int
    private let fft: RealFFT
    private let spectralAverage: Float
    private let beta0: Float
    private let betaMax: Float
    private let powerSmoothing: Float

    /// The far end's recent spectra, a ring of `partitions + 1` blocks per speaker, newest at `head`.
    private let X: Spectra
    private var head = 0
    /// The adapting ("background") filter, and the one whose output is used ("foreground").
    private let W: Spectra
    private let foreground: Spectra
    private let E: Spectra
    private let Y: Spectra
    private let PHI: Spectra

    private let farEnd: FloatBuffer
    private let input: FloatBuffer
    private let scratch: FloatBuffer
    private let foregroundEcho: FloatBuffer
    private let backgroundEcho: FloatBuffer
    private let backgroundError: FloatBuffer
    private let crossfade: FloatBuffer
    private let power: FloatBuffer
    private let power1: FloatBuffer
    private let weight: FloatBuffer
    private let Rf: FloatBuffer
    private let Yf: FloatBuffer
    private let Xf: FloatBuffer
    private let Eh: FloatBuffer
    private let Yh: FloatBuffer
    private var prop: [Float]

    private var memX: [Float]
    private var memD: Float = 0
    private var memE: Float = 0
    private var Pey: Float = 1
    private var Pyy: Float = 1
    private var Davg1: Float = 0
    private var Davg2: Float = 0
    private var Dvar1: Float = 0
    private var Dvar2: Float = 0
    private var sumAdapt: Float = 0
    private var count = 0
    private var saturated = 0

    init(frameSize: Int, partitions: Int, speakers: Int, rate: Double) {
        precondition(partitions >= 2 && speakers >= 1)
        self.frameSize = frameSize
        self.partitions = partitions
        self.speakers = speakers
        windowSize = 2 * frameSize
        bins = frameSize + 1
        fft = RealFFT(size: windowSize)
        spectralAverage = Float(Double(frameSize) / rate)
        beta0 = Float(2 * Double(frameSize) / rate)
        betaMax = Float(0.5 * Double(frameSize) / rate)
        powerSmoothing = 0.35 / Float(partitions)

        X = Spectra(count: (partitions + 1) * speakers, bins: bins)
        W = Spectra(count: partitions * speakers, bins: bins)
        foreground = Spectra(count: partitions * speakers, bins: bins)
        E = Spectra(count: 1, bins: bins)
        Y = Spectra(count: 1, bins: bins)
        PHI = Spectra(count: 1, bins: bins)

        farEnd = FloatBuffer(speakers * windowSize)
        input = FloatBuffer(frameSize)
        scratch = FloatBuffer(windowSize)
        foregroundEcho = FloatBuffer(frameSize)
        backgroundEcho = FloatBuffer(frameSize)
        backgroundError = FloatBuffer(frameSize)
        crossfade = FloatBuffer(windowSize)
        for i in 0..<windowSize {
            crossfade[i] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(windowSize)))
        }
        power = FloatBuffer(bins)
        power1 = FloatBuffer(bins)
        weight = FloatBuffer(bins)
        Rf = FloatBuffer(bins)
        Yf = FloatBuffer(bins)
        Xf = FloatBuffer(bins)
        Eh = FloatBuffer(bins)
        Yh = FloatBuffer(bins)
        for i in 0..<bins { power1[i] = 1 }
        memX = [Float](repeating: 0, count: speakers)
        prop = Self.initialProportions(partitions)
    }

    /// Ratio of about 10 between the learning rates of the first and last partitions, until the filter has adapted.
    private static func initialProportions(_ partitions: Int) -> [Float] {
        let decay = exp(-2.4 / Float(partitions))
        var values = [Float](repeating: 0.7, count: partitions)
        for i in 1..<partitions { values[i] = values[i - 1] * decay }
        let sum = values.reduce(0, +)
        return values.map { 0.8 * $0 / sum }
    }

    /// Forgets the signal it has seen but keeps what it has learned about the echo path, to run the same
    /// recording again from its beginning with a filter that already fits.
    func rewind() {
        farEnd.zero()
        X.zero()
        E.zero()
        head = 0
        memX = [Float](repeating: 0, count: speakers)
        memD = 0
        memE = 0
        Davg1 = 0
        Davg2 = 0
        Dvar1 = 0
        Dvar2 = 0
        saturated = 0
    }

    private func reset() {
        rewind()
        W.zero()
        foreground.zero()
        power.zero()
        Eh.zero()
        Yh.zero()
        for i in 0..<bins { power1[i] = 1 }
        Pey = 1
        Pyy = 1
        leak = 1
        isAdapted = false
        sumAdapt = 0
        prop = Self.initialProportions(partitions)
    }

    private func slot(_ age: Int, speaker: Int) -> Int {
        ((head + age) % (partitions + 1)) * speakers + speaker
    }

    /// Y = Σ filter · X over every partition and speaker.
    private func respond(_ filter: Spectra) {
        Y.zero()
        var y = Y.split()
        var sum = Y.split()
        let length = vDSP_Length(bins)
        for j in 0..<partitions {
            for k in 0..<speakers {
                var w = filter.split(j * speakers + k)
                var x = X.split(slot(j, speaker: k))
                vDSP_zvma(&w, 1, &x, 1, &sum, 1, &y, 1, length)
            }
        }
    }

    /// Takes `frameSize` microphone samples and the same span of each speaker's signal, and writes the
    /// microphone with the echo taken out to `output`. `output` may be `microphone`.
    func process(microphone: UnsafePointer<Float>, references: [UnsafePointer<Float>], output: UnsafeMutablePointer<Float>) {
        let N = frameSize
        let n = vDSP_Length(N)
        let length = vDSP_Length(bins)
        let scale = Self.scale
        let preemphasis = Self.preemphasis
        count += 1

        // Pre-emphasis whitens speech and music a little, which helps the filter converge.
        var clipped = false
        for i in 0..<N {
            let value = microphone[i] * scale
            if abs(value) >= 32000 { clipped = true }
            input[i] = value - preemphasis * memD
            memD = value
        }
        var Sxx: Float = 0
        for k in 0..<speakers {
            let x = farEnd.pointer + k * windowSize
            x.update(from: x + N, count: N)
            let reference = references[k]
            var mem = memX[k]
            for i in 0..<N {
                let value = reference[i] * scale
                x[N + i] = value - preemphasis * mem
                mem = value
            }
            memX[k] = mem
            var energy: Float = 0
            vDSP_svesq(x + N, 1, &energy, n)
            Sxx += energy
        }

        head = (head + partitions) % (partitions + 1)
        for k in 0..<speakers {
            fft.forward(farEnd.pointer + k * windowSize, into: X, at: slot(0, speaker: k))
        }

        // The foreground filter's echo estimate.
        respond(foreground)
        fft.inverse(Y, into: scratch.pointer)
        foregroundEcho.pointer.update(from: scratch.pointer + N, count: N)
        var Sff: Float = 0
        for i in 0..<N {
            let error = input[i] - foregroundEcho[i]
            Sff += error * error
        }

        // Adapt the background filter to the last block's error.
        if isAdapted { adjustProportions() }
        if saturated == 0 {
            var e = E.split()
            var phi = PHI.split()
            for j in 0..<partitions {
                vDSP_vsmul(power1.pointer, 1, &prop[j], weight.pointer, 1, length)
                for k in 0..<speakers {
                    var x = X.split(slot(j + 1, speaker: k))
                    var weighted = PHI.split()
                    vDSP_zvcmul(&x, 1, &e, 1, &phi, 1, length)
                    vDSP_zrvmul(&phi, 1, weight.pointer, 1, &weighted, 1, length)
                    var w = W.split(j * speakers + k)
                    var updated = W.split(j * speakers + k)
                    vDSP_zvadd(&w, 1, &phi, 1, &updated, 1, length)
                }
            }
        } else {
            saturated -= 1
        }
        // Keep each partition a linear (not circular) convolution. Like Speex's AUMDF, only some
        // partitions are constrained each block, which costs much less and works as well.
        for j in 0..<partitions where j == 0 || count % (partitions - 1) == j - 1 {
            for k in 0..<speakers {
                let index = j * speakers + k
                fft.inverse(W, at: index, into: scratch.pointer)
                (scratch.pointer + N).update(repeating: 0, count: N)
                fft.forward(scratch.pointer, into: W, at: index)
            }
        }

        // The background filter's echo estimate.
        respond(W)
        fft.inverse(Y, into: scratch.pointer)
        backgroundEcho.pointer.update(from: scratch.pointer + N, count: N)
        var Dbf: Float = 10
        var See: Float = 0
        for i in 0..<N {
            let difference = foregroundEcho[i] - backgroundEcho[i]
            Dbf += difference * difference
            let error = input[i] - backgroundEcho[i]
            backgroundError[i] = error
            See += error * error
        }

        // Two filters: hand over to the background filter when it does significantly better,
        // and start it over from the foreground one when it does significantly worse.
        let difference = Sff - See
        Davg1 = 0.6 * Davg1 + 0.4 * difference
        Davg2 = 0.85 * Davg2 + 0.15 * difference
        Dvar1 = 0.36 * Dvar1 + 0.16 * Sff * Dbf
        Dvar2 = 0.7225 * Dvar2 + 0.0225 * Sff * Dbf
        if difference * abs(difference) > Sff * Dbf
            || Davg1 * abs(Davg1) > 0.5 * Dvar1
            || Davg2 * abs(Davg2) > 0.25 * Dvar2 {
            Davg1 = 0; Davg2 = 0; Dvar1 = 0; Dvar2 = 0
            foreground.copy(from: W)
            // Cross-fade between the two estimates so the switch doesn't click.
            for i in 0..<N {
                foregroundEcho[i] = crossfade[i + N] * foregroundEcho[i] + crossfade[i] * backgroundEcho[i]
            }
        } else if -difference * abs(difference) > 4 * Sff * Dbf
            || -Davg1 * abs(Davg1) > 4 * Dvar1
            || -Davg2 * abs(Davg2) > 4 * Dvar2 {
            W.copy(from: foreground)
            backgroundEcho.pointer.update(from: foregroundEcho.pointer, count: N)
            for i in 0..<N { backgroundError[i] = input[i] - backgroundEcho[i] }
            See = Sff
            Davg1 = 0; Davg2 = 0; Dvar1 = 0; Dvar2 = 0
        }

        // The output: the microphone less the foreground estimate, with the pre-emphasis undone.
        for i in 0..<N {
            let value = input[i] - foregroundEcho[i] + preemphasis * memE
            memE = value
            output[i] = value / scale
        }
        if clipped, saturated == 0 { saturated = 1 }

        // The background filter's error and echo spectra, for the next block's update.
        scratch.pointer.update(repeating: 0, count: N)
        (scratch.pointer + N).update(from: backgroundError.pointer, count: N)
        fft.forward(scratch.pointer, into: E)
        (scratch.pointer + N).update(from: backgroundEcho.pointer, count: N)
        fft.forward(scratch.pointer, into: Y)
        var Sey: Float = 0
        var Syy: Float = 0
        var Sdd: Float = 0
        vDSP_dotpr(backgroundError.pointer, 1, backgroundEcho.pointer, 1, &Sey, n)
        vDSP_svesq(backgroundEcho.pointer, 1, &Syy, n)
        vDSP_svesq(input.pointer, 1, &Sdd, n)

        // Start over if the filter has blown up.
        let bound = Float(windowSize) * 1e12
        guard Sff.isFinite, See.isFinite, Syy.isFinite, Sxx.isFinite, Sey.isFinite,
              Sff < bound, Syy < bound, Sxx < bound
        else {
            reset()
            return
        }
        See = max(See, Float(windowSize) * 100)

        var e = E.split()
        var y = Y.split()
        vDSP_zvmags(&e, 1, Rf.pointer, 1, length)
        vDSP_zvmags(&y, 1, Yf.pointer, 1, length)
        Xf.zero()
        for k in 0..<speakers {
            var x = X.split(slot(0, speaker: k))
            vDSP_zvmags(&x, 1, scratch.pointer, 1, length)
            vDSP_vadd(Xf.pointer, 1, scratch.pointer, 1, Xf.pointer, 1, length)
        }
        for i in 0..<bins {
            power[i] = (1 - powerSmoothing) * power[i] + 1 + powerSmoothing * Xf[i]
        }

        // How much of the echo is left: regress the error's spectrum on the echo estimate's.
        var PeyBlock: Float = 0
        var PyyBlock: Float = 0
        for i in 0..<bins {
            let eh = Rf[i] - Eh[i]
            let yh = Yf[i] - Yh[i]
            PeyBlock += eh * yh
            PyyBlock += yh * yh
            Eh[i] = (1 - spectralAverage) * Eh[i] + spectralAverage * Rf[i]
            Yh[i] = (1 - spectralAverage) * Yh[i] + spectralAverage * Yf[i]
        }
        if PyyBlock > 0 {
            PyyBlock = PyyBlock.squareRoot()
            PeyBlock /= PyyBlock
            let alpha = min(beta0 * Syy, betaMax * See) / See
            Pey = (1 - alpha) * Pey + alpha * PeyBlock
            Pyy = (1 - alpha) * Pyy + alpha * PyyBlock
            Pyy = max(Pyy, 1)
            Pey = min(max(Pey, Self.minimumLeak * Pyy), Pyy)
            leak = Pey / Pyy
        }

        // The residual-to-error ratio sets how fast to learn: fast while the error is mostly echo,
        // slowly while it's mostly someone talking.
        var RER = (0.0001 * Sxx + 3 * leak * Syy) / See
        RER = max(RER, Sey * Sey / (1 + See * Syy))
        RER = min(RER, 0.5)

        if !isAdapted, sumAdapt > Float(partitions), leak * Syy > 0.03 * Syy {
            isAdapted = true
        }
        if isAdapted {
            for i in 0..<bins {
                let e = Rf[i] + 1
                let r = 0.7 * min(leak * Yf[i], 0.5 * e) + 0.3 * RER * e
                power1[i] = r / (e * (power[i] + 10))
            }
        } else {
            var rate: Float = 0
            if Sxx > Float(windowSize) * 1000 {
                rate = min(0.25 * Sxx, 0.25 * See) / See
            }
            for i in 0..<bins { power1[i] = rate / (power[i] + 10) }
            sumAdapt += rate
        }
    }

    /// Proportionate adaptation: partitions that carry more of the echo learn faster.
    private func adjustProportions() {
        var largest: Float = 1
        for j in 0..<partitions {
            var sum: Float = 1
            for k in 0..<speakers {
                let index = j * speakers + k
                var re: Float = 0
                var im: Float = 0
                vDSP_svesq(W.re.pointer + index * bins, 1, &re, vDSP_Length(bins))
                vDSP_svesq(W.im.pointer + index * bins, 1, &im, vDSP_Length(bins))
                sum += re + im
            }
            prop[j] = sum.squareRoot()
            largest = max(largest, prop[j])
        }
        var total: Float = 1
        for j in 0..<partitions {
            prop[j] += 0.1 * largest
            total += prop[j]
        }
        for j in 0..<partitions { prop[j] = 0.99 * prop[j] / total }
    }
}

// MARK: - Residual echo

/// Turns down what's left of the echo, frequency by frequency, after the adaptive filter: mostly what a
/// distorting speaker adds, which no linear filter can predict. A Wiener gain with a decision-directed
/// estimate keeps it from warbling; where someone talks over the echo, their voice is louder than the
/// estimate and passes. Its output trails its input by `frameSize` samples.
final class ResidualEchoSuppressor {
    let frameSize: Int
    private let bins: Int
    private let fft: RealFFT
    private let window: FloatBuffer
    private let signalHistory: FloatBuffer
    private let echoHistory: FloatBuffer
    private let frame: FloatBuffer
    private let overlap: FloatBuffer
    private let spectrum: Spectra
    private let echoSpectrum: Spectra
    private let signalPower: FloatBuffer
    private let echoPower: FloatBuffer
    private let echoEstimate: FloatBuffer
    private let previous: FloatBuffer

    private static let scale: Float = 32768
    /// The most the residual is turned down: −6 dB. The filter does the heavy lifting, and what it leaves sits
    /// under the computer's own sound in the mix; deeper suppression costs the voice more than it gains.
    private static let floor: Float = 0.5
    /// How fast the estimate lets go after an echo, per block: about −22 dB per 100 ms, like a small room.
    private let decay: Float

    init(frameSize: Int, rate: Double) {
        self.frameSize = frameSize
        bins = frameSize + 1
        fft = RealFFT(size: 2 * frameSize)
        window = FloatBuffer(2 * frameSize)
        // A square-root Hann window, for analysis and synthesis, adds back up to one at half overlap.
        for i in 0..<2 * frameSize {
            window[i] = Float(sin(Double.pi * Double(i) / Double(2 * frameSize)))
        }
        signalHistory = FloatBuffer(2 * frameSize)
        echoHistory = FloatBuffer(2 * frameSize)
        frame = FloatBuffer(2 * frameSize)
        overlap = FloatBuffer(frameSize)
        spectrum = Spectra(count: 1, bins: bins)
        echoSpectrum = Spectra(count: 1, bins: bins)
        signalPower = FloatBuffer(bins)
        echoPower = FloatBuffer(bins)
        echoEstimate = FloatBuffer(bins)
        previous = FloatBuffer(bins)
        decay = Float(pow(0.6, Double(frameSize) / (rate * 0.01)))
    }

    func reset() {
        signalHistory.zero()
        echoHistory.zero()
        overlap.zero()
        echoEstimate.zero()
        previous.zero()
    }

    /// `signal` is the filter's output and `echo` what it took out; `leak` how much echo the filter misses.
    func process(_ signal: UnsafePointer<Float>, echo: UnsafePointer<Float>, leak: Float, into output: UnsafeMutablePointer<Float>) {
        let N = frameSize
        let length = vDSP_Length(bins)
        var scale = Self.scale
        signalHistory.pointer.update(from: signalHistory.pointer + N, count: N)
        vDSP_vsmul(signal, 1, &scale, signalHistory.pointer + N, 1, vDSP_Length(N))
        echoHistory.pointer.update(from: echoHistory.pointer + N, count: N)
        vDSP_vsmul(echo, 1, &scale, echoHistory.pointer + N, 1, vDSP_Length(N))

        vDSP_vmul(signalHistory.pointer, 1, window.pointer, 1, frame.pointer, 1, vDSP_Length(2 * N))
        fft.forward(frame.pointer, into: spectrum)
        vDSP_vmul(echoHistory.pointer, 1, window.pointer, 1, frame.pointer, 1, vDSP_Length(2 * N))
        fft.forward(frame.pointer, into: echoSpectrum)
        var s = spectrum.split()
        var y = echoSpectrum.split()
        vDSP_zvmags(&s, 1, signalPower.pointer, 1, length)
        vDSP_zvmags(&y, 1, echoPower.pointer, 1, length)

        let share = min(1, leak)
        for i in 0..<bins {
            let power = signalPower[i]
            echoEstimate[i] = max(decay * echoEstimate[i], share * echoPower[i])
            let noise = echoEstimate[i]
            var gain: Float = 1
            if noise > power * 1e-4, noise > 0 {
                let post = min(power / noise - 1, 100)
                let old = previous[i]
                let ratio = old / (old + noise)
                let gamma = 0.1 + 0.89 * ratio * ratio
                let prior = min(gamma * max(0, post) + (1 - gamma) * old / noise, 100)
                gain = max(prior / (1 + prior), Self.floor)
            }
            previous[i] = 0.2 * previous[i] + 0.8 * gain * gain * power
            s.realp[i] *= gain
            s.imagp[i] *= gain
        }

        fft.inverse(spectrum, into: frame.pointer)
        vDSP_vmul(frame.pointer, 1, window.pointer, 1, frame.pointer, 1, vDSP_Length(2 * N))
        var unscale = 1 / Self.scale
        vDSP_vadd(overlap.pointer, 1, frame.pointer, 1, output, 1, vDSP_Length(N))
        vDSP_vsmul(output, 1, &unscale, output, 1, vDSP_Length(N))
        overlap.pointer.update(from: frame.pointer + N, count: N)
    }
}

/// The adaptive filter and the residual suppressor for one microphone channel. Output trails input by `frameSize`.
final class EchoRemover {
    let frameSize: Int
    let canceller: EchoCanceller
    private let suppressor: ResidualEchoSuppressor
    private let cleaned: FloatBuffer
    private let removed: FloatBuffer
    /// The filter's leak, as the suppressor sees it. Someone talking over the echo makes the filter's
    /// estimate jump up for a while, which would turn their voice down; this follows it down at once but
    /// up only over a few seconds, as a filter that really can't keep up (a distorting speaker) would.
    private var leak: Float = 0.05
    private let rise: Float
    private let fall: Float

    init(frameSize: Int, partitions: Int, speakers: Int, rate: Double) {
        self.frameSize = frameSize
        canceller = EchoCanceller(frameSize: frameSize, partitions: partitions, speakers: speakers, rate: rate)
        suppressor = ResidualEchoSuppressor(frameSize: frameSize, rate: rate)
        cleaned = FloatBuffer(frameSize)
        removed = FloatBuffer(frameSize)
        let block = Double(frameSize) / rate
        rise = Float(1 - exp(-block / 3))
        fall = Float(1 - exp(-block / 0.1))
    }

    func process(microphone: UnsafePointer<Float>, references: [UnsafePointer<Float>], output: UnsafeMutablePointer<Float>) {
        canceller.process(microphone: microphone, references: references, output: cleaned.pointer)
        vDSP_vsub(cleaned.pointer, 1, microphone, 1, removed.pointer, 1, vDSP_Length(frameSize))
        let target = canceller.leak
        leak += (target - leak) * (target > leak ? rise : fall)
        suppressor.process(cleaned.pointer, echo: removed.pointer, leak: leak, into: output)
    }

    /// Keeps what the filter learned, and forgets the signal.
    func rewind() {
        canceller.rewind()
        suppressor.reset()
    }
}

// MARK: - Delay

/// Finds how late the computer's sound turns up in the microphone, by generalized cross-correlation with
/// phase transform (GCC-PHAT) at 8 kHz, summed over the whole recording.
final class EchoDelayEstimator {
    struct Estimate {
        /// In samples at 48 kHz; positive when the echo comes after the sound, as it should.
        let delay: Int
        /// How far the correlation peak stands out from the rest. Unrelated signals come out around 4 or 5.
        let confidence: Float
        /// Seconds of audio where both were playing.
        let activeSeconds: Double
    }

    static let decimation = 6
    private static let rate = 8000.0
    private let block = 8192
    /// The echo is looked for up to half a second after the sound, and a quarter of a second before it,
    /// should the two sources' timestamps be off.
    private let maxLag = 4000
    private let maxLead = 2000
    private let fft = RealFFT(size: 16384)

    private var microphone: [Float] = []
    private var reference: [Float] = []
    /// The 8 kHz sample number of the first sample held, and of the next block to correlate.
    private var base = 0
    private var next = 0
    private var phase = 0
    private var microphoneSum: Float = 0
    private var referenceSum: Float = 0
    private var activeBlocks = 0

    private let micPadded: FloatBuffer
    private let refPadded: FloatBuffer
    private let micSpectrum: Spectra
    private let refSpectrum: Spectra
    private let product: Spectra
    private let cross: Spectra

    init() {
        micPadded = FloatBuffer(fft.size)
        refPadded = FloatBuffer(fft.size)
        micSpectrum = Spectra(count: 1, bins: fft.bins)
        refSpectrum = Spectra(count: 1, bins: fft.bins)
        product = Spectra(count: 1, bins: fft.bins)
        cross = Spectra(count: 1, bins: fft.bins)
    }

    /// Adds `count` mono samples at 48 kHz of each.
    func add(microphone mic: UnsafePointer<Float>, reference ref: UnsafePointer<Float>, count: Int) {
        for i in 0..<count {
            microphoneSum += mic[i]
            referenceSum += ref[i]
            phase += 1
            if phase == Self.decimation {
                microphone.append(microphoneSum / Float(Self.decimation))
                reference.append(referenceSum / Float(Self.decimation))
                microphoneSum = 0
                referenceSum = 0
                phase = 0
            }
        }
        while base + microphone.count >= next + block + maxLead {
            correlate(at: next)
            next += block
        }
        let keep = next - maxLag - base
        if keep > 4 * block {
            microphone.removeFirst(keep)
            reference.removeFirst(keep)
            base += keep
        }
    }

    func finish() -> Estimate? {
        while base + microphone.count - next >= block / 4 {
            correlate(at: next)
            next += block
        }
        guard activeBlocks > 0 else { return nil }

        // Phase transform: keep only the phase of each bin, so every frequency has its say.
        let low = Int(80 / Self.rate * Double(fft.size))
        let high = Int(3800 / Self.rate * Double(fft.size))
        for i in 0..<fft.bins {
            let re = cross.re[i], im = cross.im[i]
            let magnitude = (re * re + im * im).squareRoot()
            if i < low || i > high || magnitude == 0 {
                cross.re[i] = 0
                cross.im[i] = 0
            } else {
                cross.re[i] = re / magnitude
                cross.im[i] = im / magnitude
            }
        }
        fft.inverse(cross, into: micPadded.pointer)
        let lags = maxLag + maxLead + 1
        var peak = 0
        for k in 0..<lags where abs(micPadded[k]) > abs(micPadded[peak]) { peak = k }
        var sum: Float = 0
        var count = 0
        for k in 0..<lags where abs(k - peak) > 16 {
            sum += micPadded[k] * micPadded[k]
            count += 1
        }
        let rms = (sum / Float(max(count, 1))).squareRoot()
        guard rms > 0 else { return nil }
        return Estimate(
            delay: (maxLag - peak) * Self.decimation,
            confidence: abs(micPadded[peak]) / rms,
            activeSeconds: Double(activeBlocks * block) / Self.rate
        )
    }

    /// Correlates the microphone's block at `start` with the reference around it.
    private func correlate(at start: Int) {
        micPadded.zero()
        refPadded.zero()
        var micEnergy: Float = 0
        for i in 0..<block {
            let index = start + i - base
            guard index < microphone.count else { break }
            micPadded[i] = microphone[index]
            micEnergy += microphone[index] * microphone[index]
        }
        var refEnergy: Float = 0
        let span = block + maxLag + maxLead
        for i in 0..<span {
            let index = start - maxLag + i - base
            guard index >= 0 else { continue }
            guard index < reference.count else { break }
            refPadded[i] = reference[index]
            refEnergy += reference[index] * reference[index]
        }
        // Leave out stretches where either is silent.
        guard micEnergy > Float(block) * 1e-10, refEnergy > Float(span) * 1e-8 else { return }
        activeBlocks += 1

        fft.forward(micPadded.pointer, into: micSpectrum)
        fft.forward(refPadded.pointer, into: refSpectrum)
        var m = micSpectrum.split()
        var r = refSpectrum.split()
        var p = product.split()
        let length = vDSP_Length(fft.bins)
        vDSP_zvcmul(&m, 1, &r, 1, &p, 1, length)
        // Every block counts the same, however loud.
        var weight = 1 / (micEnergy * refEnergy).squareRoot()
        vDSP_vsmul(p.realp, 1, &weight, p.realp, 1, length)
        vDSP_vsmul(p.imagp, 1, &weight, p.imagp, 1, length)
        var c = cross.split()
        var sum = cross.split()
        vDSP_zvadd(&c, 1, &p, 1, &sum, 1, length)
    }
}
