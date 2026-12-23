import Foundation

// MARK: - Apps

public struct AppSetting: Codable, Equatable {
  public var name = ""
  /// 0–1.5; above 1 boosts up to +6 dB.
  public var volume = 1.0
  public var muted = false
  /// Bass, mid, treble… ten bands just for this app; empty means flat.
  public var eq: [Double] = []
  /// Device this app always plays on; nil follows the main output.
  public var outputUID: String?
  /// Calls and assistants: other apps step back while this one is talking.
  public var priority = false
  /// Leave the app alone completely.
  public var ignored = false

  public init(name: String = "", volume: Double = 1, muted: Bool = false) {
    self.name = name
    self.volume = volume
    self.muted = muted
  }

  public var hasEQ: Bool { eq.contains { abs($0) > 0.01 } }
  /// True when the app can simply be part of the general mix.
  public var isDefault: Bool {
    abs(volume - 1) < 0.001 && !muted && !hasEQ && outputUID == nil && !priority && !ignored
  }
}

public struct PluginDescriptor: Codable, Hashable {
  public var type: UInt32
  public var subtype: UInt32
  public var manufacturer: UInt32
  public var name: String
  public var manufacturerName: String

  public init(type: UInt32, subtype: UInt32, manufacturer: UInt32, name: String, manufacturerName: String) {
    self.type = type
    self.subtype = subtype
    self.manufacturer = manufacturer
    self.name = name
    self.manufacturerName = manufacturerName
  }
}

public struct PluginSetting: Codable, Equatable, Identifiable {
  public var id = UUID()
  public var descriptor: PluginDescriptor
  public var bypassed = false
  public var state: Data?

  public init(descriptor: PluginDescriptor) { self.descriptor = descriptor }
}

// MARK: - Outputs

/// What EQBar remembers about one output device.
public struct DeviceSetting: Codable, Equatable {
  public var name = ""
  /// Switch to this device whenever it's connected.
  public var autoSwitch = false
  /// Sound profile to load when this device becomes the output.
  public var profileID: UUID?
  /// Lip-sync delay in milliseconds.
  public var delay = 0.0
  /// Level when it plays along with the main output, in dB.
  public var trim = 0.0

  public init(name: String = "") { self.name = name }

  public var isDefault: Bool { !autoSwitch && profileID == nil && delay == 0 && trim == 0 }
}

public enum MenuBarStyle: String, Codable, CaseIterable {
  case icon, rate, volume, profile

  public var title: String {
    switch self {
    case .icon: return "Icon Only"
    case .rate: return "Icon and Sample Rate"
    case .volume: return "Icon and Volume"
    case .profile: return "Icon and Profile"
    }
  }
}

public enum RecordingFormat: String, Codable, CaseIterable {
  case aac, alac, wav

  public var title: String {
    switch self {
    case .aac: return "AAC (small)"
    case .alac: return "Apple Lossless"
    case .wav: return "WAV"
    }
  }

  public var fileExtension: String { self == .wav ? "wav" : "m4a" }
}

// MARK: - Shortcuts

public enum ShortcutAction: String, Codable, CaseIterable {
  case toggle, menu, compare, nextProfile, nextOutput, muteMicrophone, appLouder, appQuieter

  public var title: String {
    switch self {
    case .toggle: return "Turn EQBar on or off"
    case .menu: return "Open EQBar"
    case .compare: return "Compare with original"
    case .nextProfile: return "Next profile"
    case .nextOutput: return "Next output"
    case .muteMicrophone: return "Mute the microphone"
    case .appLouder: return "Front app louder"
    case .appQuieter: return "Front app quieter"
    }
  }
}

public struct Shortcut: Codable, Equatable {
  public var keyCode: UInt32
  /// Carbon modifier flags (cmdKey, optionKey, …).
  public var modifiers: UInt32
  public var label: String

  public init(keyCode: UInt32, modifiers: UInt32, label: String) {
    self.keyCode = keyCode
    self.modifiers = modifiers
    self.label = label
  }
}

// MARK: - Everything

public struct AppSettings: Codable, Equatable {
  public var enabled = true
  /// 0–2; above 1 is boost (up to +12 dB).
  public var volume = 1.0
  public var balance = 0.0
  public var muted = false
  public var swapChannels = false
  public var limiter = true

  public var sound = SoundSettings()
  public var profiles: [SoundProfile] = []
  public var activeProfile: UUID?
  public var userPresets: [EQPreset] = []
  public var plugins: [PluginSetting] = []

  public var apps: [String: AppSetting] = [:]
  /// How far other apps drop while a priority app is talking, in dB.
  public var duckingDepth = 14.0

  public var devices: [String: DeviceSetting] = [:]
  /// Devices that play along with the main output.
  public var alsoPlayOn: [String] = []
  /// Keep the output running during silence, for DACs that clip the first moment of sound.
  public var keepAwake = false

  public var recordingFormat: RecordingFormat = .aac
  public var menuBarStyle: MenuBarStyle = .icon
  public var shortcuts: [String: Shortcut] = [:]
  public var showSpectrum = true
  /// Volume keys continue past 100% into boost, and control outputs without their own volume (HDMI).
  /// Needs the Accessibility permission.
  public var volumeKeys = true
  /// The Accessibility prompt is shown automatically only once.
  public var accessibilityPrompted = false

  public init() {}
}

// MARK: - Tolerant decoding
// Every field falls back to its default, so settings files survive new versions adding or renaming fields.

extension KeyedDecodingContainer {
  func value<T: Decodable>(_ key: Key, _ fallback: @autoclosure () -> T) -> T {
    ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback()
  }
}

