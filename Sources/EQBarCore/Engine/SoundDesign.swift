import CSound
import Foundation

/// Turns `SoundSettings` into the numbers the signal chain runs on. Main thread.
public enum SoundDesign {
  /// What besides the settings influences the result.
  public struct Situation: Equatable {
    public var sampleRate: Double
    /// Playback volume below maximum, in dB (0 = full), for the low-volume correction.
    public var volumeDB = 0.0
    /// Volume above 100%, linear.
    public var boost = 1.0
    public var limiter = true
    public var original = false

    public init(sampleRate: Double) { self.sampleRate = sampleRate }
  }

  static func equalizer(_ s: SoundSettings) -> [EQBand] { s.eq.enabled ? s.eq.bands().filter(\.enabled) : [] }
  static func bass(_ s: SoundSettings) -> [EQBand] {
    s.bass.enabled ? s.bass.curve.bands(strength: s.bass.strength, custom: s.bass.custom) : []
  }

  static func correction(_ s: SoundSettings, volumeDB: Double) -> [EQBand] {
    s.headphone.bands()
      + (s.level.lowVolume ? EqualLoudness.bands(volumeDB: volumeDB, strength: s.level.lowVolumeStrength) : [])
  }

  /// Centre-channel filters that bring speech forward, and their effect on everything else.
  static func voice(_ amount: Double) -> [(mid: EQBand, side: EQBand)] {
    guard amount > 0 else { return [] }
    return [
      (EQBand(type: .peak, frequency: 2400, gain: 5.5 * amount, q: 0.7), EQBand(type: .highShelf, frequency: 300, gain: -4 * amount, q: 0.6)),
      (EQBand(type: .lowShelf, frequency: 130, gain: -5 * amount, q: 0.7), EQBand(type: .lowShelf, frequency: 130, gain: -5 * amount, q: 0.7))
    ]
  }

  /// All the tone filters that make up the curve the user sees.
  public static func curveBands(_ s: SoundSettings, volumeDB: Double = 0) -> [EQBand] {
    equalizer(s) + bass(s) + correction(s, volumeDB: volumeDB)
  }

  /// How far the level is lowered before the filters. The first 6 dB of boost are fully covered; beyond
  /// that half is, and the limiter catches the rare peaks, so a big bass curve doesn't turn into a big
  /// drop in volume. Without the limiter, all of it is covered.
  public static func headroomDB(_ s: SoundSettings, volumeDB: Double = 0, limiter: Bool = true, sampleRate: Double) -> Double {
    if s.eq.enabled && !s.eq.autoPreamp { return s.eq.preampDB }
    let peak = max(0, EQMath.peakGain(curveBands(s, volumeDB: volumeDB), sampleRate: sampleRate))
    return limiter ? -(min(peak, 6) + max(0, peak - 6) * 0.5) : -peak
  }

  static func add(_ bands: [EQBand], bank: Int, to p: UnsafeMutablePointer<CSParams>, sampleRate: Double) {
    for band in bands {
      let on = coefficients(band, sampleRate), off = identity
      cs_params_add(p, Int32(bank), band.channel == .right ? off : on, band.channel == .left ? off : on)
    }
  }

  static let identity: [Double] = [1, 0, 0, 0, 0]

  static func coefficients(_ band: EQBand, _ sampleRate: Double) -> [Double] {
    // A band that does nothing should do exactly nothing.
    if !band.enabled || (band.type.usesGain && abs(band.gain) < 0.001) { return identity }
    let b = band.biquad(sampleRate: sampleRate)
    return [b.b0, b.b1, b.b2, b.a1, b.a2]
  }

  /// The caller owns the result (`cs_params_free`).
  static func parameters(_ s: SoundSettings, _ situation: Situation) -> UnsafeMutablePointer<CSParams> {
    let rate = situation.sampleRate
    let p = cs_params_create()!
    // Banks keep their order while a slider moves, so each filter glides from its own old value.
    add(s.eq.enabled ? s.eq.bands() : [], bank: CS_EQ, to: p, sampleRate: rate)
    add(bass(s), bank: CS_BASS, to: p, sampleRate: rate)
    add(correction(s, volumeDB: situation.volumeDB), bank: CS_CORRECTION, to: p, sampleRate: rate)
    for pair in voice(s.tone.voice) {
      cs_params_add(p, Int32(CS_VOICE), coefficients(pair.mid, rate), coefficients(pair.side, rate))
    }
    p.pointee.headroom = pow(10, headroomDB(s, volumeDB: situation.volumeDB, limiter: situation.limiter, sampleRate: rate) / 20)
    p.pointee.warmth = Float(s.bass.enabled ? clamp(s.bass.warmth) : 0)
    p.pointee.clarity = Float(clamp(s.tone.clarity))
    p.pointee.tube = Float(clamp(s.tone.tube))
    p.pointee.width = Float(s.space.mono ? 0 : min(2, max(0, s.space.width)))
    p.pointee.crossfeed = Float(s.space.mono ? 0 : clamp(s.space.crossfeed))
    p.pointee.night = Float(clamp(s.level.night))
    p.pointee.autoLevel = s.level.autoLevel
    p.pointee.autoLevelTarget = Float(s.level.target)
    p.pointee.room = s.space.roomEnabled && s.space.mix > 0
    p.pointee.roomMix = Float(clamp(s.space.mix))
    let room = s.space.room.shape
    p.pointee.roomConfig = cs_room_design(rate, CSRoomShape(
      rt60: room.rt60, preDelay: room.preDelay, size: room.size,
      damping: max(1400, room.damping * (1 - 0.65 * clamp(s.space.warmth))), early: room.early, diffusion: room.diffusion))
    p.pointee.boost = situation.boost
    p.pointee.limiter = situation.limiter
    p.pointee.original = situation.original
    return p
  }

  private static func clamp(_ v: Double) -> Double { min(1, max(0, v)) }

  /// Seconds an effect can keep sounding after the music stops.
  static func tail(_ s: SoundSettings) -> Double {
    0.3 + (s.space.roomEnabled ? s.space.room.shape.rt60 * 1.6 : 0)
  }
}
