import AppKit
import CoreAudio
import Foundation

// Outputs, the microphone, apps, recording, the sleep timer.

extension EQBarController {
  // MARK: - Outputs

  public func outputDevices() -> [OutputDevice] { demo?.devices ?? Devices.outputDevices() }

  /// Switches the system output; the default-device listener rebuilds the engine.
  public func selectOutput(_ id: AudioDeviceID) { Devices.setDefaultOutput(id) }

  public func nextOutput() {
    let devices = outputDevices().sorted { $0.name < $1.name }
    guard devices.count > 1 else { return }
    let index = devices.firstIndex { $0.id == outputDeviceID } ?? -1
    selectOutput(devices[(index + 1) % devices.count].id)
  }

  public func outputFormats() -> (current: DeviceFormat?, available: [DeviceFormat]) {
    if let demo { return (demo.formats[1], demo.formats) }
    guard let id = outputDeviceID else { return (nil, []) }
    return Devices.outputFormats(id)
  }

  /// Sets the output device's sample rate / bit depth. The sample-rate listener rebuilds the engine.
  public func setOutputFormat(_ format: DeviceFormat) throws {
    guard let id = outputDeviceID else { return }
    defer { notify() }
    try Devices.setOutputFormat(format, device: id)
  }

  public func deviceSetting(_ uid: String) -> DeviceSetting { settings.devices[uid] ?? DeviceSetting() }

  public func updateDevice(uid: String, name: String, _ body: (inout DeviceSetting) -> Void) {
    update { s in
      var setting = s.devices[uid] ?? DeviceSetting()
      setting.name = name
      body(&setting)
      s.devices[uid] = setting.isDefault ? nil : setting
    }
  }

  public func setAlsoPlay(on uid: String, _ on: Bool) {
    update { s in
      s.alsoPlayOn.removeAll { $0 == uid }
      if on { s.alsoPlayOn.append(uid) }
    }
    scheduleRebuild(after: 0.1)
  }

  public func setKeepAwake(_ on: Bool) {
    update { $0.keepAwake = on }
    scheduleRebuild(after: 0.1)
  }

  /// Which of the devices that just appeared to switch to.
  static func deviceToSwitchTo(before: Set<String>, now: [String], settings: [String: DeviceSetting]) -> String? {
    now.first { !before.contains($0) && settings[$0]?.autoSwitch == true }
  }

  func deviceListChanged() {
    let devices = outputDevices(), uids = devices.map(\.uid), before = knownDevices
    guard Set(uids) != before else { return }
    deviceRevision += 1
    knownDevices = Set(uids)
    if let uid = Self.deviceToSwitchTo(before: before, now: uids, settings: settings.devices), uid != outputDeviceUID,
       let device = devices.first(where: { $0.uid == uid }) {
      selectOutput(device.id)
    }
    // Routed apps and devices playing along follow their device when it comes or goes.
    scheduleRebuild(after: 0.4)
  }

  // MARK: - Microphone

  public var microphoneName: String? { demo != nil ? "MacBook Pro Microphone" : Devices.defaultInput().flatMap(Devices.name) }
  public var microphoneLevel: Double? { Devices.defaultInput().flatMap(Devices.inputLevel) }

  public var microphoneMuted: Bool {
    guard let id = Devices.defaultInput() else { return false }
    return Devices.isInputMuted(id) ?? (savedInputLevel != nil)
  }

  public func setMicrophoneLevel(_ level: Double) {
    guard let id = Devices.defaultInput() else { return }
    savedInputLevel = nil
    Devices.setInputLevel(id, level)
    notify()
  }

  /// Uses the microphone's own mute, or its level when it has none.
  public func setMicrophoneMuted(_ muted: Bool) {
    guard let id = Devices.defaultInput() else { return }
    if Devices.isInputMuted(id) != nil {
      Devices.setInputMuted(id, muted)
    } else if muted {
      guard savedInputLevel == nil, let level = Devices.inputLevel(id) else { return }
      savedInputLevel = level
      Devices.setInputLevel(id, 0)
    } else if let level = savedInputLevel {
      Devices.setInputLevel(id, level)
      savedInputLevel = nil
    }
    notify()
  }

  // MARK: - Apps

