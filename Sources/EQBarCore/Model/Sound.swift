import Foundation

// Everything that shapes how things sound, in one value, so a profile can save and recall all of it.

// MARK: - Headphone correction

public struct HeadphoneSettings: Codable, Equatable {
  public var enabled = true
  public var name = ""
  public var source = ""
  public var profile: ParametricProfile?
  /// 0–1.5; 1 applies the profile as published.
  public var strength = 1.0

  public init() {}

  public var isActive: Bool { enabled && profile != nil && strength > 0 }

  public func bands() -> [EQBand] {
    guard isActive, let profile else { return [] }
    return profile.bands.filter(\.enabled).map { band in
      var scaled = band
      if band.type.usesGain { scaled.gain *= strength }
      return scaled
    }
  }
}

// MARK: - Bass

public struct CustomBass: Codable, Equatable {
  public var sub = 9.5          // dB
  public var punch = 3.0        // dB
  public var upper = -1.0       // dB
  public var centre = 65.0      // Hz
  public var subsonic = 12.0    // Hz

  public init() {}
}

public enum BassCurve: String, Codable, CaseIterable {
  case air, deep, punch, custom

  public var title: String {
    switch self {
    case .air: return "Air"
    case .deep: return "Deep"
    case .punch: return "Punch"
    case .custom: return "Custom"
    }
  }

  public var summary: String {
    switch self {
    case .air: return "Full lows with a gentle extra lift at the very bottom, like the iFi ZEN Air."
    case .deep: return "One wide, even lift for headphones that roll off early."
    case .punch: return "Tighter and drier: more kick, less boom, like the iFi ZEN CAN."
    case .custom: return "Shape the curve yourself."
    }
  }

  /// `strength` scales the gains, 0.25–1.5.
  public func bands(strength k: Double, custom c: CustomBass) -> [EQBand] {
    func low(_ f: Double, _ g: Double, _ q: Double) -> EQBand { EQBand(type: .lowShelf, frequency: f, gain: g * k, q: q) }
    func peak(_ f: Double, _ g: Double, _ q: Double) -> EQBand { EQBand(type: .peak, frequency: f, gain: g * k, q: q) }
    let guardBand = EQBand(type: .highPass, frequency: self == .custom ? c.subsonic : 10, q: 0.7071)
    switch self {
    case .air: return [guardBand, low(58, 9.2, 0.58), low(30, 2.0, 0.7071)]
    case .deep: return [guardBand, low(68, 11.8, 0.48)]
    case .punch: return [guardBand, peak(36, 1.4, 2), peak(47, -3.6, 1.4), low(52, 6.5, 0.71), low(80, 5.8, 0.58)]
    case .custom:
      return [guardBand, low(max(18, c.centre * 0.55), c.sub, 0.65), peak(c.centre, c.punch, 0.72),
              peak(max(110, c.centre * 2.1), c.upper, 0.90)]
    }
  }
}

public struct BassSettings: Codable, Equatable {
  public var enabled = false
  public var curve: BassCurve = .punch
  public var strength = 0.7
  /// Harmonics that make low notes audible on small drivers, 0–1.
  public var warmth = 0.25
  public var custom = CustomBass()

  public init() {}
}

// MARK: - Tone

public struct ToneSettings: Codable, Equatable {
  public var clarity = 0.0      // 0–1
  public var tube = 0.0         // 0–1
  public var voice = 0.0        // 0–1

  public init() {}
}

// MARK: - Space

public enum Room: String, Codable, CaseIterable {
  case small, medium, large, mediumHall, largeHall, plate, mediumChamber, largeChamber, cathedral

  public var title: String {
    switch self {
    case .small: return "Small Room"
    case .medium: return "Medium Room"
    case .large: return "Large Room"
    case .mediumHall: return "Medium Hall"
    case .largeHall: return "Large Hall"
    case .plate: return "Plate"
    case .mediumChamber: return "Medium Chamber"
    case .largeChamber: return "Large Chamber"
    case .cathedral: return "Cathedral"
    }
  }

  public struct Shape {
    public let rt60, preDelay, size, damping, early, diffusion: Double
  }

  public var shape: Shape {
    switch self {
    case .small: return Shape(rt60: 0.36, preDelay: 0.004, size: 0.020, damping: 7200, early: 0.42, diffusion: 0.62)
    case .medium: return Shape(rt60: 0.65, preDelay: 0.009, size: 0.030, damping: 5800, early: 0.40, diffusion: 0.65)
    case .large: return Shape(rt60: 1.05, preDelay: 0.015, size: 0.040, damping: 5200, early: 0.36, diffusion: 0.67)
    case .mediumHall: return Shape(rt60: 1.50, preDelay: 0.020, size: 0.050, damping: 5500, early: 0.26, diffusion: 0.68)
    case .largeHall: return Shape(rt60: 2.25, preDelay: 0.028, size: 0.056, damping: 4600, early: 0.24, diffusion: 0.70)
    case .plate: return Shape(rt60: 1.38, preDelay: 0.0025, size: 0.026, damping: 9600, early: 0.10, diffusion: 0.72)
    case .mediumChamber: return Shape(rt60: 1.12, preDelay: 0.011, size: 0.036, damping: 6400, early: 0.28, diffusion: 0.68)
    case .largeChamber: return Shape(rt60: 1.78, preDelay: 0.018, size: 0.050, damping: 5400, early: 0.26, diffusion: 0.70)
    case .cathedral: return Shape(rt60: 3.25, preDelay: 0.034, size: 0.062, damping: 3900, early: 0.22, diffusion: 0.72)
    }
  }
}

