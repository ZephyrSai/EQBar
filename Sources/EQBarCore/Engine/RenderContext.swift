import CSound
import CoreAudio
import Foundation

/// Where a pair of channels sits in a Core Audio buffer list.
struct ChannelPair: Equatable {
  var leftBuffer: Int
  var leftChannel: Int
  var rightBuffer: Int
  var rightChannel: Int

  var isMono: Bool { leftBuffer == rightBuffer && leftChannel == rightChannel }
}

/// Everything that runs on the real-time I/O thread. No allocation, no locks, no Objective-C messaging
/// in the steady state (hosted plugins may do their own internal work).
public final class RenderContext {
  public let sampleRate: Double
  let maxFrames: Int
  let taps: [ChannelPair]
  let outputs: [ChannelPair]
  let mailbox = SnapshotMailbox()
  public let analyzerRing = SampleRing()

  private let chain: OpaquePointer
  private let strips: UnsafeMutablePointer<OpaquePointer>
  private let writers: UnsafeMutablePointer<OpaquePointer>
  private let mix: UnsafeMutablePointer<CSFrame>
  private let dry: UnsafeMutablePointer<CSFrame>
  private let left: UnsafeMutablePointer<Float>
  private let right: UnsafeMutablePointer<Float>
  private var ducker = CSDucker(gain: 1, hold: 0)
  private var held: Unmanaged<ParamSnapshot>?
  private var dip = 1.0                       // level during a switch of plugins or impulse response
  private let dipStep: Double
  private var sampleTime = 0.0
  private var silentFrames = 0
  private var idle = false
  private var noiseSeed: UInt32 = 0x9E37_79B9
  private var lastCycle: UInt64 = 0
  private let longPause: UInt64               // host ticks

  /// Counts I/O cycles; a plain racy read from the main thread is fine for logging.
  public private(set) var cycles = 0

  public var meters: CSMeters { cs_chain_meters(chain) }
  public var latency: Int { Int(cs_chain_latency(chain)) }

  init(sampleRate: Double, maxFrames: Int, taps: [ChannelPair], outputs: [ChannelPair]) {
    self.sampleRate = sampleRate
    self.maxFrames = maxFrames
    self.taps = taps
    self.outputs = outputs
    chain = cs_chain_create(sampleRate)
    strips = .allocate(capacity: max(1, taps.count))
    for i in taps.indices { (strips + i).initialize(to: cs_strip_create(sampleRate)) }
    writers = .allocate(capacity: max(1, outputs.count))
    for i in outputs.indices { (writers + i).initialize(to: cs_output_create(sampleRate, 0.6)) }
    mix = .allocate(capacity: maxFrames)
    mix.initialize(repeating: .zero, count: maxFrames)
    dry = .allocate(capacity: maxFrames)
    dry.initialize(repeating: .zero, count: maxFrames)
    left = .allocate(capacity: maxFrames)
    left.initialize(repeating: 0, count: maxFrames)
    right = .allocate(capacity: maxFrames)
    right.initialize(repeating: 0, count: maxFrames)
    dipStep = 1 / (0.015 * sampleRate)
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    longPause = 400_000_000 * UInt64(timebase.denom) / UInt64(max(1, timebase.numer))
    // Pass-through until the controller publishes the real configuration.
    mailbox.publish(ParamSnapshot(strips: taps.map { _ in .init() }, outputs: outputs.map { _ in .init() }))
  }

  deinit {
    for i in taps.indices { cs_strip_free(strips[i]) }
    for i in outputs.indices { cs_output_free(writers[i]) }
    cs_chain_free(chain)
    strips.deallocate()
    writers.deallocate()
    mix.deallocate()
    dry.deallocate()
    left.deallocate()
    right.deallocate()
  }

