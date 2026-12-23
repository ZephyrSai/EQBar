import CAtomics
import CSound
import Foundation

/// Immutable bundle of everything the audio thread needs for one configuration.
/// Built on the main thread, handed over through `SnapshotMailbox`.
final class ParamSnapshot {
  var generation: Int64 = 0

  let params: UnsafeMutablePointer<CSParams>
  let strips: UnsafeMutablePointer<CSStripParams>
  let stripCount: Int
  let outputs: UnsafeMutablePointer<CSOutputParams>
  let outputCount: Int
  let duckingGain: Double
  let plugins: ContiguousArray<HostedPlugin>
  let impulse: ImpulseResponse?
  let recorder: Recorder?
  let analyzer: Bool
  let awake: Bool
  /// After this many frames of digital silence the effect tails have died out and processing is skipped.
  let silenceFrames: Int
  /// Plugins and impulse responses can't glide, so changing them needs a short dip in level.
  let structure: Int

  struct Strip {
    var gain = 1.0
    var eq: [EQBand] = []
    var priority = false
  }

  struct Output {
    var left = 1.0, right = 1.0     // gains
    var swap = false
    var delay = 0                   // frames
  }

  /// Takes ownership of `params`.
  init(params: UnsafeMutablePointer<CSParams>? = nil, strips: [Strip] = [Strip()], outputs: [Output] = [Output()],
       duckingGain: Double = 1, plugins: [HostedPlugin] = [], impulse: ImpulseResponse? = nil, recorder: Recorder? = nil,
       analyzer: Bool = false, awake: Bool = false, silenceFrames: Int = 12_000, sampleRate: Double = 48_000) {
    self.params = params ?? cs_params_create()
    stripCount = strips.count
    self.strips = .allocate(capacity: max(1, strips.count))
    for (i, strip) in strips.enumerated() {
      var p = CSStripParams()
      p.gain = strip.gain
      p.priority = strip.priority
      for band in strip.eq {
        let c = SoundDesign.coefficients(band, sampleRate)
        cs_strip_add(&p, c, c)
      }
      (self.strips + i).initialize(to: p)
    }
    outputCount = outputs.count
    self.outputs = .allocate(capacity: max(1, outputs.count))
    for (i, o) in outputs.enumerated() {
      let toLeft = CSFrame(o.left, 0), toRight = CSFrame(0, o.right)
      (self.outputs + i).initialize(to: CSOutputParams(fromLeft: o.swap ? toRight : toLeft, fromRight: o.swap ? toLeft : toRight,
                                                       delay: Int32(o.delay)))
    }
    self.duckingGain = duckingGain
    self.plugins = ContiguousArray(plugins)
    self.impulse = impulse
    self.recorder = recorder
    self.analyzer = analyzer
    self.awake = awake
    self.silenceFrames = silenceFrames + (outputs.map(\.delay).max() ?? 0)      // what's still in the delay has to come out
    var hasher = Hasher()
    for plugin in plugins { hasher.combine(ObjectIdentifier(plugin)) }
    if let impulse { hasher.combine(ObjectIdentifier(impulse)) }
    structure = hasher.finalize()
  }

  deinit {
    cs_params_free(params)
    strips.deallocate()
    outputs.deallocate()
  }
}

/// Lock-free single-slot handoff (RCU style).
///
/// The main thread publishes a new snapshot by atomically swapping the slot. The audio thread announces
/// which snapshot it is holding before using it; it may hold on to an old one for a few blocks while it
/// fades out. A replaced snapshot is freed on the main thread once the audio thread has moved past it, or
/// once it has been out of the slot for a second without being the one held (the I/O thread stops when
/// nothing plays, so it can't be relied on to say so). Nothing is ever freed on the audio thread.
final class SnapshotMailbox {
  private let slot: UnsafeMutablePointer<UnsafeMutableRawPointer?>
  private let holding: UnsafeMutablePointer<Int64>
  private var retired: [(snapshot: ParamSnapshot, at: UInt64)] = []
  private var generation: Int64 = 0
  private let gracePeriod: UInt64 = 1_000_000_000

  init() {
    slot = .allocate(capacity: 1)
    slot.initialize(to: nil)
    holding = .allocate(capacity: 1)
    holding.initialize(to: 0)
  }

  deinit {
    if let p = slot.pointee { Unmanaged<ParamSnapshot>.fromOpaque(p).release() }
    slot.deallocate()
    holding.deallocate()
  }

  /// Publishing thread only (main).
  func publish(_ snapshot: ParamSnapshot) {
    generation += 1
    snapshot.generation = generation
    let fresh = Unmanaged.passRetained(snapshot).toOpaque()
    if let old = eqb_exchange_ptr(slot, fresh) {
      retired.append((Unmanaged<ParamSnapshot>.fromOpaque(old).takeRetainedValue(), DispatchTime.now().uptimeNanoseconds))
    }
    collect()
  }

  /// Frees snapshots the audio thread can no longer be using.
  func collect() {
    guard !retired.isEmpty else { return }
    let held = eqb_load_i64(holding), now = DispatchTime.now().uptimeNanoseconds
    retired.removeAll { $0.snapshot.generation < held || ($0.snapshot.generation != held && now - $0.at > gracePeriod) }
  }

  var pendingCount: Int { retired.count }

  /// Audio thread: the newest snapshot, without promising to use it.
  @inline(__always)
  func newest() -> Unmanaged<ParamSnapshot>? {
    eqb_load_ptr(slot).map { Unmanaged<ParamSnapshot>.fromOpaque($0) }
  }

  /// Audio thread: from now on `snapshot` is the one in use; older ones may go.
  @inline(__always)
  func hold(_ snapshot: Unmanaged<ParamSnapshot>) {
    eqb_store_i64(holding, snapshot._withUnsafeGuaranteedRef { $0.generation })
  }
}
