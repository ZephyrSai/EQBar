import AudioToolbox
import AVFAudio
import CSound
import CoreAudio
import Foundation
import Testing
@testable import EQBarCore

private let rate = 48_000.0
private func level(_ x: [Float]) -> Float { Float(rms(x.map(Double.init))) }

@Suite struct BiquadTests {
  @Test func peakHitsItsGainAtTheCentreFrequency() {
    let band = EQBand(type: .peak, frequency: 1000, gain: 6, q: 1.41)
    let db = band.biquad(sampleRate: rate).magnitudeDB(at: 1000, sampleRate: rate)
    #expect(abs(db - 6) < 0.01)
  }

  @Test func shelvesReachTheirGainFarFromTheCorner() {
    let low = EQBand(type: .lowShelf, frequency: 200, gain: -8, q: 0.7).biquad(sampleRate: rate)
    #expect(abs(low.magnitudeDB(at: 20, sampleRate: rate) + 8) < 0.2)
    #expect(abs(low.magnitudeDB(at: 10_000, sampleRate: rate)) < 0.1)
    let high = EQBand(type: .highShelf, frequency: 4000, gain: 5, q: 0.7).biquad(sampleRate: rate)
    #expect(abs(high.magnitudeDB(at: 18_000, sampleRate: rate) - 5) < 0.3)
  }

  @Test func butterworthLowPassIsMinus3dBAtCutoff() {
    let lp = EQBand(type: .lowPass, frequency: 2000, q: 1 / sqrt(2)).biquad(sampleRate: rate)
    #expect(abs(lp.magnitudeDB(at: 2000, sampleRate: rate) + 3.01) < 0.05)
  }

  @Test func autoPreampMatchesThePeakOfTheCascade() {
    let bands = [EQBand(type: .peak, frequency: 100, gain: 4, q: 1), EQBand(type: .peak, frequency: 120, gain: 4, q: 1)]
    let peak = EQMath.peakGain(bands, sampleRate: rate)
    #expect(peak > 7 && peak < 8.5)
  }
}

@Suite struct MailboxTests {
  @Test func snapshotsInUseSurvive() {
    let mailbox = SnapshotMailbox()
    weak var first: ParamSnapshot?
    weak var second: ParamSnapshot?
    do {
      let a = ParamSnapshot(), b = ParamSnapshot()
      (first, second) = (a, b)
      mailbox.publish(a)
      mailbox.hold(mailbox.newest()!)       // the audio thread is playing the first
      mailbox.publish(b)
    }
    mailbox.publish(ParamSnapshot())        // fading out: still holding the first
    #expect(first != nil && second != nil)
    mailbox.hold(mailbox.newest()!)
    mailbox.collect()
    #expect(first == nil && second == nil)
    #expect(mailbox.pendingCount == 0)
  }

  @Test func neverPickedUpSnapshotsGoAfterTheGracePeriod() async throws {
    let mailbox = SnapshotMailbox()
    mailbox.publish(ParamSnapshot())
    mailbox.hold(mailbox.newest()!)
    for _ in 0..<5 { mailbox.publish(ParamSnapshot()) }
    #expect(mailbox.pendingCount == 5)
    try await Task.sleep(for: .milliseconds(1100))
    mailbox.collect()
    #expect(mailbox.pendingCount == 1)      // only the one still held
  }
}

/// Drives RenderContext exactly like the I/O callback would, with synthetic Core Audio buffers.
@Suite struct RenderPathTests {
  private let pair = ChannelPair(leftBuffer: 0, leftChannel: 0, rightBuffer: 0, rightChannel: 1)