  /// I/O thread entry point.
  func render(input: UnsafePointer<AudioBufferList>, output outputList: UnsafeMutablePointer<AudioBufferList>) {
    let outs = UnsafeMutableAudioBufferListPointer(outputList)
    for buffer in outs { if let d = buffer.mData { memset(d, 0, Int(buffer.mDataByteSize)) } }
    guard let first = outputs.first, first.leftBuffer < outs.count else { return }
    let channels = max(1, Int(outs[first.leftBuffer].mNumberChannels))
    let total = Int(outs[first.leftBuffer].mDataByteSize) / (channels * MemoryLayout<Float>.size)
    guard total > 0 else { return }
    let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))

    let saved = cs_fast_math_begin()
    cycles &+= 1
    // I/O stops while nothing plays. Don't let the end of the last sound echo into the next one.
    let now = mach_absolute_time()
    if lastCycle != 0, now &- lastCycle > longPause { forgetTheLastSound() }
    lastCycle = now
    var offset = 0
    while offset < total {
      let n = min(maxFrames, total - offset)
      guard let snapshot = chooseSnapshot() else { break }
      snapshot._withUnsafeGuaranteedRef { process($0, inputs: inputs, outputs: outs, offset: offset, frames: n) }
      offset += n
    }
    cs_fast_math_end(saved)
  }

  func forgetTheLastSound() {
    cs_chain_reset(chain)
    for i in outputs.indices { cs_output_reset(writers[i]) }
    held?._withUnsafeGuaranteedRef { if let impulse = $0.impulse { cs_convolver_reset(impulse.convolver) } }
  }

  /// The snapshot to use for the next block: the newest one, unless the level has to dip to zero first.
  @inline(__always)
  private func chooseSnapshot() -> Unmanaged<ParamSnapshot>? {
    guard let newest = mailbox.newest() else { return nil }
    guard let held else {
      mailbox.hold(newest)
      self.held = newest
      return newest
    }
    if newest.toOpaque() == held.toOpaque() { return held }
    let same = newest._withUnsafeGuaranteedRef { $0.structure } == held._withUnsafeGuaranteedRef { $0.structure }
    if same || dip <= 0 || idle {
      mailbox.hold(newest)
      self.held = newest
      return newest
    }
    return held
  }

  /// True while the held snapshot is on its way out.
  private var leaving: Bool {
    guard let held, let newest = mailbox.newest(), newest.toOpaque() != held.toOpaque() else { return false }
    return newest._withUnsafeGuaranteedRef { $0.structure } != held._withUnsafeGuaranteedRef { $0.structure }
  }

  @inline(__always)
  private func process(_ snap: ParamSnapshot, inputs: UnsafeMutableAudioBufferListPointer,
                       outputs outs: UnsafeMutableAudioBufferListPointer, offset: Int, frames n: Int) {
    let count = Int32(n)
    cs_clear(mix, count)

    // 1. Apps: each tap through its own equalizer and volume into the mix.
    var speaking = false
    for i in 0..<min(taps.count, snap.stripCount) {
      let pair = taps[i]
      guard let l = pointer(inputs, pair.leftBuffer, pair.leftChannel, offset, n),
            let r = pointer(inputs, pair.rightBuffer, pair.rightChannel, offset, n) else { continue }
      let peak = cs_strip_mix(strips[i], snap.strips + i, l.data, Int32(l.stride), r.data, Int32(r.stride), ducker.gain, mix, count)
      if snap.strips[i].priority && peak > 0.004 { speaking = true }     // about -48 dBFS
    }
    _ = cs_ducker_advance(&ducker, speaking, snap.duckingGain, Double(n) / sampleRate)

    // 2. Apps often keep a stream open while sending zeros (paused video, idle web audio); once every
    //    tail has decayed there is nothing to compute.
    let peak = cs_peak_and_clean(mix, count)
    if peak == 0 {
      silentFrames += n
      if silentFrames > snap.silenceFrames {
        if !idle {
          idle = true
          cs_chain_reset(chain)
          dip = 1
        }
        sampleTime += Double(n)
        if let recorder = snap.recorder { cs_ring_write(recorder.ring, mix, count) }
        if snap.awake {
          cs_add_awake_noise(mix, count, &noiseSeed)
          write(snap, outs, offset: offset, frames: n)
        }
        return   // output buffers are already zeroed
      }
    } else {
      silentFrames = 0
      idle = false
    }
    dry.update(from: mix, count: n)

    // Fade both what goes into plugins and the convolver and what comes out: a new convolver answers
    // a little later, so a fade at its output alone would still let the sound jump in.
    let dipping = leaving || dip < 1, dipStart = dip, step = leaving ? -dipStep : dipStep
    if dipping { fade(from: dipStart, step: step, frames: n) }

    // 3. Third-party Audio Units, then the impulse response.
    if !snap.plugins.isEmpty {
      cs_split(mix, left, right, count)
      for plugin in snap.plugins { plugin.render(left: left, right: right, frames: n, sampleTime: sampleTime) }
      cs_join(left, right, mix, count)
      _ = cs_peak_and_clean(mix, count)
    }
    if let impulse = snap.impulse { cs_convolver_process(impulse.convolver, mix, count) }
    if dipping { dip = fade(from: dipStart, step: step, frames: n) }

    // 4. The chain: tone, space, levels, limiter.
    cs_chain_process(chain, snap.params, mix, dry, count)

    // 5. Listeners, then the devices.
    if snap.analyzer { analyzerRing.write(mix, frames: n) }
    if let recorder = snap.recorder { cs_ring_write(recorder.ring, mix, count) }
    write(snap, outs, offset: offset, frames: n)
    sampleTime += Double(n)
  }

  @discardableResult
  private func fade(from start: Double, step: Double, frames n: Int) -> Double {
    var gain = start
    for i in 0..<n {
      gain = min(1, max(0, gain + step))
      mix[i] *= gain
    }
    return gain
  }

  @inline(__always)
  private func pointer(_ list: UnsafeMutableAudioBufferListPointer, _ buffer: Int, _ channel: Int, _ offset: Int,
                       _ frames: Int) -> (data: UnsafeMutablePointer<Float>, stride: Int)? {
    guard buffer < list.count, let data = list[buffer].mData else { return nil }
    let stride = max(1, Int(list[buffer].mNumberChannels))
    guard channel < stride, Int(list[buffer].mDataByteSize) >= (offset + frames) * stride * MemoryLayout<Float>.size else { return nil }
    return (data.assumingMemoryBound(to: Float.self) + offset * stride + channel, stride)
  }

  @inline(__always)
  private func write(_ snap: ParamSnapshot, _ outs: UnsafeMutableAudioBufferListPointer, offset: Int, frames n: Int) {
    for i in 0..<min(outputs.count, snap.outputCount) {
      let pair = outputs[i]
      guard let l = pointer(outs, pair.leftBuffer, pair.leftChannel, offset, n) else { continue }
      let r = pair.isMono ? nil : pointer(outs, pair.rightBuffer, pair.rightChannel, offset, n)
      cs_output_write(writers[i], snap.outputs + i, mix, l.data, Int32(l.stride), r?.data, Int32(r?.stride ?? 1), Int32(n))
    }
  }
}
