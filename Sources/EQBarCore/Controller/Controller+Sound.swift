import CryptoKit
import Foundation

// Equalizer, presets, headphone correction, profiles, impulse responses.

extension EQBarController {
  public func updateSound(_ body: (inout SoundSettings) -> Void) { update { body(&$0.sound) } }

  // MARK: - Equalizer

  public var effectivePreampDB: Double {
    SoundDesign.headroomDB(settings.sound, volumeDB: settings.sound.level.lowVolume ? volumeDB : 0,
                           limiter: settings.limiter, sampleRate: sampleRate)
  }

  /// The whole tone curve (equalizer, bass, headphone and low-volume correction, without preamp).
  public func response(at frequencies: [Double], channel: BandChannel = .both) -> [Double] {
    let bands = SoundDesign.curveBands(settings.sound, volumeDB: settings.sound.level.lowVolume ? volumeDB : 0)
    return response(of: bands, at: frequencies, channel: channel)
  }

  /// Just the equalizer's part of it.
  public func equalizerResponse(at frequencies: [Double], channel: BandChannel = .both) -> [Double] {
    response(of: SoundDesign.equalizer(settings.sound), at: frequencies, channel: channel)
  }

  private func response(of bands: [EQBand], at frequencies: [Double], channel: BandChannel) -> [Double] {
    let rate = sampleRate
    let filters = bands.filter { $0.enabled && (channel == .both || $0.channel == .both || $0.channel == channel) }
      .map { $0.biquad(sampleRate: rate) }
    return EQMath.response(filters, at: frequencies, sampleRate: rate)
  }

  public func presets(for mode: EQMode) -> [EQPreset] {
    BuiltInPresets.presets(for: mode)
      + settings.userPresets.filter { $0.mode == mode }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  public func applyPreset(_ preset: EQPreset) {
    if settings.sound.eq.presetName == "Custom" { update { keepUnsavedSound(in: &$0) } }
    updateSound { s in
      s.eq.mode = preset.mode
      switch preset.mode {
      case .basic: s.eq.basic = preset.basic ?? BasicGains()
      case .advanced: s.eq.graphic = preset.graphic ?? Array(repeating: 0, count: GraphicEQ.frequencies.count)
      case .fine: s.eq.fine = preset.fine ?? Array(repeating: 0, count: GraphicEQ.fineFrequencies.count)
      case .expert: s.eq.expert = preset.expert ?? EQSettings.defaultExpert
      }
      if let preamp = preset.preampDB {
        s.eq.preampDB = preamp
        s.eq.autoPreamp = false
      } else {
        s.eq.autoPreamp = true
      }
      s.eq.enabled = true
      s.eq.presetName = preset.name
    }
  }

  @discardableResult
  public func saveCurrentAsPreset(named name: String) -> EQPreset {
    let eq = settings.sound.eq
    var preset = EQPreset(name: name, mode: eq.mode)
    switch eq.mode {
    case .basic: preset.basic = eq.basic
    case .advanced: preset.graphic = eq.graphic
    case .fine: preset.fine = eq.fine
    case .expert: preset.expert = eq.expert
    }
    preset.preampDB = eq.autoPreamp ? nil : eq.preampDB
    update { s in
      s.userPresets.removeAll { $0.name == name && $0.mode == eq.mode }
      s.userPresets.append(preset)
      s.sound.eq.presetName = name
    }
    return preset
  }

  public func deletePreset(id: String) {
    update { s in
      s.userPresets.removeAll { $0.id == id }
      s.sound.eq.presetName = "Custom"
    }
  }

  /// Applies an imported parametric file in Expert mode and keeps it as a preset.
  public func applyParametric(_ profile: ParametricProfile, name: String) {
    let preset = EQPreset(name: name, mode: .expert, expert: fitting(profile).bands, preampDB: profile.preampDB)
    update { s in
      s.userPresets.removeAll { $0.name == name && $0.mode == .expert }
      s.userPresets.append(preset)
    }
    applyPreset(preset)
  }

  /// Adds presets from an imported file (e.g. eqMac's preset export). Same-named presets are replaced.
  public func importPresets(_ presets: [EQPreset]) {
    update { s in
      for preset in presets {
        s.userPresets.removeAll { $0.name == preset.name && $0.mode == preset.mode }
        s.userPresets.append(preset)
      }
    }
  }

  /// There is room for 64 bands; the rest of a longer file is left out, and said so.
  private func fitting(_ profile: ParametricProfile) -> ParametricProfile {
    guard profile.bands.count > Limits.bands else { return profile }
    notice = "This file has \(profile.bands.count) bands. EQBar uses the first \(Limits.bands)."
    return ParametricProfile(preampDB: profile.preampDB, bands: Array(profile.bands.prefix(Limits.bands)))
  }

  public var canAddBand: Bool { settings.sound.eq.expert.count < Limits.bands }

  public func currentProfile() -> ParametricProfile {
    ParametricProfile(preampDB: effectivePreampDB, bands: settings.sound.eq.bands())
  }

  // MARK: - Headphone correction

  public func applyHeadphone(_ profile: ParametricProfile, name: String, source: String) {
    let profile = fitting(profile)
    updateSound { s in
      s.headphone.profile = profile
      s.headphone.name = name
      s.headphone.source = source
      s.headphone.enabled = true
    }
  }

  public func removeHeadphone() { updateSound { $0.headphone = HeadphoneSettings() } }

  // MARK: - Profiles

  public var activeProfile: SoundProfile? { settings.profiles.first { $0.id == settings.activeProfile } }
  public var profileIsModified: Bool { activeProfile.map { $0.sound != settings.sound } ?? false }

  public func applyProfile(id: UUID) {
    guard let profile = settings.profiles.first(where: { $0.id == id }) else { return }
    update { s in
      keepUnsavedSound(in: &s)
      s.sound = profile.sound
      s.activeProfile = id
    }
    refreshImpulse()
  }

  /// Called before something replaces the whole sound: keeps it if it exists nowhere else.
  func keepUnsavedSound(in s: inout AppSettings) {
    if Self.isUnsaved(s.sound, in: s) { s.previousSound = s.sound }
  }

  private static func isUnsaved(_ sound: SoundSettings, in s: AppSettings) -> Bool {
    sound != SoundSettings() && !s.profiles.contains { $0.sound == sound }
  }

  /// Brings back the last sound a profile or preset replaced before it was saved; again to swap back.
  public func restorePreviousSound() {
    guard let previous = settings.previousSound else { return }
    update { s in
      s.previousSound = Self.isUnsaved(s.sound, in: s) ? s.sound : nil
      s.sound = previous
    }
    refreshImpulse()
  }

  /// Saves the current sound; a profile with the same name is replaced.
  public func saveProfile(named name: String) {
    update { s in
      if let i = s.profiles.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
        s.profiles[i].sound = s.sound
        s.activeProfile = s.profiles[i].id
      } else {
        let profile = SoundProfile(name: name, sound: s.sound)
        s.profiles.append(profile)
        s.activeProfile = profile.id
      }
    }
  }

