import AppKit
import CSound
import CoreAudio
import Foundation

public enum EngineStatus: Equatable {
  case off
  case starting
  case running
  case permissionRequired
  case failed(String)
}

/// Owns the settings, the audio engines and everything around them. Main thread only.
///
/// UI code mutates settings through the methods here; each change is turned into an immutable
/// parameter snapshot for the audio thread, and settings are saved to disk shortly afterwards.
/// One engine serves the main output; apps routed to other devices get an engine per device.
public final class EQBarController {
  public static let didChange = Notification.Name("EQBarControllerDidChange")

  public internal(set) var settings: AppSettings
  public internal(set) var status: EngineStatus = .off { didSet { if status != oldValue { notify() } } }
  public internal(set) var outputDeviceID: AudioDeviceID?
  public internal(set) var outputDeviceUID = ""
  public internal(set) var outputDeviceName = ""
  public internal(set) var outputHasHardwareVolume = true
  public internal(set) var outputHasHardwareMute = false
  public internal(set) var loadedPlugins: [UUID: HostedPlugin] = [:]
  public internal(set) var pluginErrors: [UUID: String] = [:]
  public internal(set) var impulseError: String?
  public internal(set) var recorder: Recorder?
  /// The last thing worth telling the user that isn't tied to one control.
  public internal(set) var notice: String?
  public internal(set) var sleepEnds: Date?
  public internal(set) var asleep = false

  /// Changes whenever devices come, go or change, so views know when to list them again.
  public internal(set) var deviceRevision = 0

  /// Plays the untouched sound at matched loudness while true.
  public var comparing = false { didSet { if comparing != oldValue { publish(); notify() } } }
  /// Set while the spectrum view is on screen; the audio thread only feeds the analyzer then.
  public var analyzerActive = false { didSet { if analyzerActive != oldValue { publish() } } }
  var demo: Demo?
  public var sampleRate: Double { demo != nil ? 48_000 : context?.sampleRate ?? outputDeviceID.map(Devices.nominalSampleRate).flatMap { $0 > 0 ? $0 : nil } ?? 48_000 }
  public var analyzerRing: SampleRing? { demo?.ring ?? context?.analyzerRing }
  public var meters: CSMeters? { demo?.meters ?? context?.meters }

  /// One-line engine summary for EQBAR_DEBUG logging.
  public var debugSummary: String {
    var line = "status=\(status) device=\(outputDeviceName)"
    line += String(format: " volume=%.3f muted=%d", settings.volume, settings.muted ? 1 : 0)
    if let engine, let context {
      let m = context.meters
      line += String(format: " rate=%.0f apps=%d outputs=%d routes=%d cycles=%d in=%.3f out=%.3f/%.3f limit=%.1fdB lufs=%.1f/%.1f",
                     engine.sampleRate, engine.spec.apps.count, engine.devices.count, routes.count, context.cycles,
                     m.inputPeak, m.outputPeakLeft, m.outputPeakRight, m.reduction, m.inputLoudness, m.outputLoudness)
    }
    return line
  }

  let store: SettingsStore
  let engineQueue = DispatchQueue(label: "eqbar.engine", qos: .userInitiated)
  var engine: TapEngine?
  var routes: [String: TapEngine] = [:]
  var context: RenderContext? { engine?.context }
  var impulse: ImpulseResponse?
  var impulseKey = ""
  var sleepTimer: Timer?
  var sleepGain = 1.0
  let microphone = MicrophoneMute()
  var knownDevices: Set<String> = []
  private var buildToken = 0
  private var rebuildWork: DispatchWorkItem?
  private var saveWork: DispatchWorkItem?
  private var defaultDeviceListener: PropertyListener?
  private var deviceListListener: PropertyListener?
  private var rateListeners: [PropertyListener] = []
  private let rateMatcher: RateMatcher             // engine queue only
  private var processListener: PropertyListener?
  private var hardwareVolumeListener: PropertyListener?
  private var hardwareMuteListener: PropertyListener?
  private var listenedDevice: AudioDeviceID?
  /// Set when something large (a plugin, an impulse response) was dropped; its memory goes back to the OS once freed.
  var releaseMemoryAfterCollect = false
  private var wakeObserver: NSObjectProtocol?
  private var started = false