  /// `inputs` are interleaved stereo; returns one interleaved array per output buffer.
  private func render(_ context: RenderContext, inputs: [[Float]], frames: Int, outputChannels: [Int] = [2]) -> [[Float]] {
    let inList = AudioBufferList.allocate(maximumBuffers: max(1, inputs.count)), outList = AudioBufferList.allocate(maximumBuffers: outputChannels.count)
    let inData = inputs.map { input -> UnsafeMutablePointer<Float> in
      let p = UnsafeMutablePointer<Float>.allocate(capacity: input.count)
      p.initialize(from: input, count: input.count)
      return p
    }
    let outData = outputChannels.map { UnsafeMutablePointer<Float>.allocate(capacity: frames * $0) }
    defer { (inData + outData).forEach { $0.deallocate() }; free(inList.unsafeMutablePointer); free(outList.unsafeMutablePointer) }
    for i in inputs.indices { inList[i] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(inputs[i].count * 4), mData: inData[i]) }
    for (i, channels) in outputChannels.enumerated() {
      outList[i] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(frames * channels * 4), mData: outData[i])
    }
    context.render(input: inList.unsafePointer, output: outList.unsafeMutablePointer)
    return outputChannels.enumerated().map { Array(UnsafeBufferPointer(start: outData[$0], count: frames * $1)) }
  }

  private func interleaved(_ mono: [Double]) -> [Float] { mono.flatMap { [Float($0), Float($0)] } }
  private func channel(_ data: [Float], _ c: Int, of n: Int = 2) -> [Double] { stride(from: c, to: data.count, by: n).map { Double(data[$0]) } }

  private func makeContext(taps: Int = 1, outputs: [ChannelPair]? = nil) -> RenderContext {
    RenderContext(sampleRate: rate, maxFrames: 512,
                  taps: (0..<taps).map { ChannelPair(leftBuffer: $0, leftChannel: 0, rightBuffer: $0, rightChannel: 1) },
                  outputs: outputs ?? [pair])
  }

  @Test func passesAudioThroughBeforeAnyConfiguration() {
    let context = makeContext(), x = sine(440, frames: 4800)     // larger than maxFrames: exercises chunking
    var out: [Float] = []
    for _ in 0..<6 { out = render(context, inputs: [interleaved(x)], frames: x.count)[0] }
    #expect(abs(rms(channel(out, 0)) - rms(x)) < 0.001)
  }

  @Test func appliesVolumeAndBalanceAfterTheLimiter() {
    let context = makeContext(), x = interleaved(sine(480, frames: 4800, amplitude: 0.8))
    let params = SoundDesign.parameters(SoundSettings(), { var s = SoundDesign.Situation(sampleRate: rate); s.boost = 4; return s }())
    context.mailbox.publish(ParamSnapshot(params: params, outputs: [.init(left: 1, right: 0.125)]))
    var out: [Float] = []
    for _ in 0..<10 { out = render(context, inputs: [x], frames: 4800)[0] }
    #expect((out.map(abs).max() ?? 1) < 0.945)                  // ×4 of 0.8 would be 3.2
    #expect(abs(rms(channel(out, 1)) / rms(channel(out, 0)) - 0.125) < 0.001)
  }

  @Test func mutedAppIsSilentAndOthersAreNot() {
    let context = makeContext(taps: 2), a = sine(400, frames: 4800, amplitude: 0.3), b = sine(1000, frames: 4800, amplitude: 0.3)
    context.mailbox.publish(ParamSnapshot(strips: [.init(), .init(gain: 0)]))
    var out: [Float] = []
    for _ in 0..<8 { out = render(context, inputs: [interleaved(a), interleaved(b)], frames: 4800)[0] }
    #expect(abs(amplitude(of: 400, in: channel(out, 0)) - 0.3) < 0.001)
    #expect(amplitude(of: 1000, in: channel(out, 0)) < 1e-6)
  }

  @Test func aBadSampleFromOneAppHurtsNobody() {
    let context = makeContext(taps: 2), a = sine(400, frames: 4800, amplitude: 0.3), b = sine(1000, frames: 4800, amplitude: 0.3)
    context.mailbox.publish(ParamSnapshot(strips: [.init(), .init(eq: [EQBand(type: .peak, frequency: 1000, gain: 6, q: 1)])]))
    for bad in [Float.nan, .infinity, 1e30] {
      var broken = interleaved(b)
      broken[200] = bad
      _ = render(context, inputs: [interleaved(a), broken], frames: 4800)
      var out: [Float] = []
      for _ in 0..<4 { out = render(context, inputs: [interleaved(a), interleaved(b)], frames: 4800)[0] }
      #expect(abs(amplitude(of: 400, in: channel(out, 0)) - 0.3) < 0.001)
      #expect(abs(amplitude(of: 1000, in: channel(out, 0)) - 0.6) < 0.01)
    }
  }

  @Test func badNumbersInTheSettingsDontStick() {
    let context = makeContext(), x = interleaved(sine(400, frames: 4800, amplitude: 0.3))
    let bad = cs_params_create()!
    bad.pointee.headroom = .nan
    bad.pointee.boost = .infinity
    bad.pointee.width = .nan
    bad.pointee.warmth = .nan
    bad.pointee.roomMix = .nan
    bad.pointee.room = true
    bad.pointee.autoLevel = true
    bad.pointee.autoLevelTarget = .nan
    cs_params_add(bad, Int32(CS_EQ), [.nan, 0, 0, 0, 0], [1e200, 0, 0, 0, 0])
    context.mailbox.publish(ParamSnapshot(params: bad))
    for _ in 0..<4 { #expect(render(context, inputs: [x], frames: 4800)[0].allSatisfy { $0.isFinite }) }
    context.mailbox.publish(ParamSnapshot())
    var out: [Float] = []
    for _ in 0..<20 { out = render(context, inputs: [x], frames: 4800)[0] }
    #expect(abs(amplitude(of: 400, in: channel(out, 0)) - 0.3) < 0.001)
  }

  @Test func absurdlyStackedBoostsStillStopAtTheCeiling() {
    let context = makeContext(), x = interleaved(sine(400, frames: 4800, amplitude: 0.9))
    var s = SoundSettings()
    s.eq.mode = .expert
    s.eq.expert = (0..<64).map { _ in EQBand(frequency: 400, gain: 30, q: 1) }     // 1920 dB
    s.eq.autoPreamp = false
    s.eq.preampDB = 12
    context.mailbox.publish(ParamSnapshot(params: SoundDesign.parameters(s, .init(sampleRate: rate))))
    for _ in 0..<20 { #expect(render(context, inputs: [x], frames: 4800)[0].allSatisfy { abs($0) <= 0.945 }) }
    context.mailbox.publish(ParamSnapshot())
    var out: [Float] = []
    for _ in 0..<40 { out = render(context, inputs: [x], frames: 4800)[0] }
    #expect(abs(amplitude(of: 400, in: channel(out, 0)) - 0.9) < 0.001)
  }

  @Test func theLipSyncDelayKeepsTheWholeSound() {
    let context = makeContext(), silence = [Float](repeating: 0, count: 9600)
    context.mailbox.publish(ParamSnapshot(outputs: [.init(delay: 24_000)], silenceFrames: 4800))
    for _ in 0..<4 { _ = render(context, inputs: [silence], frames: 4800) }
    var energy = 0.0
    for _ in 0..<5 { energy += channel(render(context, inputs: [interleaved(sine(400, frames: 4800, amplitude: 0.3))], frames: 4800)[0], 0).reduce(0) { $0 + $1 * $1 } }
    for _ in 0..<20 { energy += channel(render(context, inputs: [silence], frames: 4800)[0], 0).reduce(0) { $0 + $1 * $1 } }
    #expect(abs(energy / (5 * 4800 * 0.045) - 1) < 0.01)
  }

  @Test func switchingTheDelayOnNeverPlaysOldSound() {
    let context = makeContext(), silence = [Float](repeating: 0, count: 9600), x = interleaved(sine(400, frames: 4800, amplitude: 0.3))
    func publish(_ delay: Int) { context.mailbox.publish(ParamSnapshot(outputs: [.init(delay: delay)], silenceFrames: 1_000_000)) }
    publish(9600)
    for _ in 0..<10 { _ = render(context, inputs: [x], frames: 4800) }
    publish(0)
    for _ in 0..<10 { _ = render(context, inputs: [silence], frames: 4800) }
    publish(24_000)
    for _ in 0..<10 { #expect(render(context, inputs: [silence], frames: 4800)[0].allSatisfy { abs($0) < 1e-6 }) }
  }

  @Test func flatBandsStopCostingAnything() {
    func filters(_ gains: [Double]) -> Int32 {
      let chain = cs_chain_create(rate)!, params = cs_params_create()!, frames = 48_000
      let buffer = UnsafeMutablePointer<CSFrame>.allocate(capacity: frames), dry = UnsafeMutablePointer<CSFrame>.allocate(capacity: frames)
      defer { cs_chain_free(chain); cs_params_free(params); buffer.deallocate(); dry.deallocate() }
      buffer.initialize(repeating: CSFrame(0.1, 0.1), count: frames)
      dry.initialize(repeating: CSFrame(0.1, 0.1), count: frames)
      for gain in gains { let c = SoundDesign.coefficients(EQBand(gain: gain), rate); cs_params_add(params, Int32(CS_EQ), c, c) }
      cs_chain_process(chain, params, buffer, dry, Int32(frames))
      return cs_chain_filters(chain)
    }
    #expect(filters([3, 0, 0]) == 1)
    #expect(filters([0, 0, 0]) == 0)
    #expect(filters([0, 0, 3]) == 3)
  }

  @Test func appsHaveTheirOwnEqualizer() {
    let context = makeContext(taps: 2), x = interleaved(sine(1000, frames: 4800, amplitude: 0.2))
    context.mailbox.publish(ParamSnapshot(strips: [.init(gain: 0), .init(eq: [EQBand(type: .peak, frequency: 1000, gain: -12, q: 1)])]))
    var out: [Float] = []
    for _ in 0..<10 { out = render(context, inputs: [x, x], frames: 4800)[0] }
    #expect(abs(decibels(amplitude(of: 1000, in: channel(out, 0)) / 0.2) + 12) < 0.02)
  }

  @Test func priorityAppsTurnTheOthersDownAndBack() {
    let context = makeContext(taps: 2), music = sine(400, frames: 4800, amplitude: 0.3), voice = sine(1000, frames: 4800, amplitude: 0.3)
    context.mailbox.publish(ParamSnapshot(strips: [.init(), .init(priority: true)], duckingGain: 0.2))
    var out: [Float] = []
    for _ in 0..<15 { out = render(context, inputs: [interleaved(music), interleaved(voice)], frames: 4800)[0] }
    #expect(abs(amplitude(of: 400, in: channel(out, 0)) - 0.06) < 0.003)
    #expect(abs(amplitude(of: 1000, in: channel(out, 0)) - 0.3) < 0.002)
    for _ in 0..<60 { out = render(context, inputs: [interleaved(music), interleaved(voice.map { _ in 0 })], frames: 4800)[0] }
    #expect(abs(amplitude(of: 400, in: channel(out, 0)) - 0.3) < 0.002)
  }

  @Test func severalOutputsEachWithTheirOwnLevelDelayAndChannels() {
    // A stereo device, an 8-channel interface using 3+4, and a one-channel speaker.
    let context = makeContext(outputs: [pair, ChannelPair(leftBuffer: 1, leftChannel: 2, rightBuffer: 1, rightChannel: 3),
                                        ChannelPair(leftBuffer: 2, leftChannel: 0, rightBuffer: 2, rightChannel: 0)])
    context.mailbox.publish(ParamSnapshot(outputs: [.init(), .init(left: 0.5, right: 0.5, delay: 480), .init()]))
    let x = sine(100, frames: 4800, amplitude: 0.4)
    var out: [[Float]] = []
    for _ in 0..<10 { out = render(context, inputs: [interleaved(x)], frames: 4800, outputChannels: [2, 8, 1]) }
    let main = channel(out[0], 0), second = channel(out[1], 2, of: 8)
    // 480 frames is one period of 100 Hz, so a correct delay lines up exactly.
    #expect((500..<4800).allSatisfy { abs(second[$0] - 0.5 * main[$0]) < 1e-3 })
    #expect(channel(out[1], 0, of: 8).allSatisfy { $0 == 0 })
    #expect(abs(rms(channel(out[2], 0, of: 1)) - rms(main)) < 1e-3)
  }

  @Test func swappedChannels() {
    let context = makeContext()
    context.mailbox.publish(ParamSnapshot(outputs: [.init(swap: true)]))
    let input = sine(400, frames: 4800).flatMap { [Float($0), Float(0)] }
    var out: [Float] = []
    for _ in 0..<8 { out = render(context, inputs: [input], frames: 4800)[0] }
    #expect(rms(channel(out, 0)) < 1e-6 && rms(channel(out, 1)) > 0.3)
  }

  @Test func keepsTheDACAwakeOnlyWhenAsked() {
    let context = makeContext(), silence = [Float](repeating: 0, count: 9600)
    for awake in [false, true] {
      context.mailbox.publish(ParamSnapshot(awake: awake, silenceFrames: 100))
      var out: [Float] = []
      for _ in 0..<6 { out = render(context, inputs: [silence], frames: 4800)[0] }
      let peak = out.map(abs).max() ?? 0
      if awake { #expect(peak > 0 && peak < 1e-6) } else { #expect(peak == 0) }
    }
  }

  @Test func survivesMissingBuffersAndGarbage() {
    let context = makeContext(taps: 2)
    #expect(render(context, inputs: [], frames: 512)[0].allSatisfy { $0 == 0 })
    var broken = interleaved(sine(400, frames: 512))
    broken[100] = .nan
    broken[200] = .infinity
    let out = render(context, inputs: [broken], frames: 512)[0]
    #expect(out.allSatisfy { $0.isFinite })
  }

  @Test func volumeAndMuteChangesDontClick() {
    let context = makeContext(taps: 2), n = 512
    var phase = 0, samples: [Double] = []
    for block in 0..<90 {
      if block == 30 { context.mailbox.publish(ParamSnapshot(strips: [.init(gain: 0), .init()], outputs: [.init(left: 1, right: 1)])) }
      if block == 60 { context.mailbox.publish(ParamSnapshot(strips: [.init(gain: 1), .init()], outputs: [.init(left: 0.2, right: 1)])) }
      let x = (0..<n).map { 0.4 * sin(2 * .pi * 200 * Double(phase + $0) / rate) }
      phase += n
      samples += channel(render(context, inputs: [interleaved(x), interleaved(x)], frames: n)[0], 0)
    }
    func roughness(_ r: Range<Int>) -> Double { r.reduce(0) { max($0, abs(samples[$1] - 2 * samples[$1 - 1] + samples[$1 - 2])) } }
    #expect(roughness(28 * n..<90 * n) < roughness(20 * n..<28 * n) * 3)
  }

  @Test func theLastSoundDoesNotEchoIntoTheNext() {
    let context = makeContext()
    var sound = SoundSettings()
    sound.space.roomEnabled = true
    sound.space.room = .cathedral
    sound.space.mix = 1
    context.mailbox.publish(ParamSnapshot(params: SoundDesign.parameters(sound, .init(sampleRate: rate)), silenceFrames: 200_000))
    for _ in 0..<6 { _ = render(context, inputs: [interleaved(sine(400, frames: 4800))], frames: 4800) }
    let quiet = [Float](repeating: 0, count: 9600)
    #expect((render(context, inputs: [quiet], frames: 4800)[0].map(abs).max() ?? 0) > 0.01)      // the tail
    context.forgetTheLastSound()                                                                  // what a long pause does
    #expect((render(context, inputs: [quiet], frames: 4800)[0].map(abs).max() ?? 1) < 1e-6)
  }

  @Test(arguments: [Float.nan, .infinity, -.infinity, 3e38], 0..<4)
  func anImpulseWithBadNumbersInAnyPathIsRefused(bad: Float, path: Int) {
    var paths = [[Float]](repeating: [Float](repeating: 0, count: 256), count: 4)
    paths[0][0] = 0.01
    paths[3][0] = 0.01
    paths[path][40] = bad
    #expect(throws: ImpulseError.self) { _ = try ImpulseResponse(responses: paths, sampleRate: rate) }
  }

  @Test func addingAnImpulseResponseDipsInsteadOfClicking() throws {
    let context = makeContext(), n = 512
    var impulse = [Float](repeating: 0, count: 4000)
    impulse[0] = 1
    let response = try ImpulseResponse(responses: [impulse], sampleRate: rate)
    var phase = 0, samples: [Double] = []
    for block in 0..<120 {
      if block == 40 { context.mailbox.publish(ParamSnapshot(impulse: response)) }
      if block == 80 { context.mailbox.publish(ParamSnapshot()) }
      let x = (0..<n).map { 0.4 * sin(2 * .pi * 200 * Double(phase + $0) / rate) }
      phase += n
      samples += channel(render(context, inputs: [interleaved(x)], frames: n)[0], 0)
    }
    func roughness(_ r: Range<Int>) -> Double { r.reduce(0) { max($0, abs(samples[$1] - 2 * samples[$1 - 1] + samples[$1 - 2])) } }
    let steady = roughness(30 * n..<39 * n)
    #expect(roughness(39 * n..<50 * n) < steady * 6)
    #expect(roughness(79 * n..<90 * n) < steady * 6)
    #expect(abs(rms(samples[60 * n..<78 * n]) - rms(samples[20 * n..<38 * n])) < 0.005)
  }
}

@Suite struct ConvolverTests {
  private func convolve(_ input: Frames, _ responses: [[Float]], rate: Double = 48_000, block: Int = 333) throws -> (Frames, Int) {
    let pointers = responses.map { r -> UnsafePointer<Float>? in
      let p = UnsafeMutablePointer<Float>.allocate(capacity: r.count); p.initialize(from: r, count: r.count); return UnsafePointer(p)
    }
    defer { pointers.forEach { $0?.deallocate() } }
    let convolver = try #require(cs_convolver_create(pointers, Int32(responses.count), Int32(responses[0].count), rate))
    defer { cs_convolver_free(convolver) }
    var out = input, offset = 0
    while offset < out.count {
      let n = min(block, out.count - offset)
      out.withUnsafeMutableBufferPointer { cs_convolver_process(convolver, $0.baseAddress! + offset, Int32(n)) }
      offset += n
    }
    return (out, Int(cs_convolver_latency(convolver)))
  }

  @Test(arguments: [1, 2, 4]) func matchesDirectConvolution(channels: Int) throws {
    let input = pinkish(frames: 6000), length = 1300
    let responses = (0..<channels).map { c in (0..<length).map { Float(exp(-Double($0) / 200) * sin(Double($0 * (c + 3)))) } }
    let (out, latency) = try convolve(input, responses)
    func direct(_ n: Int, _ path: Int, _ side: KeyPath<CSFrame, Double>) -> Double {
      (0..<min(length, n + 1)).reduce(0) { $0 + Double(responses[path][$1]) * input[n - $1][keyPath: side] }
    }
    for n in stride(from: 0, to: 6000 - latency, by: 97) {
      let l: Double, r: Double
      switch channels {
      case 1: (l, r) = (direct(n, 0, \.x), direct(n, 0, \.y))
      case 2: (l, r) = (direct(n, 0, \.x), direct(n, 1, \.y))
      default: (l, r) = (direct(n, 0, \.x) + direct(n, 2, \.y), direct(n, 1, \.x) + direct(n, 3, \.y))
      }
      #expect(abs(out[n + latency].x - l) < 1e-5 && abs(out[n + latency].y - r) < 1e-5)
    }
  }

  private func write(_ channels: [[Float]], rate: Double) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels.count))!
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: layout)
    let file = try AVAudioFile(forWriting: url, settings: format.settings), buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count))!
    buffer.frameLength = buffer.frameCapacity
    for (c, data) in channels.enumerated() { buffer.floatChannelData![c].update(from: data, count: data.count) }
    try file.write(from: buffer)
    return url
  }

  @Test func filesAreResampledAndLevelled() throws {
    var impulse = [Float](repeating: 0, count: 2000)
    impulse[0] = 7                                        // far too loud on purpose
    let url = try write([impulse], rate: 44_100)
    defer { try? FileManager.default.removeItem(at: url) }
    let response = try ImpulseResponse(url: url, sampleRate: 96_000)
    #expect(abs(response.seconds - 2000 / 44_100.0) < 0.002)
    var out = stereo(sine(1000, frames: 48_000, amplitude: 0.3, rate: 96_000))
    out.withUnsafeMutableBufferPointer { cs_convolver_process(response.convolver, $0.baseAddress!, Int32($0.count)) }
    #expect(abs(decibels(amplitude(of: 1000, in: left(out[24_000...]), rate: 96_000) / 0.3)) < 0.5)
  }

  /// A file recorded at another sample rate must sound the same, even when its very first sample is the loudest.
  @Test(arguments: [(44_100.0, 48_000.0), (44_100, 96_000), (96_000, 48_000), (48_000, 192_000)])
  func resamplingAnImpulseKeepsItsTone(_ rates: (from: Double, to: Double)) throws {
    var click = [Float](repeating: 0, count: 2000)
    click[0] = 1
    let response = try ImpulseResponse.resample(click, from: rates.from, to: rates.to)
    func level(_ f: Double) -> Double {
      let w = 2 * Double.pi * f / rates.to
      let (re, im) = response.enumerated().reduce((0.0, 0.0)) { ($0.0 + Double($1.element) * cos(w * Double($1.offset)), $0.1 + Double($1.element) * sin(w * Double($1.offset))) }
      return 10 * log10(re * re + im * im)
    }
    let reference = level(1000)
    for f in [30.0, 100, 300, 3000, 10_000, 16_000] { #expect(abs(level(f) - reference) < 0.05, "\(f) Hz: \(level(f) - reference) dB") }
  }

  @Test func badFilesAreRefusedWithAReason() throws {
    #expect(throws: ImpulseError.self) { _ = try ImpulseResponse(url: URL(fileURLWithPath: "/nowhere/room.wav"), sampleRate: rate) }
    let three = try write(Array(repeating: [1, 0, 0, 0], count: 3), rate: 48_000), silent = try write([[0, 0, 0, 0]], rate: 48_000)
    let text = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    try Data("not audio".utf8).write(to: text)
    for url in [three, silent, text] {
      #expect(throws: ImpulseError.self) { _ = try ImpulseResponse(url: url, sampleRate: rate) }
      try? FileManager.default.removeItem(at: url)
    }
  }

  @Test func hugeFilesAreTrimmed() throws {
    var long = [Float](repeating: 0, count: 48_000 * 9)
    long[0] = 1
    let url = try write([long, long], rate: 48_000)
    defer { try? FileManager.default.removeItem(at: url) }
    let response = try ImpulseResponse(url: url, sampleRate: rate)
    #expect(response.seconds <= ImpulseResponse.maximumSeconds + 0.01)
  }
}

