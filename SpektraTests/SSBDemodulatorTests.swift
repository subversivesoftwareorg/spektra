import XCTest
import Accelerate
@testable import Spektra

/// SSB demodulation, checked with synthetic signals only (no radio hardware).
final class SSBDemodulatorTests: XCTestCase {

    private let inputRate = 2_048_000.0
    private let decimation = 42
    private var audioRate: Double { inputRate / Double(decimation) }

    // MARK: - Signal helpers

    /// Complex tone a·e^{j2πfn/fs} as float I/Q. Positive f is above the tuned frequency.
    private func complexTone(_ frequency: Double, amplitude: Double = 0.5, count: Int) -> (i: [Float], q: [Float]) {
        var i = [Float](repeating: 0, count: count)
        var q = [Float](repeating: 0, count: count)
        for n in 0..<count {
            let phase = 2 * Double.pi * frequency * Double(n) / inputRate
            i[n] = Float(amplitude * cos(phase))
            q[n] = Float(amplitude * sin(phase))
        }
        return (i, q)
    }

    /// The same tone as an RTL-SDR buffer: interleaved unsigned bytes, I first,
    /// centred on 127.5, quantised to 8 bits like the real dongle output.
    private func rtlTone(_ frequency: Double, amplitude: Double = 100, count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count * 2)
        for n in 0..<count {
            let phase = 2 * Double.pi * frequency * Double(n) / inputRate
            bytes[n * 2] = UInt8((127.5 + amplitude * cos(phase)).rounded())
            bytes[n * 2 + 1] = UInt8((127.5 + amplitude * sin(phase)).rounded())
        }
        return bytes
    }

    /// Deterministic noise-like samples in [-1, 1), so every tap and the delay line matter.
    private func noise(count: Int, seed: UInt64) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: state) >> 40) / Float(1 << 23)
        }
    }

    /// Amplitude of the component at `frequency` in `x[skip...]`, from a
    /// Hann-windowed single-bin DFT (calibrated so a sinusoid of amplitude a reads a).
    private func amplitude(of x: [Float], at frequency: Double, sampleRate: Double, skip: Int) -> Double {
        let n = x.count - skip
        var re = 0.0, im = 0.0, windowSum = 0.0
        for k in 0..<n {
            let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(k) / Double(n - 1))
            let phase = 2 * Double.pi * frequency * Double(k) / sampleRate
            let v = Double(x[skip + k]) * w
            re += v * cos(phase)
            im -= v * sin(phase)
            windowSum += w
        }
        return 2 * (re * re + im * im).squareRoot() / windowSum
    }

    private func dB(_ ratio: Double) -> Double { 20 * log10(ratio) }

    private func run(_ engine: SDRAudioEngine, _ bytes: [UInt8]) -> [Float] {
        bytes.withUnsafeBufferPointer { engine.demodulate($0.baseAddress!, length: $0.count) }
    }

    private func engine(mode: SDRAudioEngine.DemodMode) -> SDRAudioEngine {
        let engine = SDRAudioEngine()
        engine.mode = mode
        return engine
    }

    // MARK: - Convention

    /// Pins the convention the sideband sign rests on. A tone built as I = cos,
    /// Q = sin, in RTL-SDR byte order, must land right of centre (above the tuned
    /// frequency) when transformed the way RTLSDRDevice.processBuffer does it:
    /// real = even bytes, imaginary = odd bytes, vDSP forward FFT, halves swapped.
    func testToneWithQLeadingIShowsAboveTunedFrequencyOnSpectrum() {
        let fftSize = 2048
        let log2n = vDSP_Length(11)
        let toneHz = 100_000.0 // bin 100 at 1 kHz per bin
        let bytes = rtlTone(toneHz, count: fftSize)
        var re = (0..<fftSize).map { (Float(bytes[$0 * 2]) - 127.5) / 128 }
        var im = (0..<fftSize).map { (Float(bytes[$0 * 2 + 1]) - 127.5) / 128 }
        var mags = [Float](repeating: 0, count: fftSize)

        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return XCTFail("FFT setup failed")
        }
        defer { vDSP_destroy_fftsetup(setup) }
        re.withUnsafeMutableBufferPointer { reBuf in
            im.withUnsafeMutableBufferPointer { imBuf in
                var split = DSPSplitComplex(realp: reBuf.baseAddress!, imagp: imBuf.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(fftSize))
            }
        }

        let half = fftSize / 2
        let shifted = Array(mags[half...]) + Array(mags[..<half])
        let peak = shifted.indices.max { shifted[$0] < shifted[$1] }!
        let offsetHz = Double(peak - half) / Double(fftSize) * inputRate
        XCTAssertEqual(offsetHz, toneHz, accuracy: inputRate / Double(fftSize))
    }

    func testHilbertTapsAreAntisymmetricWithZeroEvenOffsets() {
        let demod = SSBDemodulator(decimationFactor: decimation)
        let h = demod.hilbertTaps
        let d = demod.groupDelay
        XCTAssertEqual(h.count, 2 * d + 1)
        for k in 0...d {
            XCTAssertEqual(h[d + k], -h[d - k], "taps must be antisymmetric about the centre")
            if k % 2 == 0 {
                XCTAssertEqual(h[d + k], 0, "even offsets must be zero")
            }
        }
        // h[d + 1] = 2/π · window > 0 is what gives the −j·sgn(ω) response.
        XCTAssertGreaterThan(h[d + 1], 0)
    }

    // MARK: - Sideband selection through the app's byte path

    func testToneAboveTunedFrequencyPassesUSBAndIsRejectedByLSB() {
        let toneHz = 1_000.0
        let bytes = rtlTone(+toneHz, count: 400_000)
        let usb = amplitude(of: run(engine(mode: .usb), bytes), at: toneHz, sampleRate: audioRate, skip: 1_000)
        let lsb = amplitude(of: run(engine(mode: .lsb), bytes), at: toneHz, sampleRate: audioRate, skip: 1_000)
        let input = 100.0 / 128.0

        print(String(format: "8-bit tone +%.0f Hz: USB %.2f dB re input, LSB %.1f dB below USB",
                     toneHz, dB(usb / input), dB(usb / lsb)))
        XCTAssertEqual(dB(usb / input), 0, accuracy: 0.2, "wanted sideband should pass at unity gain")
        XCTAssertGreaterThan(dB(usb / lsb), 60, "LSB must suppress a tone above the tuned frequency")
    }

    func testToneBelowTunedFrequencyPassesLSBAndIsRejectedByUSB() {
        let toneHz = 1_000.0
        let bytes = rtlTone(-toneHz, count: 400_000)
        let usb = amplitude(of: run(engine(mode: .usb), bytes), at: toneHz, sampleRate: audioRate, skip: 1_000)
        let lsb = amplitude(of: run(engine(mode: .lsb), bytes), at: toneHz, sampleRate: audioRate, skip: 1_000)
        let input = 100.0 / 128.0

        print(String(format: "8-bit tone -%.0f Hz: LSB %.2f dB re input, USB %.1f dB below LSB",
                     toneHz, dB(lsb / input), dB(lsb / usb)))
        XCTAssertEqual(dB(lsb / input), 0, accuracy: 0.2, "wanted sideband should pass at unity gain")
        XCTAssertGreaterThan(dB(lsb / usb), 60, "USB must suppress a tone below the tuned frequency")
    }

    // MARK: - Rejection across the voice band

    /// Opposite-sideband rejection measured through the demodulator (float input,
    /// so 8-bit quantisation does not limit the measurement) every 25 Hz from
    /// 300 Hz to 3 kHz, at the 48.76 kHz rate the Hilbert stage runs at.
    func testOppositeSidebandRejectionAcrossVoiceBand() {
        let skip = 2 * SSBDemodulator(decimationFactor: decimation).tapCount
        let inputCount = (2_048 + skip) * decimation

        func measure(_ sideband: SSBDemodulator.Sideband, _ tone: (i: [Float], q: [Float]), _ f: Double) -> Double {
            let out = SSBDemodulator(decimationFactor: decimation).process(i: tone.i, q: tone.q, sideband: sideband)
            return amplitude(of: out, at: f, sampleRate: audioRate, skip: skip)
        }

        var worst = (dB: Double.infinity, hz: 0.0)
        var lines: [String] = []
        for f in stride(from: 300.0, through: 3_000, by: 25) {
            let above = complexTone(+f, count: inputCount)
            let below = complexTone(-f, count: inputCount)
            let usb = dB(measure(.upper, above, f) / measure(.upper, below, f))
            let lsb = dB(measure(.lower, below, f) / measure(.lower, above, f))
            if min(usb, lsb) < worst.dB { worst = (min(usb, lsb), f) }
            if f.truncatingRemainder(dividingBy: 500) == 0 || f == 300 {
                lines.append(String(format: "  %5.0f Hz   USB %6.1f dB   LSB %6.1f dB", f, usb, lsb))
            }
            XCTAssertGreaterThan(usb, 60, "USB rejection at \(f) Hz")
            XCTAssertGreaterThan(lsb, 60, "LSB rejection at \(f) Hz")
        }
        print("Measured opposite-sideband rejection at \(String(format: "%.1f", audioRate)) Hz (25 Hz steps):\n"
              + lines.joined(separator: "\n")
              + String(format: "\n  worst over 300-3000 Hz: %.1f dB at %.0f Hz", worst.dB, worst.hz))
    }

    /// Rejection implied by the implemented Float taps on a 1 Hz grid, which
    /// catches dips between the measured points. With I delayed by exactly the
    /// group delay, a transformer amplitude A(ω) gives (1 + A) / |1 − A|.
    func testDesignedRejectionAcrossVoiceBand() {
        let demod = SSBDemodulator(decimationFactor: decimation)
        let h = demod.hilbertTaps.map(Double.init)
        let d = demod.groupDelay
        var worst = (dB: Double.infinity, hz: 0)
        for hz in 300...3_000 {
            let w = 2 * Double.pi * Double(hz) / audioRate
            var a = 0.0
            for k in stride(from: 1, through: d, by: 2) {
                a += 2 * h[d + k] * sin(w * Double(k))
            }
            let rejection = dB((1 + a) / abs(1 - a))
            if rejection < worst.dB { worst = (rejection, hz) }
        }
        print(String(format: "Designed opposite-sideband rejection (1 Hz grid): worst %.1f dB at %d Hz", worst.dB, worst.hz))
        XCTAssertGreaterThan(worst.dB, 65)
    }

    func testWantedSidebandIsFlatAcrossVoiceBand() {
        let skip = 2 * SSBDemodulator(decimationFactor: decimation).tapCount
        let inputCount = (8_192 + skip) * decimation
        for f in [300.0, 1_000, 3_000] {
            let tone = complexTone(+f, amplitude: 0.5, count: inputCount)
            let out = SSBDemodulator(decimationFactor: decimation).process(i: tone.i, q: tone.q, sideband: .upper)
            let gain = dB(amplitude(of: out, at: f, sampleRate: audioRate, skip: skip) / 0.5)
            XCTAssertEqual(gain, 0, accuracy: 0.1, "gain at \(f) Hz")
        }
    }

    // MARK: - Streaming continuity

    func testChunkedProcessingMatchesOneBuffer() {
        let total = 200_000
        let i = noise(count: total, seed: 1)
        let q = noise(count: total, seed: 2)
        let whole = SSBDemodulator(decimationFactor: decimation).process(i: i, q: q, sideband: .upper)

        // Sizes below, at and above one decimation group, and one larger than a
        // single internal pass (1024 · 42 samples).
        let chunkSizes = [1, 41, 42, 43, 1_000, 32_768, 7, 50_000, 13]
        let demod = SSBDemodulator(decimationFactor: decimation)
        var chunked: [Float] = []
        var start = 0
        var k = 0
        while start < total {
            let n = min(chunkSizes[k % chunkSizes.count], total - start)
            chunked += demod.process(i: Array(i[start..<start + n]), q: Array(q[start..<start + n]), sideband: .upper)
            start += n
            k += 1
        }

        XCTAssertEqual(whole.count, total / decimation, "no input samples may be dropped")
        XCTAssertEqual(chunked.count, whole.count)
        let maxDiff = zip(whole, chunked).map { abs($0 - $1) }.max() ?? 0
        print("SSB one buffer vs chunked (demodulator): max |difference| = \(maxDiff)")
        XCTAssertLessThanOrEqual(maxDiff, 1e-6)
    }

    /// Same check through the app's byte path, with RTL-SDR sized blocks
    /// (32,768 I/Q pairs, not a multiple of the decimation factor) mixed with odd sizes.
    func testEngineChunkedBytesMatchOneBuffer() {
        let pairs = 150_000
        let i = noise(count: pairs, seed: 3)
        let q = noise(count: pairs, seed: 4)
        var bytes = [UInt8](repeating: 0, count: pairs * 2)
        for n in 0..<pairs {
            bytes[n * 2] = UInt8((127.5 + 100 * Double(i[n])).rounded())
            bytes[n * 2 + 1] = UInt8((127.5 + 100 * Double(q[n])).rounded())
        }
        let whole = run(engine(mode: .lsb), bytes)

        let chunkBytes = [65_536, 2, 82, 84, 86, 65_536, 1_000]
        let chunkedEngine = engine(mode: .lsb)
        var chunked: [Float] = []
        var start = 0
        var k = 0
        while start < bytes.count {
            let n = min(chunkBytes[k % chunkBytes.count], bytes.count - start)
            chunked += run(chunkedEngine, Array(bytes[start..<start + n]))
            start += n
            k += 1
        }

        XCTAssertEqual(whole.count, pairs / decimation)
        XCTAssertEqual(chunked.count, whole.count)
        let maxDiff = zip(whole, chunked).map { abs($0 - $1) }.max() ?? 0
        print("SSB one buffer vs chunked (engine, bytes): max |difference| = \(maxDiff)")
        XCTAssertLessThanOrEqual(maxDiff, 1e-6)
    }

    // MARK: - State reset

    func testEngineClearsSSBStateAfterBlockInAnotherMode() {
        let first = rtlTone(1_500, count: 32_768)
        let second = rtlTone(-700, count: 32_768)

        let fresh = run(engine(mode: .usb), second)

        let continued = engine(mode: .usb)
        _ = run(continued, first)
        XCTAssertNotEqual(run(continued, second), fresh, "history from the first block should affect the second")

        let switched = engine(mode: .usb)
        _ = run(switched, first)
        switched.mode = .fm
        _ = run(switched, first)
        switched.mode = .usb
        XCTAssertEqual(run(switched, second), fresh, "a block in another mode must clear SSB state")
    }

    func testEngineClearsSSBStateOnStop() {
        let first = rtlTone(1_500, count: 32_768)
        let second = rtlTone(-700, count: 32_768)
        let fresh = run(engine(mode: .lsb), second)

        let stopped = engine(mode: .lsb)
        _ = run(stopped, first)
        stopped.stop()
        XCTAssertEqual(run(stopped, second), fresh)
    }

    /// USB and LSB read the same I/Q history, so switching between them keeps it.
    func testSwitchingSidebandKeepsFilterHistory() {
        let first = rtlTone(1_500, count: 32_768)
        let second = rtlTone(-700, count: 32_768)

        let lsbOnly = engine(mode: .lsb)
        _ = run(lsbOnly, first)
        let expected = run(lsbOnly, second)

        let switched = engine(mode: .usb)
        _ = run(switched, first)
        switched.mode = .lsb
        XCTAssertEqual(run(switched, second), expected)
    }
}