  /// Apps currently playing, plus any running app with settings of its own.
  public func audioApps() -> [AudioApp] {
    (demo?.apps ?? AudioProcesses.apps()).filter { $0.isPlaying || !(settings.apps[$0.key]?.isDefault ?? true) }
  }

  public func appSetting(_ key: String) -> AppSetting { settings.apps[key] ?? AppSetting() }

  public func updateApp(key: String, name: String, _ body: (inout AppSetting) -> Void) {
    let before = settings.apps[key] ?? AppSetting()
    var after = before
    after.name = name
    body(&after)
    update { $0.apps[key] = after.isDefault ? nil : after }
    updateProcessListener()
    // An app needs its own tap the first time it leaves the defaults; after that only numbers change.
    // It keeps the tap when it returns to them, until something else rebuilds the engine.
    let tapped = runningSpecs.contains { $0.apps.contains { $0.key == key } }
    let moved = before.outputUID != after.outputUID || before.ignored != after.ignored
    if settings.enabled && (moved || (!after.isDefault && !tapped)) { scheduleRebuild(after: 0.15) }
  }

  /// The app volume shortcuts act on: the front app if it's playing, otherwise whatever is.
  private func appInQuestion() -> AudioApp? {
    let playing = AudioProcesses.apps().filter(\.isPlaying)
    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    return playing.first { $0.key == front } ?? playing.first
  }

  public func nudgeApp(by step: Double) {
    guard let app = appInQuestion() else { return }
    updateApp(key: app.key, name: app.name) { s in
      s.volume = min(1.5, max(0, ((s.volume + step) * 16).rounded() / 16))
      if step > 0 { s.muted = false }
    }
  }

  // MARK: - Recording

  public static func recordingURL(format: RecordingFormat, date: Date = Date(), folder: URL? = nil) -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
    let base = folder ?? FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("EQBar", isDirectory: true)
    return base.appendingPathComponent("Recording \(formatter.string(from: date))").appendingPathExtension(format.fileExtension)
  }

  public func startRecording() {
    guard recorder == nil, let context else { return }
    do {
      let recorder = try Recorder(url: Self.recordingURL(format: settings.recordingFormat), format: settings.recordingFormat,
                                  sampleRate: context.sampleRate)
      recorder.onFailure = { [weak self] message in
        self?.stopRecording()
        self?.notice = message
        self?.notify()
      }
      self.recorder = recorder
      notice = nil
      publish()
    } catch {
      notice = "Couldn't start recording: \(error)"
    }
    notify()
  }

  @discardableResult
  public func stopRecording() -> URL? {
    guard let recorder else { return nil }
    self.recorder = nil
    publish()                       // the audio thread's last snapshot keeps the recorder alive
    recorder.finish()
    notify()
    return recorder.url
  }

  public func clearNotice() {
    notice = nil
    notify()
  }

  // MARK: - Sleep timer

  /// Level during the last half minute before the timer ends.
  static func sleepLevel(remaining: TimeInterval) -> Double {
    let x = min(1, max(0, remaining / 30))
    return x * x
  }

  public func startSleep(minutes: Double) {
    wake()
    guard minutes > 0 else { return }
    sleepEnds = Date().addingTimeInterval(minutes * 60)
    let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.sleepTick() }
    timer.tolerance = 0.1
    RunLoop.main.add(timer, forMode: .common)
    sleepTimer = timer
    notify()
  }

  private func sleepTick() {
    guard let end = sleepEnds else { return }
    let remaining = end.timeIntervalSinceNow, level = Self.sleepLevel(remaining: remaining)
    if remaining <= 0 {
      cancelSleep()
      asleep = true
      publish()
      notify()
    } else if level != sleepGain {
      sleepGain = level
      publish()
    }
  }

  public func cancelSleep() {
    sleepTimer?.invalidate()
    sleepTimer = nil
    let changed = sleepEnds != nil || sleepGain != 1
    sleepEnds = nil
    sleepGain = 1
    if changed { publish(); notify() }
  }

  /// Ends the timer and brings the sound back if it had already faded out.
  public func wake() {
    cancelSleep()
    guard asleep else { return }
    asleep = false
    publish()
    notify()
  }
}
