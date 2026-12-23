import Foundation
import Accelerate

/// Single-sideband demodulator using the phasing method.
///
/// Signal chain, run once per RTL-SDR buffer:
///
/// 1. **Complex decimation.** I and Q are decimated together by
///    `decimationFactor` (2.048 MHz / 42 ≈ 48.76 kHz) with the same box filter
///    the FM and AM paths use. A real filter applied identically to I and Q
///    treats +f and −f alike, so it favours neither sideband. This has to come
///    first: a Hilbert transformer that works down to 300 Hz needs a transition
///    band of a few hundred hertz, which takes a few hundred taps at 48.76 kHz
///    but over ten thousand at 2.048 MHz.
/// 2. **Phasing.** Q goes through a FIR Hilbert transformer (a 90° shift across
///    the audio band) and I through a pure delay equal to the transformer's
///    group delay, so the two branches stay time-aligned.
/// 3. **Sideband selection.** USB = I_delayed − H{Q}, LSB = I_delayed + H{Q}.
///
/// **Sign convention.** The app treats each RTL-SDR sample as x = I + jQ, with
/// I the even byte and Q the odd byte, and its forward FFT plus FFT shift
/// (`RTLSDRDevice.processBuffer`) draws positive baseband frequencies right of
/// centre, above the tuned frequency. A tone above the tuned frequency is
/// therefore x = e^{+jωn}: I = cos ωn, Q = sin ωn. The transformer has the
/// standard response −j·sgn(ω), so H{sin} = −cos and I − H{Q} = 2·cos ωn
/// (passed), while for a tone below the tuned frequency Q = −sin ωn and
/// I − H{Q} = 0 (rejected). Hence USB takes the difference and LSB the sum.
///
/// **Filter.** The default is a 351-tap Kaiser-windowed (β = 6.5) type III
/// Hilbert transformer. Odd length with antisymmetric taps gives exact linear
/// phase, so the 90° shift is exact at every frequency and the delay branch is
/// a whole number of samples (175). Opposite-sideband rejection then depends
/// only on the transformer's amplitude ripple: designed for at least 67 dB from
/// 300 Hz to 3 kHz at 48.76 kHz. Cost: 351 multiply-adds per audio sample
/// (about 17 million a second) and 175 samples (3.6 ms) of added latency.
///
/// All filter state (the decimator's partial group, the transformer's history
/// and the delay line) carries across calls, so splitting a stream into blocks
/// does not change the output. Buffers are allocated once in `init`; `process`
/// allocates only its returned array.
///
/// Not thread-safe: call `process` and `reset` from a single thread (the SDR
/// streaming thread in the app).
final class SSBDemodulator {

    enum Sideband {
        case upper
        case lower
    }

    let decimationFactor: Int
    /// Hilbert transformer taps, h[0..<tapCount]. Antisymmetric about the centre
    /// tap, with zeros at even offsets from it.
    let hilbertTaps: [Float]
    var tapCount: Int { hilbertTaps.count }
    /// Group delay of the transformer, in output samples. The I branch is delayed
    /// by the same amount.
    let groupDelay: Int

    /// Decimated samples processed per FIR pass. Larger inputs are split into
    /// several passes so the work buffers never need to grow.
    private let passCapacity = 1024

    /// Taps in reverse order: vDSP_conv correlates, and correlating with the
    /// reversed taps is convolution with the taps.
    private let reversedTaps: [Float]
    /// Box filter for decimation. The 0.5 makes the wanted sideband come out at
    /// unity gain, since I_delayed and H{Q} each contribute half of it.
    private let boxKernel: [Float]
    /// Decimated samples kept from earlier passes (tapCount − 1).
    private let historyLength: Int