extension AppSettings {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = AppSettings()
    enabled = c.value(.enabled, d.enabled)
    volume = c.value(.volume, d.volume)
    balance = c.value(.balance, d.balance)
    muted = c.value(.muted, d.muted)
    swapChannels = c.value(.swapChannels, d.swapChannels)
    limiter = c.value(.limiter, d.limiter)
    sound = c.value(.sound, d.sound)
    profiles = c.value(.profiles, d.profiles)
    activeProfile = c.value(.activeProfile, d.activeProfile)
    userPresets = c.value(.userPresets, d.userPresets)
    plugins = c.value(.plugins, d.plugins)
    apps = c.value(.apps, d.apps)
    duckingDepth = c.value(.duckingDepth, d.duckingDepth)
    devices = c.value(.devices, d.devices)
    alsoPlayOn = c.value(.alsoPlayOn, d.alsoPlayOn)
    keepAwake = c.value(.keepAwake, d.keepAwake)
    recordingFormat = c.value(.recordingFormat, d.recordingFormat)
    menuBarStyle = c.value(.menuBarStyle, d.menuBarStyle)
    shortcuts = c.value(.shortcuts, d.shortcuts)
    showSpectrum = c.value(.showSpectrum, d.showSpectrum)
    volumeKeys = c.value(.volumeKeys, d.volumeKeys)
    accessibilityPrompted = c.value(.accessibilityPrompted, d.accessibilityPrompted)
    if !c.contains(.sound) { adoptVersion1(try LegacySettings(from: decoder)) }
  }

  /// Carries an EQBar 1.0 settings file over: same equalizer, apps, closest matching space.
  private mutating func adoptVersion1(_ old: LegacySettings) {
    sound.eq = old.eq
    switch old.crossfeed {
    case "light": sound.space.crossfeed = 0.2
    case "medium": sound.space.crossfeed = 0.4
    case "strong": sound.space.crossfeed = 0.6
    default: break
    }
    if old.stereoWidth <= 0.05 {
      sound.space.mono = true
    } else {
      sound.space.width = min(1.6, max(0.5, old.stereoWidth))
    }
    let rooms: [Int: Room] = [0: .small, 1: .medium, 2: .large, 3: .mediumHall, 4: .largeHall, 5: .plate, 6: .mediumChamber,
                              7: .largeChamber, 8: .cathedral, 9: .large, 10: .mediumHall, 11: .mediumHall, 12: .largeHall]
    if let room = rooms[old.spatial.room] {
      sound.space.room = room
      sound.space.mix = min(1, max(0, old.spatial.roomAmount / 100))
      sound.space.roomEnabled = old.spatial.enabled
    }
    for (key, app) in old.appVolumes { apps[key] = AppSetting(name: app.name, volume: app.volume, muted: app.muted) }
  }
}

/// The parts of the 1.0 file that moved.
private struct LegacySettings: Decodable {
  struct Spatial: Decodable {
    var enabled = false, room = 1, roomAmount = 25.0
    enum CodingKeys: String, CodingKey { case enabled, room, roomAmount }
    init() {}
    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self), d = Spatial()
      enabled = c.value(.enabled, d.enabled)
      room = c.value(.room, d.room)
      roomAmount = c.value(.roomAmount, d.roomAmount)
    }
  }

  let eq: EQSettings, crossfeed: String, stereoWidth: Double, spatial: Spatial, appVolumes: [String: AppSetting]
  enum CodingKeys: String, CodingKey { case eq, crossfeed, stereoWidth, spatial, appVolumes }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    eq = c.value(.eq, EQSettings())
    crossfeed = c.value(.crossfeed, "off")
    stereoWidth = c.value(.stereoWidth, 1)
    spatial = c.value(.spatial, Spatial())
    appVolumes = c.value(.appVolumes, [:])
  }
}

extension AppSetting {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = AppSetting()
    name = c.value(.name, d.name)
    volume = c.value(.volume, d.volume)
    muted = c.value(.muted, d.muted)
    eq = c.value(.eq, d.eq)
    if eq.count != GraphicEQ.frequencies.count { eq = [] }
    outputUID = c.value(.outputUID, d.outputUID)
    priority = c.value(.priority, d.priority)
    ignored = c.value(.ignored, d.ignored)
  }
}

extension DeviceSetting {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = DeviceSetting()
    name = c.value(.name, d.name)
    autoSwitch = c.value(.autoSwitch, d.autoSwitch)
    profileID = c.value(.profileID, d.profileID)
    delay = c.value(.delay, d.delay)
    trim = c.value(.trim, d.trim)
  }
}

/// Settings live in one small JSON file in Application Support.
public final class SettingsStore {
  public let url: URL

  public init(directory: URL? = nil) {
    let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("EQBar", isDirectory: true)
    url = base.appendingPathComponent("settings.json")
  }

  public func load() -> AppSettings {
    guard let data = try? Data(contentsOf: url) else { return AppSettings() }
    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["sound"] == nil {
      keep(data, as: "settings-1.0.json")       // before the first 2.0 save replaces it
    }
    do {
      return try JSONDecoder().decode(AppSettings.self, from: data)
    } catch {
      NSLog("EQBar: settings file is damaged, starting fresh: \(error)")
      keep(data, as: "settings-damaged.json")
      return AppSettings()
    }
  }

  private func keep(_ data: Data, as name: String) {
    let copy = url.deletingLastPathComponent().appendingPathComponent(name)
    if !FileManager.default.fileExists(atPath: copy.path) { try? data.write(to: copy, options: .atomic) }
  }

  public func save(_ settings: AppSettings) {
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(settings).write(to: url, options: .atomic)
    } catch {
      NSLog("EQBar: saving settings failed: \(error)")
    }
  }
}