@Suite struct RecorderTests {
  @Test(arguments: RecordingFormat.allCases) func writesWhatItHears(format: RecordingFormat) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = EQBarController.recordingURL(format: format, folder: folder)
    let recorder = try Recorder(url: url, format: format, sampleRate: 96_000)
    let x = stereo(sine(1000, frames: 96_000, amplitude: 0.4, rate: 96_000))
    for start in stride(from: 0, to: x.count, by: 512) {
      let n = min(512, x.count - start)
      x.withUnsafeBufferPointer { cs_ring_write(recorder.ring, $0.baseAddress! + start, Int32(n)) }
    }
    recorder.finish()
    recorder.finish()
    #expect(cs_ring_dropped(recorder.ring) == 0)
    let file = try AVAudioFile(forReading: url)
    #expect(abs(Double(file.length) / file.fileFormat.sampleRate - 1) < 0.06)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    let samples = UnsafeBufferPointer(start: buffer.floatChannelData![1], count: Int(buffer.frameLength)).map(Double.init)
    let middle = samples[samples.count / 4..<samples.count * 3 / 4]
    #expect(abs(rms(middle) - 0.4 / sqrt(2)) < 0.01)
  }

  @Test func reportsAFolderItCannotUse() {
    #expect(throws: (any Error).self) {
      _ = try Recorder(url: URL(fileURLWithPath: "/System/EQBar/x.m4a"), format: .aac, sampleRate: 48_000)
    }
  }
}