    /// Decimated I and Q: `historyLength` earlier samples, then up to
    /// `passCapacity` new ones.
    private let decimatedI: UnsafeMutablePointer<Float>
    private let decimatedQ: UnsafeMutablePointer<Float>
    private let hilbertOutput: UnsafeMutablePointer<Float>
    /// Input samples of a decimation group left unfinished by the previous call.
    private let carryI: UnsafeMutablePointer<Float>
    private let carryQ: UnsafeMutablePointer<Float>
    private var carryCount = 0

    init(decimationFactor: Int, tapCount: Int = 351, kaiserBeta: Double = 6.5) {
        precondition(decimationFactor >= 1, "decimation factor must be at least 1")
        precondition(tapCount >= 3 && tapCount % 2 == 1, "Hilbert transformer length must be odd")

        self.decimationFactor = decimationFactor
        hilbertTaps = Self.designHilbert(tapCount: tapCount, kaiserBeta: kaiserBeta)
        reversedTaps = hilbertTaps.reversed()
        groupDelay = (tapCount - 1) / 2
        historyLength = tapCount - 1
        boxKernel = [Float](repeating: 0.5 / Float(decimationFactor), count: decimationFactor)

        let stagedCount = historyLength + passCapacity
        decimatedI = .allocate(capacity: stagedCount)
        decimatedI.initialize(repeating: 0, count: stagedCount)
        decimatedQ = .allocate(capacity: stagedCount)
        decimatedQ.initialize(repeating: 0, count: stagedCount)
        hilbertOutput = .allocate(capacity: passCapacity)
        hilbertOutput.initialize(repeating: 0, count: passCapacity)
        carryI = .allocate(capacity: decimationFactor)
        carryI.initialize(repeating: 0, count: decimationFactor)
        carryQ = .allocate(capacity: decimationFactor)
        carryQ.initialize(repeating: 0, count: decimationFactor)
    }

    deinit {
        decimatedI.deallocate()
        decimatedQ.deallocate()
        hilbertOutput.deallocate()
        carryI.deallocate()
        carryQ.deallocate()
    }

    /// Clears all filter state, as if no samples had been seen. Use when the
    /// input stream is interrupted, so the filters do not join unrelated samples.
    func reset() {
        carryCount = 0
        decimatedI.update(repeating: 0, count: historyLength)
        decimatedQ.update(repeating: 0, count: historyLength)
    }

    /// Demodulates I/Q samples at the input rate and returns audio at
    /// `input rate / decimationFactor`. `i` and `q` must have the same length.
    func process(i: [Float], q: [Float], sideband: Sideband) -> [Float] {
        precondition(i.count == q.count, "I and Q must have the same length")
        return i.withUnsafeBufferPointer { iBuf in
            q.withUnsafeBufferPointer { qBuf in
                guard let iBase = iBuf.baseAddress, let qBase = qBuf.baseAddress else { return [] }
                return process(i: iBase, q: qBase, count: iBuf.count, sideband: sideband)
            }
        }
    }

    func process(i: UnsafePointer<Float>, q: UnsafePointer<Float>, count: Int, sideband: Sideband) -> [Float] {
        let outputCount = (carryCount + count) / decimationFactor
        let maxInputPerPass = passCapacity * decimationFactor
        return [Float](unsafeUninitializedCapacity: outputCount) { out, initializedCount in
            var consumed = 0
            var written = 0
            while consumed < count {
                let take = min(count - consumed, maxInputPerPass)
                written += runPass(i: i + consumed, q: q + consumed, count: take,
                                   sideband: sideband, into: out.baseAddress.map { $0 + written })
                consumed += take
            }
            assert(written == outputCount)
            initializedCount = written
        }
    }

    // MARK: - Internals