public struct SpaceSettings: Codable, Equatable {
  /// 0–1: how much of each side reaches the other ear.
  public var crossfeed = 0.0
  /// 0.5–1.6; 1 leaves the stereo image as it is.
  public var width = 1.0
  public var mono = false
  public var roomEnabled = false
  public var room: Room = .small
  public var mix = 0.25         // 0–1
  public var warmth = 0.45      // 0–1: how soft the room's walls are

  public init() {}
}

// MARK: - Levels

public struct LevelSettings: Codable, Equatable {
  /// Fuller bass and treble at low volume (ISO 226 equal-loudness contours).
  public var lowVolume = false
  public var lowVolumeStrength = 0.6   // 0–1
  /// Keeps quiet and loud tracks at a similar level.
  public var autoLevel = false
  public var target = -16.0            // LUFS
  /// Evens out loud and quiet moments, 0–1.
  public var night = 0.0

  public init() {}
}

/// An impulse response file (room correction, a cabinet, a real space).
public struct ImpulseSettings: Codable, Equatable {
  public var enabled = false
  public var path = ""

  public init() {}

  public var name: String { path.isEmpty ? "" : ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
}

// MARK: - All of it

public struct SoundSettings: Codable, Equatable {
  public var eq = EQSettings()
  public var headphone = HeadphoneSettings()
  public var bass = BassSettings()
  public var tone = ToneSettings()
  public var space = SpaceSettings()
  public var level = LevelSettings()
  public var impulse = ImpulseSettings()

  public init() {}
}

public struct SoundProfile: Codable, Equatable, Identifiable {
  public var id = UUID()
  public var name: String
  public var sound: SoundSettings

  public init(name: String, sound: SoundSettings) {
    self.name = name
    self.sound = sound
  }
}

// MARK: - Tolerant decoding (see Settings.swift)

extension HeadphoneSettings {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = HeadphoneSettings()
    enabled = c.value(.enabled, d.enabled)
    name = c.value(.name, d.name)
    source = c.value(.source, d.source)
    profile = c.value(.profile, d.profile)
    strength = c.value(.strength, d.strength).within(0...1.5, or: 1)
  }
}

extension CustomBass {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = CustomBass()
    sub = c.value(.sub, d.sub).within(Limits.slider, or: d.sub)
    punch = c.value(.punch, d.punch).within(Limits.slider, or: d.punch)
    upper = c.value(.upper, d.upper).within(Limits.slider, or: d.upper)
    centre = c.value(.centre, d.centre).within(20...300, or: d.centre)
    subsonic = c.value(.subsonic, d.subsonic).within(5...60, or: d.subsonic)
  }
}

extension BassSettings {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = BassSettings()
    enabled = c.value(.enabled, d.enabled)
    curve = c.value(.curve, d.curve)
    strength = c.value(.strength, d.strength).within(0...1.5, or: d.strength)
    warmth = c.value(.warmth, d.warmth)
    custom = c.value(.custom, d.custom)
  }
}

extension ToneSettings {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = ToneSettings()
    clarity = c.value(.clarity, d.clarity)
    tube = c.value(.tube, d.tube)
    voice = c.value(.voice, d.voice)
  }
}

extension SpaceSettings {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = SpaceSettings()
    crossfeed = c.value(.crossfeed, d.crossfeed)
    width = c.value(.width, d.width)
    mono = c.value(.mono, d.mono)
    roomEnabled = c.value(.roomEnabled, d.roomEnabled)
    room = c.value(.room, d.room)
    mix = c.value(.mix, d.mix)
    warmth = c.value(.warmth, d.warmth)
  }
}

extension LevelSettings {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = LevelSettings()
    lowVolume = c.value(.lowVolume, d.lowVolume)
    lowVolumeStrength = c.value(.lowVolumeStrength, d.lowVolumeStrength).within(0...1, or: d.lowVolumeStrength)
    autoLevel = c.value(.autoLevel, d.autoLevel)
    target = c.value(.target, d.target).within(-28 ... -8, or: d.target)
    night = c.value(.night, d.night)
  }
}

extension ImpulseSettings {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = ImpulseSettings()
    enabled = c.value(.enabled, d.enabled)
    path = c.value(.path, d.path)
  }
}

extension SoundSettings {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = SoundSettings()
    eq = c.value(.eq, d.eq)
    headphone = c.value(.headphone, d.headphone)
    bass = c.value(.bass, d.bass)
    tone = c.value(.tone, d.tone)
    space = c.value(.space, d.space)
    level = c.value(.level, d.level)
    impulse = c.value(.impulse, d.impulse)
  }
}
