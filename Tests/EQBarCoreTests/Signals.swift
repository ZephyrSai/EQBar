import Accelerate
import CSound
import Foundation
@testable import EQBarCore

// Test signals and measurements.

typealias Frames = [CSFrame]

func sine(_ frequency: Double, frames: Int, amplitude: Double = 0.5, rate: Double = 48_000) -> [Double] {
  (0..<frames).map { amplitude * sin(2 * .pi * frequency * Double($0) / rate) }
}

func stereo(_ left: [Double], _ right: [Double]? = nil) -> Frames {
  let right = right ?? left
  return left.indices.map { CSFrame(left[$0], right[$0]) }
}

/// Repeatable music-like noise: more energy in the lows, like real recordings.
func pinkish(frames: Int, amplitude: Double = 0.15, seed: UInt64 = 7) -> Frames {
  var state = seed, low = CSFrame.zero, mid = CSFrame.zero
  func random() -> Double {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Double(Int64(bitPattern: state)) / Double(Int64.max)
  }
  return (0..<frames).map { _ in
    let shared = random(), x = CSFrame(shared + 0.5 * random(), shared + 0.5 * random())
    low += (x - low) * 0.02
    mid += (x - mid) * 0.2
    return (low * 3 + mid * 0.7 + x * 0.12) * amplitude
  }
}

func rms(_ x: some Collection<Double>) -> Double { sqrt(x.reduce(0) { $0 + $1 * $1 } / Double(max(1, x.count))) }
func decibels(_ ratio: Double) -> Double { 20 * log10(max(ratio, 1e-12)) }
func left(_ f: some Sequence<CSFrame>) -> [Double] { f.map(\.x) }
func right(_ f: some Sequence<CSFrame>) -> [Double] { f.map(\.y) }

/// Amplitude of one frequency (least-squares sine fit over whole periods).
func amplitude(of frequency: Double, in x: some Collection<Double>, rate: Double = 48_000) -> Double {
  var s = 0.0, c = 0.0, n = 0.0
  for v in x {
    let w = 2 * Double.pi * frequency * n / rate
    s += v * sin(w); c += v * cos(w); n += 1
  }
  return 2 * hypot(s, c) / n
}

/// Runs a sound through the chain the way the app does.
final class Chain {
  let chain: OpaquePointer
  let rate: Double
  init(rate: Double = 48_000) { self.rate = rate; chain = cs_chain_create(rate) }
  deinit { cs_chain_free(chain) }

  func run(_ input: Frames, _ sound: SoundSettings, block: Int = 512, _ configure: (inout SoundDesign.Situation) -> Void = { _ in }) -> Frames {
    var situation = SoundDesign.Situation(sampleRate: rate)
    configure(&situation)
    let params = SoundDesign.parameters(sound, situation)
    defer { cs_params_free(params) }
    var out = input
    var offset = 0
    while offset < input.count {
      let n = min(block, input.count - offset)
      out.withUnsafeMutableBufferPointer { o in
        input.withUnsafeBufferPointer { i in cs_chain_process(chain, params, o.baseAddress! + offset, i.baseAddress! + offset, Int32(n)) }
      }
      offset += n
    }
    return out
  }
}

/// Energy per third octave (dB) of an impulse response, 100 Hz–10 kHz.
func thirdOctaves(_ response: [Double], rate: Double) -> [Double] {
  let log2n = vDSP_Length(ceil(log2(Double(response.count)))), n = 1 << Int(log2n)
  var real = response + Array(repeating: 0, count: n - response.count), imaginary = [Double](repeating: 0, count: n)
  let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2))!
  defer { vDSP_destroy_fftsetupD(setup) }
  real.withUnsafeMutableBufferPointer { r in
    imaginary.withUnsafeMutableBufferPointer { i in
      var split = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
      vDSP_fft_zipD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
    }
  }
  return (0...20).map { band in
    let centre = 100 * pow(2, Double(band) / 3), low = Int(centre / pow(2, 1 / 6.0) * Double(n) / rate), high = Int(centre * pow(2, 1 / 6.0) * Double(n) / rate)
    let power = (low...high).reduce(0.0) { $0 + real[$1] * real[$1] + imaginary[$1] * imaginary[$1] } / Double(high - low + 1)
    return 10 * log10(power)
  }
}
