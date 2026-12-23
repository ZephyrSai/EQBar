import Foundation

/// What `eqbar://` links can do, for Shortcuts, Raycast, Stream Deck and scripts.
///
///   eqbar://on   off   toggle   compare   mute   unmute   mic/mute   mic/unmute   mic/toggle
///   eqbar://volume?set=60          percent, up to 200
///   eqbar://profile?name=Evening   eqbar://profile/next
///   eqbar://preset?name=Rock       eqbar://output?name=AirPods     eqbar://output/next
///   eqbar://sleep?minutes=45       (0 cancels)
///
/// Links can come from anywhere, web pages included, so none of them can record, install or delete anything.
public enum Command: Equatable {
  case on, off, toggle, compare, nextProfile, nextOutput
  case mute(Bool)
  case microphone(Bool?)
  case volume(Double)
  case profile(String), preset(String), output(String)
  case sleep(Double)

  public init?(url: URL) {
    guard url.scheme?.lowercased() == "eqbar", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    let path = ([parts.host ?? ""] + parts.path.split(separator: "/").map(String.init)).filter { !$0.isEmpty }.map { $0.lowercased() }
    func value(_ name: String) -> String? {
      parts.queryItems?.first { $0.name.lowercased() == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }
    switch path {
    case ["on"]: self = .on
    case ["off"]: self = .off
    case ["toggle"]: self = .toggle
    case ["compare"]: self = .compare
    case ["mute"]: self = .mute(true)
    case ["unmute"]: self = .mute(false)
    case ["mic", "mute"]: self = .microphone(true)
    case ["mic", "unmute"]: self = .microphone(false)
    case ["mic", "toggle"]: self = .microphone(nil)
    case ["profile", "next"]: self = .nextProfile
    case ["output", "next"]: self = .nextOutput
    case ["volume"]:
      guard let percent = value("set").flatMap(Double.init), percent.isFinite else { return nil }
      self = .volume(min(200, max(0, percent)) / 100)
    case ["sleep"]:
      guard let minutes = value("minutes").flatMap(Double.init), minutes.isFinite else { return nil }
      self = .sleep(min(720, max(0, minutes)))
    case ["profile"]: guard let name = value("name") else { return nil }; self = .profile(name)
    case ["preset"]: guard let name = value("name") else { return nil }; self = .preset(name)
    case ["output"]: guard let name = value("name") else { return nil }; self = .output(name)
    default: return nil
    }
  }
}

extension EQBarController {
  /// Exact name first, then the first that starts with it, then the first that contains it.
  static func match<T>(_ name: String, in items: [T], by key: (T) -> String) -> T? {
    let wanted = name.lowercased()
    return items.first { key($0).lowercased() == wanted }
      ?? items.first { key($0).lowercased().hasPrefix(wanted) }
      ?? items.first { key($0).lowercased().contains(wanted) }
  }

  @discardableResult
  public func perform(_ command: Command) -> Bool {
    switch command {
    case .on: setEnabled(true)
    case .off: setEnabled(false)
    case .toggle: setEnabled(!settings.enabled)
    case .compare: comparing.toggle()
    case .nextProfile: nextProfile()
    case .nextOutput: nextOutput()
    case .mute(let muted): setMuted(muted)
    case .microphone(let muted): setMicrophoneMuted(muted ?? !microphoneMuted)
    case .volume(let volume): setVolume(volume)
    case .sleep(let minutes): minutes > 0 ? startSleep(minutes: minutes) : wake()
    case .profile(let name):
      guard let profile = Self.match(name, in: settings.profiles, by: \.name) else { return false }
      applyProfile(id: profile.id)
    case .preset(let name):
      let all = EQMode.allCases.flatMap { presets(for: $0) }
      guard let preset = Self.match(name, in: all, by: \.name) else { return false }
      applyPreset(preset)
    case .output(let name):
      guard let device = Self.match(name, in: outputDevices(), by: \.name) else { return false }
      selectOutput(device.id)
    }
    return true
  }
}
