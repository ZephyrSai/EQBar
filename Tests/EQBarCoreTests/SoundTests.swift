import Accelerate
import CSound
import Foundation
import Testing
@testable import EQBarCore

private let rates = [44_100.0, 96_000, 192_000, 768_000]

@Suite struct TransparencyTests {
  @Test(arguments: rates) func everythingOffChangesNothing(rate: Double) {
    let chain = Chain(rate: rate), input = pinkish(frames: 20_000)
    let latency = Int(cs_chain_latency(chain.chain)), output = chain.run(input, SoundSettings())
    #expect((latency..<input.count).allSatisfy { output[$0] == input[$0 - latency] })
    #expect(Double(latency) / rate < 0.004)
  }

  @Test func limiterOffIsAlsoExact() {
    let chain = Chain(), input = pinkish(frames: 9_000)
    let latency = Int(cs_chain_latency(chain.chain)), output = chain.run(input, SoundSettings()) { $0.limiter = false }
    #expect((latency..<input.count).allSatisfy { output[$0] == input[$0 - latency] })
  }

  @Test func equalizerMatchesTheCurveOnScreen() {
    var sound = SoundSettings()
    sound.eq.mode = .advanced
    sound.eq.graphic = [4, 2, 0, -3, -2, 0, 3, 5, 2, -4]
    sound.eq.autoPreamp = false
    sound.eq.preampDB = -6
    for f in [31.25, 250, 1000, 4000, 12_000] {
      let out = Chain().run(stereo(sine(f, frames: 48_000, amplitude: 0.2)), sound)
      let measured = decibels(amplitude(of: f, in: left(out[24_000...])) / 0.2)
      let drawn = EQMath.response(sound.eq.bands().map { $0.biquad(sampleRate: 48_000) }, at: [f], sampleRate: 48_000)[0] - 6
      #expect(abs(measured - drawn) < 0.02, "\(f) Hz")
    }
  }

  @Test func bandsCanWorkOnOneEar() {
    var sound = SoundSettings()
    sound.eq.mode = .expert
    sound.eq.expert = [EQBand(type: .peak, frequency: 1000, gain: 6, q: 1, channel: .left)]
    sound.eq.autoPreamp = false
    let out = Chain().run(stereo(sine(1000, frames: 48_000, amplitude: 0.2)), sound)
    #expect(abs(decibels(rms(left(out[24_000...])) / rms(right(out[24_000...]))) - 6) < 0.02)
  }
}

@Suite struct SpaceTests {
  @Test func crossfeedLeavesTheCentreAlone() {
    var sound = SoundSettings()
    sound.space.crossfeed = 1
    for f in [60.0, 300, 1000, 5000] {
      let out = Chain().run(stereo(sine(f, frames: 48_000, amplitude: 0.3)), sound)
      #expect(abs(decibels(amplitude(of: f, in: left(out[24_000...])) / 0.3)) < 0.05)
    }
    // Hard-panned bass reaches the other ear, a little later and quieter.
    let x = sine(200, frames: 48_000, amplitude: 0.3), out = Chain().run(stereo(x, x.map { _ in 0 }), sound)
    let bleed = decibels(rms(right(out[24_000...])) / rms(left(out[24_000...])))
    #expect(bleed > -12 && bleed < -2)
  }

  @Test func widthAndMono() {
    let l = sine(500, frames: 24_000), r = sine(700, frames: 24_000)
    var sound = SoundSettings()
    sound.space.mono = true
    let mono = Chain().run(stereo(l, r), sound)
    #expect(mono[12_000...].allSatisfy { abs($0.x - $0.y) < 1e-6 })
    sound.space.mono = false
    sound.space.width = 1.4
    // Centred sound doesn't care about width.
    let centred = Chain().run(stereo(l), sound)
    #expect(abs(decibels(rms(left(centred[12_000...])) / rms(l[12_000...]))) < 0.05)
  }

  /// Impulse response of chain + room; the impulse arrives after the filters have settled.
  private func response(_ room: Room, mix: Double, rate: Double, seconds: Double) -> Frames {
    var sound = SoundSettings()
    sound.space.roomEnabled = true
    sound.space.room = room
    sound.space.mix = mix
    let chain = Chain(rate: rate), lead = Int(rate * 0.3)
    var input = Frames(repeating: .zero, count: lead + Int(rate * seconds))
    input[lead] = CSFrame(0.5, 0.5)
    return Array(chain.run(input, sound) { $0.limiter = false }[lead...])
  }

  @Test(arguments: Room.allCases) func roomsKeepTheTone(room: Room) {
    for rate in [48_000.0, 192_000] {
      let bands = thirdOctaves(left(response(room, mix: 0.36, rate: rate, seconds: 2.6)), rate: rate)
      let reference = 20 * log10(0.5)
      let mean = bands.reduce(0, +) / Double(bands.count)
      #expect(bands.allSatisfy { abs($0 - mean) < 1.5 }, "\(room) at \(rate): \(bands.map { Int(($0 - mean) * 100) })")
      #expect(abs(mean - reference) < 1.5, "\(room) at \(rate) level \(mean - reference)")
    }
  }