@Suite struct PluginHostTests {
  @Test func hostsAnAppleAudioUnitThroughTheRenderPath() throws {
    let catalog = PluginCatalog.effects()
    let lowPass = try #require(catalog.first { $0.subtype == kAudioUnitSubType_LowPassFilter && $0.manufacturer == kAudioUnitManufacturer_Apple })
    let plugin = try HostedPlugin.makeSynchronously(lowPass, maxFrames: 512)
    try plugin.prepare(sampleRate: rate)
    #expect(plugin.sampleRate == rate)

    let n = 512
    var inEnergy: Float = 0, outEnergy: Float = 0
    for block in 0..<20 {
      var left = (0..<n).map { 0.5 * Float(sin(2 * Double.pi * 15_000 * Double(block * n + $0) / rate)) }
      var right = left
      let before = level(left)
      left.withUnsafeMutableBufferPointer { l in
        right.withUnsafeMutableBufferPointer { r in
          #expect(plugin.render(left: l.baseAddress!, right: r.baseAddress!, frames: n, sampleTime: Double(block * n)) == noErr)
        }
      }
      if block >= 10 { inEnergy += before; outEnergy += level(left) }
    }
    // Apple's low-pass defaults to a 6.9 kHz cutoff, so a 15 kHz tone must come out much quieter.
    #expect(outEnergy < inEnergy * 0.5)
    #expect(outEnergy > 0)
  }
}
