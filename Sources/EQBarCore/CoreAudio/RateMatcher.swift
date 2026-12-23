import CoreAudio
import Foundation

/// Devices can only play the same thing together at one sample rate; Core Audio doesn't see to that itself.
/// Changes as few devices as possible, remembers how they were and puts them back.
/// Used from one queue only.
final class RateMatcher {
  private struct Loan: Codable, Equatable { var original: Double, set: Double }
  /// On disk too, so a crash or a forced quit doesn't leave a device at a borrowed rate.
  private var loans: [String: Loan] = [:] { didSet { if loans != oldValue { save() } } }
  private let file: URL?
  private let read: (String) -> Double
  private let write: (String, Double) -> Void
  private let supported: (String) -> [ClosedRange<Double>]
  private let steady: (String) -> Bool

  init(read: @escaping (String) -> Double = { Devices.id(uid: $0).map(Devices.nominalSampleRate) ?? 0 },
       write: @escaping (String, Double) -> Void = RateMatcher.setRate,
       supported: @escaping (String) -> [ClosedRange<Double>] = { Devices.id(uid: $0).map(Devices.supportedRates) ?? [] },
       steady: @escaping (String) -> Bool = { Devices.id(uid: $0).map(Devices.canPlayAlong) ?? false }, file: URL? = nil) {
    self.read = read
    self.write = write
    self.supported = supported
    self.steady = steady
    self.file = file
    if let file, let data = try? Data(contentsOf: file) { loans = (try? JSONDecoder().decode([String: Loan].self, from: data)) ?? [:] }
  }

  private func save() {
    guard let file else { return }
    if loans.isEmpty {
      try? FileManager.default.removeItem(at: file)
    } else {
      try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? JSONEncoder().encode(loans).write(to: file, options: .atomic)
    }
  }

  static let rates = [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000]

  /// The rate for a group: the main device's own if everyone can do it, else the best one they share.
  static func plan(wish: Double, supported: [[ClosedRange<Double>]]) -> Double? {
    func all(_ rate: Double) -> Bool { supported.allSatisfy { $0.contains { $0.contains(rate) } } }
    if all(wish) { return wish }
    let shared = rates.filter(all)
    return shared.last { $0 <= wish } ?? shared.first
  }

  /// What a device was set to before EQBar changed it. A rate someone picked since then counts instead.
  private func ownRate(_ uid: String) -> Double {
    let now = read(uid)
    if let loan = loans[uid], loan.set == now { return loan.original }
    loans[uid] = nil
    return now
  }

  /// Brings the devices to one rate. Returns the extra devices that can take part.
  func match(main: String, extras: [String]) -> [String] {
    guard !extras.isEmpty, steady(main) else { return [] }
    let wish = ownRate(main), mainRates = supported(main)
    // Leave out a device that can't take part, not the whole group.
    var joining = extras.filter { steady($0) && Self.plan(wish: wish, supported: [mainRates, supported($0)]) != nil }
    while !joining.isEmpty {
      if let rate = Self.plan(wish: wish, supported: [mainRates] + joining.map(supported)) {
        for uid in [main] + joining {
          let own = ownRate(uid)
          loans[uid] = own != rate ? Loan(original: own, set: rate) : nil      // first: the device may take its time
          if read(uid) != rate { write(uid, rate) }
        }
        return joining.filter { read($0) == read(main) }
      }
      joining.removeLast()
    }
    return []
  }

  /// Puts back every device that no longer plays along, unless its rate was changed by someone else since.
  func giveBack(except inUse: Set<String> = []) {
    for (uid, loan) in loans where !inUse.contains(uid) {
      let now = read(uid)
      if now == 0 { continue }                       // unplugged: its turn comes when it's back
      // Still at its own rate: the change may be on its way, so ask for the old one again.
      if now == loan.set || now == loan.original { write(uid, loan.original) }
      loans[uid] = nil
    }
  }

  /// Devices change rate in their own time; wait until this one has.
  static func setRate(_ uid: String, _ rate: Double) {
    guard let id = Devices.id(uid: uid) else { return }
    try? AudioObject.set(id, .init(kAudioDevicePropertyNominalSampleRate), Float64(rate))
    for _ in 0..<50 where Devices.nominalSampleRate(id) != rate { usleep(20_000) }
    usleep(60_000)
  }
}