  @Test(arguments: Room.allCases) func roomsAreSmoothNotAStringOfEchoes(room: Room) {
    // Abel & Huang's echo density: 1 when the tail is as dense as noise.
    let tail = left(response(room, mix: 1, rate: 48_000, seconds: 0.4)), centre = 4_800 + Int(room.shape.preDelay * 48_000), half = 480
    let window = tail[(centre - half)..<(centre + half)], deviation = rms(window)
    let outside = Double(window.filter { abs($0) > deviation }.count) / Double(window.count)
    #expect(outside / 0.3173 > 0.8, "\(room) \(outside / 0.3173)")
  }

  @Test(arguments: Room.allCases) func roomsDontRing(room: Room) {
    // A tail that repeats itself sounds metallic, like a drain pipe. Compare it with itself, later.
    let r = left(response(room, mix: 1, rate: 48_000, seconds: 0.7)), start = 4_800 + Int(room.shape.preDelay * 48_000)
    // Flatten the decay first, so the start doesn't outweigh the rest.
    let tail = (0..<16_384).map { r[start + $0] * pow(10, 3 * Double($0) / 48_000 / room.shape.rt60) }
    let energy = tail.reduce(0) { $0 + $1 * $1 }
    var worst = 0.0
    tail.withUnsafeBufferPointer { t in
      for lag in 240..<6_000 {
        var sum = 0.0
        vDSP_dotprD(t.baseAddress!, 1, t.baseAddress! + lag, 1, &sum, vDSP_Length(t.count - lag))
        worst = max(worst, abs(sum) / energy)
      }
    }
    #expect(worst < 0.17, "\(room) repeats itself: \(worst)")
  }

  @Test func tailsDieAway() {
    for room in Room.allCases {
      let r = left(response(room, mix: 1, rate: 48_000, seconds: room.shape.rt60 * 2.2 + 0.3))
      #expect(r.suffix(2_400).allSatisfy { abs($0) < 1e-4 }, "\(room)")
    }
  }
}

@Suite struct LevelTests {
  @Test(arguments: [(40.0, 48_000.0), (60, 96_000), (1000, 48_000), (100, 192_000)])
  func limiterIsCleanAndNeverOvershoots(frequency: Double, rate: Double) {
    let out = Chain(rate: rate).run(stereo(sine(frequency, frames: Int(rate) * 2, amplitude: 1, rate: rate)), SoundSettings()) { $0.boost = 2 }
    let settled = left(out[Int(rate)...])
    #expect((settled.map(abs).max() ?? 1) < 0.945)
    let fundamental = amplitude(of: frequency, in: settled, rate: rate)
    let harmonics = (2...7).map { amplitude(of: frequency * Double($0), in: settled, rate: rate) }
    #expect(sqrt(harmonics.reduce(0) { $0 + $1 * $1 }) / fundamental < 0.003)
  }

  @Test func limiterCatchesPeaksBetweenSamples() {
    // A quarter-rate tone sampled at 45° shows 0.707 of its real peak in the samples.
    let x = (0..<48_000).map { 1.6 * sin(.pi / 2 * Double($0) + .pi / 4) }
    let out = left(Chain().run(stereo(x), SoundSettings()))[24_000...]
    #expect((out.map(abs).max() ?? 1) * sqrt(2) < 0.97)
  }

  @Test func compareIsLevelMatched() {
    var sound = SoundSettings()
    sound.bass.enabled = true
    sound.bass.curve = .deep
    sound.bass.strength = 1
    sound.space.roomEnabled = true
    sound.space.mix = 0.4
    let chain = Chain(), input = pinkish(frames: 48_000 * 12)
    let processed = chain.run(input, sound), original = chain.run(input, sound) { $0.original = true }
    func loudness(_ f: Frames) -> Double {
      let meter = Chain()
      _ = meter.run(f, SoundSettings())
      return Double(cs_chain_meters(meter.chain).inputLoudness)
    }
    #expect(abs(loudness(processed) - loudness(original)) < 0.5)
    // And it really is the original: same shape, one gain.
    let latency = Int(cs_chain_latency(chain.chain)), from = 48_000 * 10
    let ratio = original[from + latency].x / input[from].x
    #expect((from..<from + 2000).allSatisfy { abs(original[$0 + latency].x - ratio * input[$0].x) < 2e-3 })
  }

  @Test func autoLevelBringsQuietAndLoudTogether() {
    var sound = SoundSettings()
    sound.level.autoLevel = true
    func result(_ amplitude: Double) -> Double {
      let chain = Chain()
      _ = chain.run(pinkish(frames: 48_000 * 25, amplitude: amplitude), sound)
      return Double(cs_chain_meters(chain.chain).outputLoudness)
    }
    let quiet = result(0.08), loud = result(0.4)      // 14 dB apart; lifting stops at +12 dB
    #expect(abs(quiet - loud) < 1.5, "quiet \(quiet), loud \(loud)")
    #expect(abs(loud + 16) < 2, "loud \(loud)")
  }

