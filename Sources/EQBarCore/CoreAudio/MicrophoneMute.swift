import Foundation

/// Mutes microphones, by their own mute or by turning their level down when they have none.
/// Remembers the level of each one, so it goes back to the microphone it came from.
final class MicrophoneMute {
  private var levels: [String: Double] = [:]          // by device UID, before EQBar turned them down
  private let level: (String) -> Double?
  private let setLevel: (String, Double) -> Void
  private let muted: (String) -> Bool?
  private let setMuted: (String, Bool) -> Void

  init(level: @escaping (String) -> Double? = { Devices.id(uid: $0).flatMap(Devices.inputLevel) },
       setLevel: @escaping (String, Double) -> Void = { uid, level in Devices.id(uid: uid).map { Devices.setInputLevel($0, level) } },
       muted: @escaping (String) -> Bool? = { Devices.id(uid: $0).flatMap(Devices.isInputMuted) },
       setMuted: @escaping (String, Bool) -> Void = { uid, muted in Devices.id(uid: uid).map { Devices.setInputMuted($0, muted) } }) {
    self.level = level
    self.setLevel = setLevel
    self.muted = muted
    self.setMuted = setMuted
  }

  /// Someone may have turned the level up elsewhere, so a remembered level alone doesn't mean silence.
  func isMuted(_ uid: String) -> Bool { muted(uid) ?? (levels[uid] != nil && (level(uid) ?? 0) < 0.001) }

  func set(_ mute: Bool, on uid: String) {
    if muted(uid) != nil {
      setMuted(uid, mute)
    } else if mute {
      guard !isMuted(uid), let now = level(uid) else { return }
      levels[uid] = now
      setLevel(uid, 0)
    } else {
      restore(uid)
    }
  }

  func setLevel(_ value: Double, on uid: String) {
    levels[uid] = nil
    setLevel(uid, value)
  }

  /// Before EQBar goes, no microphone may be left turned down.
  func restoreLevels() { levels.keys.forEach(restore) }

  private func restore(_ uid: String) {
    if isMuted(uid), let before = levels[uid] { setLevel(uid, before) }
    levels[uid] = nil
  }
}