  public init(store: SettingsStore = SettingsStore()) {
    self.store = store
    settings = store.load()
    rateMatcher = RateMatcher(file: store.url.deletingLastPathComponent().appendingPathComponent("borrowed-rates.json"))
  }

  // MARK: - Lifecycle

  public func start() {
    started = true
    defaultDeviceListener = PropertyListener(AudioObject.system, .init(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] in
      self?.scheduleRebuild()
    }
    knownDevices = Set(Devices.outputDevices().map(\.uid))
    deviceListListener = PropertyListener(AudioObject.system, .init(kAudioHardwarePropertyDevices)) { [weak self] in
      self?.deviceListChanged()
    }
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
        if self?.asleep == true { self?.wake() }
        self?.scheduleRebuild(after: 1.5, force: true)
      }
    refreshDevice()
    loadPlugins()
    updateProcessListener()
    if settings.enabled {
      startWithPermission(force: true)
    } else {
      status = .off
      engineQueue.async { [rateMatcher] in rateMatcher.giveBack() }        // left over from a crash
    }
  }

  /// Synchronous teardown for app termination.
  public func shutdown() {
    rebuildWork?.cancel()
    saveWork?.cancel()
    stopRecording()
    microphone.restoreLevels()
    if started {
      capturePluginStates()
      saveWork?.cancel()
      store.save(settings)
    }
    let old = detachAll()
    engineQueue.sync { old.forEach { $0.stop() }; rateMatcher.giveBack() }
  }

  public func setEnabled(_ enabled: Bool) {
    guard settings.enabled != enabled else { return }
    settings.enabled = enabled
    wake()                                             // switching EQBar off and on always brings the sound back
    if !enabled {
      if settings.volume > 1 { settings.volume = 1 }   // boost can't apply while off
      comparing = false
      stopRecording()
    }
    scheduleSave()
    notify()
    if enabled { startWithPermission(force: true) } else { teardown(); status = .off }
  }

  /// Retry after the user grants the permission in System Settings.
  public func retryPermission() {
    if settings.enabled { startWithPermission(force: true) }
  }

  private func startWithPermission(force: Bool) {
    guard started else { return }
    switch CapturePermission.status {
    case .authorized:
      rebuildNow(force: force)
    case .denied:
      teardown()
      status = .permissionRequired
    case .unknown:
      status = .starting
      let asked = CapturePermission.request { [weak self] granted in
        DispatchQueue.main.async {
          guard let self, self.settings.enabled else { return }       // switched off while macOS was asking
          if granted {
            self.rebuildNow(force: true)
          } else {
            self.teardown()
            self.status = .permissionRequired
          }
        }
      }
      if !asked { rebuildNow(force: true) }
    }
  }

  private var forceNextRebuild = false

  /// Brings the engines in line with devices, apps and settings. Without `force`, engines whose
  /// layout is already right keep playing undisturbed.
  public func scheduleRebuild(after delay: TimeInterval = 0.25, force: Bool = false) {
    rebuildWork?.cancel()
    forceNextRebuild = forceNextRebuild || force
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.started, self.demo == nil else { return }
      let force = self.forceNextRebuild
      self.forceNextRebuild = false
      if self.settings.enabled {
        self.startWithPermission(force: force)
      } else {
        self.refreshDevice()
        self.notify()
      }
    }
    rebuildWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  func refreshDevice() {
    let previous = outputDeviceUID
    deviceRevision += 1
    outputDeviceID = Devices.defaultOutput()
    if let id = outputDeviceID {
      outputDeviceUID = Devices.uid(id) ?? ""
      outputDeviceName = Devices.name(id) ?? "Output"
      outputHasHardwareVolume = Devices.hasHardwareVolume(id)
      outputHasHardwareMute = Devices.hasHardwareMute(id)
    } else {
      outputDeviceUID = ""
      outputDeviceName = "No Output"
      outputHasHardwareVolume = false
      outputHasHardwareMute = false
    }
    // Follow the device's own volume and mute, whoever changes them (keys, Control Center, other apps).
    if outputDeviceID != listenedDevice {
      listenedDevice = outputDeviceID
      hardwareVolumeListener = nil
      hardwareMuteListener = nil
      if let id = outputDeviceID {
        if outputHasHardwareVolume {
          hardwareVolumeListener = PropertyListener(id, Devices.mainVolumeAddress) { [weak self] in self?.hardwareChanged() }
        }
        if outputHasHardwareMute {
          hardwareMuteListener = PropertyListener(id, Devices.muteAddress) { [weak self] in self?.hardwareChanged() }
        }
      }
    }
    if !previous.isEmpty, !outputDeviceUID.isEmpty, previous != outputDeviceUID { outputChanged() }
    volumeFollowsOutput()
    syncFromHardware()
  }

  /// A volume belongs to the output it was set for: 80% on earbuds would be a shock on the TV. Boost stays
  /// behind too. Outputs with a volume of their own report it themselves.
  func volumeFollowsOutput() {
    guard !outputDeviceUID.isEmpty, settings.volumeOutput != outputDeviceUID else { return }
    if !settings.volumeOutput.isEmpty {
      let remembered = outputHasHardwareVolume ? nil : settings.devices[outputDeviceUID]?.volume
      settings.volume = min(1, remembered ?? settings.volume)
    }
    settings.volumeOutput = outputDeviceUID
    rememberVolume(in: &settings)
    scheduleSave()
  }

  private func rememberVolume(in s: inout AppSettings) {
    guard demo == nil, !outputHasHardwareVolume, !outputDeviceUID.isEmpty else { return }
    s.devices[outputDeviceUID, default: DeviceSetting(name: outputDeviceName)].volume = min(1, s.volume)
  }

  /// Loads the sound profile that belongs to a newly selected output.
  private func outputChanged() {
    if let id = settings.devices[outputDeviceUID]?.profileID, let profile = settings.profiles.first(where: { $0.id == id }) {
      keepUnsavedSound(in: &settings)
      settings.sound = profile.sound
      settings.activeProfile = id
      scheduleSave()
    }
  }

  /// Mirrors the device's volume and mute into EQBar's single volume control.
  /// Boost (above 100%) survives as long as the device stays at its maximum.
  @discardableResult
  private func syncFromHardware() -> Bool {
    guard let id = outputDeviceID else { return false }
    var changed = false
    if outputHasHardwareVolume, let hardware = Devices.hardwareVolume(id) {
      let boosting = settings.volume > 1 && hardware >= 0.999
      if !boosting && abs(settings.volume - Double(hardware)) > 0.0005 {
        settings.volume = Double(hardware)
        changed = true
      }
    }
    if outputHasHardwareMute {
      let muted = Devices.isHardwareMuted(id)
      if muted != settings.muted {
        settings.muted = muted
        changed = true
      }
    }
    if changed {
      publish()
      scheduleSave()
      notify()
    }
    return changed
  }

  /// Someone used the volume keys, Control Center or the device itself: they want to hear something.
  private func hardwareChanged() {
    if syncFromHardware(), asleep, !settings.muted, settings.volume > 0 { wake() }
  }

  @discardableResult
  private func detachAll() -> [TapEngine] {
    let old = [engine].compactMap { $0 } + routes.values
    engine = nil
    routes = [:]
    rateListeners = []
    return old
  }

  private func teardown() {
    rebuildWork?.cancel()
    buildToken += 1
    let old = detachAll()
    // Always give the rates back: an engine that's still being built has already changed them.
    engineQueue.async { [rateMatcher] in old.forEach { $0.stop() }; rateMatcher.giveBack() }
  }

  /// The engines that should be running: the main one first.
  func wantedSpecs() -> [EngineSpec] {
    guard !outputDeviceUID.isEmpty else { return [] }
    var main = EngineSpec(deviceUID: outputDeviceUID)
    main.keepAwake = settings.keepAwake
    main.alsoPlayOn = settings.alsoPlayOn.filter { $0 != outputDeviceUID && Devices.id(uid: $0) != nil }
    var routed: [String: EngineSpec] = [:]
    let custom = settings.apps.filter { !$0.value.isDefault }
    if !custom.isEmpty {
      let running = AudioProcesses.apps()
      for key in custom.keys.sorted() {
        guard let app = running.first(where: { $0.key == key }), !app.processObjects.isEmpty, let setting = custom[key] else { continue }
        let tap = AppTap(key: key, processes: app.processObjects.sorted())
        if setting.ignored {
          main.excluded += tap.processes
        } else if let uid = setting.outputUID, uid != outputDeviceUID, Devices.id(uid: uid) != nil {
          main.excluded += tap.processes
          routed[uid, default: { var s = EngineSpec(deviceUID: uid); s.everythingElse = false; return s }()].apps.append(tap)
        } else {
          main.apps.append(tap)
        }
      }
      main.excluded.sort()
    }
    return [main] + routed.keys.sorted().map { routed[$0]! }
  }

  private func rebuildNow(force: Bool) {
    rebuildWork?.cancel()
    refreshDevice()
    let specs = wantedSpecs()
    guard let mainSpec = specs.first else {
      teardown()
      status = .failed("No output device")
      return
    }
    // Keep engines that already do the right thing.
    var stale: [TapEngine] = [], missing: [EngineSpec] = []
    if let engine, force || engine.spec != mainSpec { stale.append(engine); self.engine = nil }
    if engine == nil { missing.append(mainSpec) }
    let routedSpecs = Dictionary(uniqueKeysWithValues: specs.dropFirst().map { ($0.deviceUID, $0) })
    for (uid, route) in routes where force || route.spec != routedSpecs[uid] { stale.append(route); routes[uid] = nil }
    missing += routedSpecs.values.filter { routes[$0.deviceUID] == nil }
    let playing = mainSpec.alsoPlayOn.isEmpty ? [] : Set([mainSpec.deviceUID] + mainSpec.alsoPlayOn)
    guard !stale.isEmpty || !missing.isEmpty else {
      publish()
      if status != .starting { status = .running }       // or its start reports by itself in a moment
      notify()
      engineQueue.async { [rateMatcher] in rateMatcher.giveBack(except: playing) }      // a device may have come back
      return
    }
    buildToken += 1
    let token = buildToken
    if engine == nil { status = .starting }
    notify()
    // Core Audio setup takes a few tens of milliseconds; keep it off the main thread.
    engineQueue.async { [weak self, rateMatcher] in
      stale.forEach { $0.stop() }
      rateMatcher.giveBack(except: playing)
      let results = missing.map { spec in
        (spec, Result { try TapEngine(spec: spec, joining: rateMatcher.match(main: spec.deviceUID, extras: spec.alsoPlayOn)) })
      }
      DispatchQueue.main.async {
        guard let self, token == self.buildToken else {
          for case (_, .success(let engine)) in results { engine.stop() }
          return
        }
        for (spec, result) in results { self.attach(result, spec: spec, isMain: spec.everythingElse) }
        self.listenToRates()
        self.notify()
      }
    }
  }

  private func attach(_ result: Result<TapEngine, Error>, spec: EngineSpec, isMain: Bool) {
    switch result {
    case .failure(let error):
      if isMain { status = .failed(String(describing: error)) }
      else { notice = "Couldn't play on \(settings.devices[spec.deviceUID]?.name ?? "the other output"): \(error)" }
    case .success(let engine):
      if isMain {
        self.engine = engine
        if let left = spec.alsoPlayOn.first(where: { uid in !engine.devices.contains { $0.uid == uid } }) {
          notice = "\(settings.devices[left]?.name ?? "One output") can't play along with \(outputDeviceName)."
        }
        preparePlugins()
        refreshImpulse()
        if let recorder, recorder.sampleRate != engine.sampleRate { stopRecording() }
      } else {
        routes[spec.deviceUID] = engine
      }
      publish()                                          // the right sound from the very first sample
      engineQueue.async { [weak self] in
        let outcome = Result { try engine.start() }
        DispatchQueue.main.async {
          // Another route may have been rebuilt meanwhile; what counts is whether this engine is still in use.
          guard let self, (isMain ? self.engine : self.routes[spec.deviceUID]) === engine else { return }
          switch outcome {
          case .success: if isMain { self.status = .running }
          case .failure(let error):
            if isMain { self.engine = nil; self.status = .failed(String(describing: error)) } else { self.routes[spec.deviceUID] = nil }
          }
        }
      }
    }
  }

  private func listenToRates() {
    let engines: [TapEngine] = [engine].compactMap { $0 } + routes.values
    rateListeners = engines.flatMap { engine -> [PropertyListener] in
      let rate = engine.sampleRate
      return engine.devices.map { device in
        let check: () -> Void = { [weak self] in
          if Devices.nominalSampleRate(device.id) != rate { self?.scheduleRebuild(force: true) }
        }
        check()        // it may have changed while the engine was being built
        return PropertyListener(device.id, .init(kAudioDevicePropertyNominalSampleRate), handler: check)
      }
    }
  }

  // MARK: - Parameters → audio thread

  public static func volumeGain(_ v: Double) -> Double {
    if v <= 0 { return 0 }
    if v <= 1 { return v * v }
    return pow(10, min(v - 1, 1) * 12 / 20)          // boost: up to +12 dB
  }

  /// The part of the volume EQBar applies itself. When the device has its own volume, 0–100% is the
  /// device's system volume and EQBar only adds the boost above it.
  public static func softwareGain(volume: Double, deviceHasVolume: Bool) -> Double {
    if deviceHasVolume { return volume > 1 ? volumeGain(volume) : 1 }
    return volumeGain(volume)
  }

  /// Sets EQBar's volume: 0–1 is the device's system volume (when it has one), above 1 is boost.
  public func setVolume(_ value: Double) {
    // Boost needs the engine; while EQBar is off the control is plain system volume.
    let volume = min(settings.enabled ? 2 : 1, max(0, value))
    if demo == nil, outputHasHardwareVolume, let id = outputDeviceID {
      Devices.setHardwareVolume(id, Float(min(volume, 1)))
      if volume > 0 && outputHasHardwareMute && settings.muted { Devices.setHardwareMute(id, false) }
    }
    if asleep { wake() }
    update { s in
      s.volume = volume
      if volume > 0 { s.muted = false }
      rememberVolume(in: &s)
    }
  }

  public func setMuted(_ muted: Bool) {
    if demo == nil, outputHasHardwareMute, let id = outputDeviceID { Devices.setHardwareMute(id, muted) }
    if asleep, !muted { wake() }
    update { $0.muted = muted }
  }

  static func appGain(_ app: AppSetting) -> Double {
    if app.muted { return 0 }
    let v = app.volume
    return v <= 1 ? v * v : pow(10, min(v - 1, 0.5) * 12 / 20)   // up to +6 dB
  }

  /// Playback level below maximum in dB, for the low-volume correction.
  public var volumeDB: Double {
    if demo != nil { return -20 }
    if outputHasHardwareVolume, let id = outputDeviceID { return Devices.hardwareAttenuation(id) ?? 0 }
    return max(-60, 20 * log10(max(1e-3, Self.volumeGain(min(1, settings.volume)))))
  }

  func situation(rate: Double) -> SoundDesign.Situation {
    var s = SoundDesign.Situation(sampleRate: rate)
    s.volumeDB = settings.sound.level.lowVolume ? volumeDB : 0
    s.boost = settings.volume > 1 ? Self.volumeGain(settings.volume) : 1
    s.limiter = settings.limiter
    s.original = comparing
    return s
  }

  private func strip(for key: String) -> ParamSnapshot.Strip {
    let app = settings.apps[key] ?? AppSetting()
    let bands = app.hasEQ ? zip(GraphicEQ.frequencies, app.eq).map { EQBand(type: .peak, frequency: $0, gain: $1, q: GraphicEQ.q) } : []
    // An app's boosts are paid for up front, so ten bands can't push the mix into the limiter.
    let headroom = app.hasEQ ? pow(10, -max(0, EQMath.peakGain(bands, sampleRate: 48_000)) / 20) : 1
    return .init(gain: Self.appGain(app) * headroom, eq: bands, priority: app.priority)
  }

  public func publish() {
    publishMain()
    for (uid, route) in routes { publishRoute(route, uid: uid) }

    // Release replaced snapshots once the grace period has passed, even if nothing publishes again.
    let contexts = [context].compactMap { $0 } + routes.values.map(\.context)
    guard !contexts.isEmpty else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
      contexts.forEach { $0.mailbox.collect() }
      if let self, self.releaseMemoryAfterCollect {
        self.releaseMemoryAfterCollect = false
        malloc_zone_pressure_relief(nil, 0)
      }
    }
  }

  private func publishMain() {
    guard let engine, let context else { return }
    let s = settings, rate = context.sampleRate
    let plugins = s.plugins.filter { !$0.bypassed }.compactMap { setting -> HostedPlugin? in
      guard let plugin = loadedPlugins[setting.id], plugin.sampleRate == rate else { return nil }
      return plugin
    }
    let activeImpulse = s.sound.impulse.enabled && impulse?.sampleRate == rate ? impulse : nil

    // Devices that play along are held back or forward so everything lands together.
    let slowest = engine.devices.map(\.latency).max() ?? 0
    let silent = s.muted || asleep
    let outputs = engine.devices.enumerated().map { index, device -> ParamSnapshot.Output in
      let own = s.devices[device.uid] ?? DeviceSetting()
      var gain = silent ? 0 : sleepGain
      if index == 0 {
        gain *= Self.softwareGain(volume: min(1, s.volume), deviceHasVolume: outputHasHardwareVolume)
      } else {
        gain *= Self.volumeGain(min(1, s.volume)) * pow(10, own.trim / 20)
      }
      return .init(left: gain * (s.balance > 0 ? 1 - s.balance : 1), right: gain * (s.balance < 0 ? 1 + s.balance : 1),
                   swap: s.swapChannels,
                   delay: slowest - device.latency + Int(own.delay / 1000 * rate))
    }
    let tail = plugins.isEmpty ? SoundDesign.tail(s.sound) + (activeImpulse.map { $0.seconds + 0.1 } ?? 0) : 12

    context.mailbox.publish(ParamSnapshot(
      params: SoundDesign.parameters(s.sound, situation(rate: rate)),
      strips: [.init()] + engine.spec.apps.map { strip(for: $0.key) },
      outputs: outputs,
      duckingGain: pow(10, -s.duckingDepth / 20),
      plugins: plugins, impulse: activeImpulse, recorder: recorder,
      analyzer: analyzerActive, awake: s.keepAwake, silenceFrames: Int(rate * tail), sampleRate: rate))
  }

  /// Routed apps keep their own equalizer and volume. The main sound was tuned for another device, so
  /// it isn't applied here unless this device has a profile of its own.
  private func publishRoute(_ route: TapEngine, uid: String) {
    let rate = route.sampleRate, own = settings.devices[uid] ?? DeviceSetting()
    let sound = settings.profiles.first { $0.id == own.profileID }?.sound ?? SoundSettings()
    var situation = SoundDesign.Situation(sampleRate: rate)
    situation.limiter = settings.limiter
    let gain = asleep ? 0 : sleepGain
    route.context.mailbox.publish(ParamSnapshot(
      params: SoundDesign.parameters(sound, situation), strips: route.spec.apps.map { strip(for: $0.key) },
      outputs: route.devices.map { _ in .init(left: gain, right: gain, delay: Int(own.delay / 1000 * rate)) },
      silenceFrames: Int(rate * SoundDesign.tail(sound)), sampleRate: rate))
  }

  public func update(_ body: (inout AppSettings) -> Void) {
    var changed = settings          // a copy, so `body` may read the controller while it works
    body(&changed)
    settings = changed
    publish()
    scheduleSave()
    notify()
  }

  /// Changes made by hand mark the EQ as "Custom" rather than the last preset.
  public func updateEQ(_ body: (inout EQSettings) -> Void) {
    update { s in
      body(&s.sound.eq)
      s.sound.eq.presetName = "Custom"
    }
  }

  // MARK: - Volume keys

  public enum VolumeKey: Equatable {
    case up(fine: Bool)
    case down(fine: Bool)
    case mute
  }

  /// What to show after EQBar handled a volume key.
  public struct VolumeIndicator: Equatable {
    public let volume: Double            // EQBar volume, 0–2 (above 1 is boost)
    public let muted: Bool
    public let deviceHasVolume: Bool     // true: the indicator is about boost on top of the device's volume

    public init(volume: Double, muted: Bool, deviceHasVolume: Bool) {
      self.volume = volume
      self.muted = muted
      self.deviceHasVolume = deviceHasVolume
    }
  }

  /// Decides whether EQBar takes a volume key, and the resulting EQBar volume.
  /// Returns nil to let macOS handle it normally.
  ///
  /// - Outputs with their own volume: macOS keeps control of the hardware volume. Once that is at
  ///   maximum, Volume Up continues into EQBar's range (up to +12 dB boost); Volume Down comes back
  ///   out of the boost first, then hands control back to macOS. Mute stays with macOS.
  /// - Outputs without volume (HDMI, DisplayPort): the keys drive EQBar's volume and mute.
  public static func resolveVolumeKey(_ key: VolumeKey, volume: Double, muted: Bool,
                                      hardwareVolume: Float?, hardwareMuted: Bool) -> (volume: Double, muted: Bool)? {
    func step(_ value: Double, up: Bool, fine: Bool, floor: Double) -> Double {
      let size = fine ? 1.0 / 64 : 1.0 / 16
      let next = ((value + (up ? size : -size)) / size).rounded() * size
      return min(2, max(floor, next))
    }
    if let hardwareVolume {
      switch key {
      case .up(let fine):
        guard !hardwareMuted, hardwareVolume >= 0.999 else { return nil }
        return (step(volume, up: true, fine: fine, floor: 0), false)
      case .down(let fine):
        guard volume > 1 else { return nil }
        return (step(volume, up: false, fine: fine, floor: 1), false)
      case .mute:
        return nil
      }
    }
    switch key {
    case .up(let fine): return (step(volume, up: true, fine: fine, floor: 0), false)
    case .down(let fine): return (step(volume, up: false, fine: fine, floor: 0), false)
    case .mute: return (volume, !muted)
    }
  }

  /// Called for every volume key press while volume keys are enabled.
  public func handleVolumeKey(_ key: VolumeKey) -> VolumeIndicator? {
    guard settings.enabled, settings.volumeKeys, status == .running, let id = outputDeviceID else { return nil }
    let hardware = Devices.hardwareVolume(id)
    let hardwareMuted = hardware != nil && Devices.isHardwareMuted(id)
    guard let result = Self.resolveVolumeKey(key, volume: settings.volume, muted: settings.muted,
                                             hardwareVolume: hardware, hardwareMuted: hardwareMuted) else { return nil }
    if result.volume != settings.volume { setVolume(result.volume) }
    if result.muted != settings.muted { setMuted(result.muted) }
    return VolumeIndicator(volume: result.volume, muted: result.muted, deviceHasVolume: hardware != nil)
  }

  /// Asks open UI to re-read state, e.g. after a permission changed in System Settings.
  public func refreshObservers() { notify() }

  public func markAccessibilityPrompted() {
    guard !settings.accessibilityPrompted else { return }
    settings.accessibilityPrompted = true
    scheduleSave()
  }

  // MARK: - Process list

  /// Only watched while some app has settings of its own: new helper processes need to join its tap.
  func updateProcessListener() {
    guard settings.apps.contains(where: { !$0.value.isDefault }) else {
      processListener = nil
      return
    }
    guard processListener == nil else { return }
    processListener = PropertyListener(AudioObject.system, .init(kAudioHardwarePropertyProcessObjectList)) { [weak self] in
      guard let self, self.settings.enabled, self.engine != nil else { return }
      if self.wantedSpecs() != self.runningSpecs { self.scheduleRebuild(after: 0.5) }
    }
  }

  var runningSpecs: [EngineSpec] { [engine?.spec].compactMap { $0 } + routes.keys.sorted().map { routes[$0]!.spec } }

  // MARK: - Persistence & notifications

  func scheduleSave() {
    saveWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.store.save(self.settings)
    }
    saveWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
  }

  func notify() {
    NotificationCenter.default.post(name: Self.didChange, object: self)
  }
}