  @Test func nightModeNarrowsTheGap() {
    var sound = SoundSettings()
    sound.level.night = 1
    let quiet = pinkish(frames: 48_000 * 4, amplitude: 0.02), loud = pinkish(frames: 48_000 * 4, amplitude: 0.5)
    let out = Chain().run(quiet + loud, sound)
    let before = decibels(rms(left(loud[96_000...])) / rms(left(quiet[96_000...])))
    let after = decibels(rms(left(out[288_000..<384_000])) / rms(left(out[96_000..<192_000])))
    #expect(after < before - 6, "\(before) → \(after)")
  }

  @Test func warmthAndTubeStayGentle() {
    var sound = SoundSettings()
    sound.bass.enabled = true
    sound.bass.strength = 0
    sound.bass.warmth = 0.35
    let out = left(Chain().run(stereo(sine(50, frames: 96_000)), sound)[48_000...])
    let fundamental = amplitude(of: 50, in: out)
    #expect(decibels(amplitude(of: 100, in: out) / fundamental) < -22)
    #expect(decibels(amplitude(of: 150, in: out) / fundamental) < -28)
    #expect(decibels(amplitude(of: 100, in: out) / fundamental) > -45)       // but it's there
  }
}

@Suite struct ClickTests {
  /// Largest jump in slope; a click shows up as a spike far above the music's own.
  private func roughness(_ x: [Double]) -> Double {
    (2..<x.count).reduce(0) { max($0, abs(x[$1] - 2 * x[$1 - 1] + x[$1 - 2])) }
  }

  @Test func changingAnythingWhilePlayingIsSmooth() {
    let input = stereo(sine(200, frames: 14_400, amplitude: 0.3))
    var changes: [(String, (inout SoundSettings) -> Void)] = [
      ("eq", { $0.eq.mode = .advanced; $0.eq.graphic = [9, 7, 4, 2, 0, -2, 3, 5, 6, 6] }),
      ("bass", { $0.bass.enabled = true; $0.bass.strength = 1.2; $0.bass.warmth = 0 }),
      ("crossfeed", { $0.space.crossfeed = 1 }), ("mono", { $0.space.mono = true }), ("width", { $0.space.width = 1.6 }),
      ("room", { $0.space.roomEnabled = true; $0.space.mix = 0.8 }), ("voice", { $0.tone.voice = 1 }),
      ("tube", { $0.tone.tube = 1 }), ("clarity", { $0.tone.clarity = 1 }), ("night", { $0.level.night = 1 }),
      ("auto level", { $0.level.autoLevel = true })
    ]
    changes.append(("low volume", { $0.level.lowVolume = true }))
    for (name, change) in changes {
      let chain = Chain()
      var sound = SoundSettings()
      let steady = roughness(left(chain.run(input, sound)[4_800...]))
      change(&sound)
      let on = roughness(left(chain.run(input, sound) { $0.volumeDB = -30 }))
      let off = roughness(left(chain.run(input, SoundSettings())))
      #expect(on < steady * 6 && off < steady * 6, "\(name): steady \(steady), on \(on), off \(off)")
    }
  }

  @Test func hammeringRoomsAndProfilesStaysStable() {
    let chain = Chain(), input = pinkish(frames: 700)
    for i in 0..<400 {
      var sound = SoundSettings()
      sound.space.roomEnabled = i % 7 != 0
      sound.space.room = Room.allCases[i % 9]
      sound.space.mix = Double(i % 11) / 10
      sound.bass.enabled = i % 3 == 0
      sound.bass.curve = BassCurve.allCases[i % 4]
      sound.eq.mode = EQMode.allCases[i % EQMode.allCases.count]
      sound.eq.fine = (0..<31).map { Double(($0 * i) % 25) - 12 }
      let out = chain.run(input, sound, block: 1 + i * 37 % 700)
      #expect(out.allSatisfy { $0.x.isFinite && abs($0.x) < 1 && abs($0.y) < 1 })
    }
  }
}

@Suite struct LoudnessCurveTests {
  @Test func matchesThePublishedContours() {
    // ISO 226:2003, 40 phon.
    let published: [Double: Double] = [20: 99.85, 100: 64.37, 1000: 40.01, 3150: 35.61, 10_000: 54.28]
    let contour = EqualLoudness.contour(phon: 40)
    for (f, level) in published {
      let i = EqualLoudness.frequencies.firstIndex(of: f)!
      #expect(abs(contour[i] - level) < 0.05, "\(f) Hz: \(contour[i])")
    }
  }

  @Test func threeShelvesFollowTheCorrection() {
    for volume in [-10.0, -25, -40] {
      let filters = EqualLoudness.bands(volumeDB: volume, strength: 1).map { $0.biquad(sampleRate: 96_000) }
      let wanted = EqualLoudness.correction(phon: max(30, 80 + volume))
      for (i, f) in EqualLoudness.frequencies.enumerated() where f >= 31.5 && f <= 8000 {
        let got = EQMath.response(filters, at: [f], sampleRate: 96_000)[0]
        #expect(abs(got - wanted[i]) < 2.5, "\(volume) dB, \(f) Hz: wanted \(wanted[i]), got \(got)")
      }
    }
    #expect(EqualLoudness.bands(volumeDB: 0, strength: 1).isEmpty)
  }
}