  public func updateActiveProfile() {
    update { s in
      if let i = s.profiles.firstIndex(where: { $0.id == s.activeProfile }) { s.profiles[i].sound = s.sound }
    }
  }

  public func deleteProfile(id: UUID) {
    update { s in
      s.profiles.removeAll { $0.id == id }
      if s.activeProfile == id { s.activeProfile = nil }
      for key in s.devices.keys where s.devices[key]?.profileID == id { s.devices[key]?.profileID = nil }
    }
  }

  public func nextProfile() {
    let profiles = settings.profiles
    guard !profiles.isEmpty else { return }
    let index = profiles.firstIndex { $0.id == settings.activeProfile }.map { ($0 + 1) % profiles.count } ?? 0
    applyProfile(id: profiles[index].id)
  }

  /// Everything back to untouched sound; presets and profiles stay.
  public func resetSound() {
    update { s in
      keepUnsavedSound(in: &s)
      s.sound = SoundSettings()
      s.activeProfile = nil
    }
    refreshImpulse()
  }

  public func exportProfile(_ profile: SoundProfile) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    var portable = profile
    portable.sound.impulse = ImpulseSettings()      // a path on this Mac means nothing elsewhere
    return try encoder.encode(portable)
  }

  @discardableResult
  public func importProfile(_ data: Data) -> Bool {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["sound"] is [String: Any],
          var profile = try? JSONDecoder().decode(SoundProfile.self, from: data) else { return false }
    profile.id = UUID()
    let names = Set(settings.profiles.map(\.name))
    let base = profile.name
    var number = 2
    while names.contains(profile.name) { profile.name = "\(base) \(number)"; number += 1 }
    update { $0.profiles.append(profile) }
    applyProfile(id: profile.id)
    return true
  }

  // MARK: - Impulse response

  /// Copies the file next to the settings, so moving or deleting the original doesn't matter.
  public func chooseImpulse(_ url: URL) {
    do {
      // One folder per content: files with the same name can't replace each other in saved profiles.
      let content = SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)).prefix(6).map { String(format: "%02x", $0) }.joined()
      let folder = store.url.deletingLastPathComponent().appendingPathComponent("Impulses/\(content)", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let copy = folder.appendingPathComponent(url.lastPathComponent)
      if !FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.copyItem(at: url, to: copy) }
      impulseKey = ""
      updateSound { $0.impulse.path = copy.path; $0.impulse.enabled = true }
      refreshImpulse()
    } catch {
      impulseError = "Couldn't copy the file: \(error.localizedDescription)"
      notify()
    }
  }

  public func setImpulseEnabled(_ on: Bool) {
    updateSound { $0.impulse.enabled = on }
    refreshImpulse()
  }

  public func removeImpulse() {
    updateSound { $0.impulse = ImpulseSettings() }
    refreshImpulse()
  }

  /// Loads (or drops) the impulse response the settings ask for, at the engine's rate.
  func refreshImpulse() {
    guard let context, settings.sound.impulse.enabled, !settings.sound.impulse.path.isEmpty else {
      impulseKey = ""
      impulseError = nil
      if impulse != nil {
        impulse = nil
        releaseMemoryAfterCollect = true
        publish()
      }
      return
    }
    let url = URL(fileURLWithPath: settings.sound.impulse.path), rate = context.sampleRate
    let key = "\(url.path)|\(rate)|\(ObjectIdentifier(context))"
    guard key != impulseKey else { return }
    impulseKey = key
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { try ImpulseResponse(url: url, sampleRate: rate) }
      DispatchQueue.main.async {
        guard let self, self.impulseKey == key else { return }
        switch result {
        case .success(let response):
          self.impulse = response
          self.impulseError = nil
        case .failure(let error):
          self.impulse = nil
          self.impulseError = String(describing: error)
        }
        self.publish()
        self.notify()
      }
    }
  }
}