    /// Decimates up to `passCapacity * decimationFactor` input samples, runs the
    /// phasing stage on the new decimated samples and writes them to `dst`.
    /// Returns the number of audio samples written.
    private func runPass(i: UnsafePointer<Float>, q: UnsafePointer<Float>, count: Int,
                         sideband: Sideband, into dst: UnsafeMutablePointer<Float>?) -> Int {
        let factor = decimationFactor
        let newI = decimatedI + historyLength
        let newQ = decimatedQ + historyLength
        var used = 0
        var staged = 0

        // Finish the decimation group left incomplete by the previous call.
        if carryCount > 0 {
            let n = min(factor - carryCount, count)
            (carryI + carryCount).update(from: i, count: n)
            (carryQ + carryCount).update(from: q, count: n)
            carryCount += n
            used = n
            if carryCount == factor {
                vDSP_desamp(carryI, factor, boxKernel, newI, 1, vDSP_Length(factor))
                vDSP_desamp(carryQ, factor, boxKernel, newQ, 1, vDSP_Length(factor))
                staged = 1
                carryCount = 0
            }
        }

        // Whole groups straight from the input.
        let groups = (count - used) / factor
        if groups > 0 {
            vDSP_desamp(i + used, factor, boxKernel, newI + staged, vDSP_Length(groups), vDSP_Length(factor))
            vDSP_desamp(q + used, factor, boxKernel, newQ + staged, vDSP_Length(groups), vDSP_Length(factor))
            staged += groups
            used += groups * factor
        }

        // Keep an incomplete tail for the next call. If a carried group was still
        // open above, it consumed the whole input and there is no tail.
        let tail = count - used
        if tail > 0 {
            carryI.update(from: i + used, count: tail)
            carryQ.update(from: q + used, count: tail)
            carryCount = tail
        }

        guard staged > 0 else { return 0 }
        guard let dst else { preconditionFailure("output buffer missing for \(staged) samples") }

        // Hilbert transformer on Q: hilbertOutput[n] = Σ h[k] · Q[n − k].
        vDSP_conv(decimatedQ, 1, reversedTaps, 1, hilbertOutput, 1,
                  vDSP_Length(staged), vDSP_Length(tapCount))

        // I delayed by the group delay. New sample n sits at index historyLength + n,
        // so the sample groupDelay earlier is at n + historyLength − groupDelay = n + groupDelay.
        let delayedI = UnsafePointer(decimatedI + groupDelay)
        switch sideband {
        case .upper:
            // vDSP_vsub(B, A) computes A − B: dst = delayedI − hilbertOutput.
            vDSP_vsub(hilbertOutput, 1, delayedI, 1, dst, 1, vDSP_Length(staged))
        case .lower:
            vDSP_vadd(delayedI, 1, hilbertOutput, 1, dst, 1, vDSP_Length(staged))
        }

        // Slide the newest historyLength decimated samples to the front.
        let historyBytes = historyLength * MemoryLayout<Float>.stride
        memmove(decimatedI, decimatedI + staged, historyBytes)
        memmove(decimatedQ, decimatedQ + staged, historyBytes)
        return staged
    }

    /// Kaiser-windowed ideal Hilbert transformer: h[d + k] = 2 / (πk) for odd k,
    /// 0 for even k, where d = (tapCount − 1) / 2 is the centre tap. Its response
    /// is −j·sgn(ω) apart from the linear-phase delay of d samples.
    static func designHilbert(tapCount: Int, kaiserBeta: Double) -> [Float] {
        let centre = (tapCount - 1) / 2
        let i0Beta = besselI0(kaiserBeta)
        return (0..<tapCount).map { index in
            let k = index - centre
            guard k % 2 != 0 else { return 0 }
            let r = Double(k) / Double(centre)
            let window = besselI0(kaiserBeta * (1 - r * r).squareRoot()) / i0Beta
            return Float(2 / (Double.pi * Double(k)) * window)
        }
    }

    /// Modified Bessel function of the first kind, order zero (power series).
    private static func besselI0(_ x: Double) -> Double {
        let y = x * x / 4
        var sum = 1.0
        var term = 1.0
        var k = 1.0
        repeat {
            term *= y / (k * k)
            sum += term
            k += 1
        } while term > sum * 1e-12
        return sum
    }
}
