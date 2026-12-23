import CSound
import Foundation
import Testing
@testable import EQBarCore

@Suite struct ParserTests {
  let autoEQ = """
  Preamp: -6.3 dB
  Filter 1: ON LSC Fc 105 Hz Gain 6.5 dB Q 0.70
  Filter 2: ON PK Fc 125 Hz Gain -2.7 dB Q 0.55
  Filter 3: ON HSC Fc 10000 Hz Gain -3.1 dB Q 0.70
  Filter 4: OFF PK Fc 3158 Hz Gain -1.8 dB Q 3.67
  """

  @Test func parsesAutoEqParametricFiles() throws {
    let profile = try #require(ParametricEQParser.parse(autoEQ))
    #expect(profile.preampDB == -6.3)
    #expect(profile.bands.count == 4)
    #expect(profile.bands[0].type == .lowShelf)
    #expect(profile.bands[0].frequency == 105)
    #expect(profile.bands[1].gain == -2.7)
    #expect(profile.bands[2].type == .highShelf)
    #expect(profile.bands[3].enabled == false)
  }

  @Test func formatRoundTrips() throws {
    let profile = try #require(ParametricEQParser.parse(autoEQ))
    let again = try #require(ParametricEQParser.parse(ParametricEQParser.format(profile)))
    #expect(again.bands.map(\.type) == profile.bands.map(\.type))
    #expect(again.bands.map(\.frequency) == profile.bands.map(\.frequency))
    #expect(again.preampDB == profile.preampDB)
  }

  @Test func importsEqMacPresetExports() throws {
    let json = #"[{"id":"x","name":"Rock","isDefault":false,"gains":{"global":-2,"bands":[5,4,3,1,0,-1,0,2,3,4]}}]"#
    guard case .presets(let presets)? = EQImport.parse(Data(json.utf8)) else {
      Issue.record("expected presets")
      return
    }
    #expect(presets.count == 1)
    #expect(presets[0].mode == .advanced)
    #expect(presets[0].graphic?.first == 5)
    #expect(presets[0].preampDB == -2)
  }

  @Test func parsesTheAutoEqIndexAndSearches() {
    let index = """
    # Index
    - [Sennheiser HD 600](./oratory1990/over-ear/Sennheiser%20HD%20600) by oratory1990
    - [Sennheiser HD 600](./crinacle/GRAS%2043AG-7%20over-ear/Sennheiser%20HD%20600) by crinacle on GRAS 43AG-7
    - [1MORE Aero (ANC On)](./HypetheSonics/GRAS%20RA0045%20in-ear/1MORE%20Aero%20(ANC%20On)) by HypetheSonics on GRAS RA0045
    - [Apple AirPods Pro 2](./Rtings/in-ear/Apple%20AirPods%20Pro%202) by Rtings
    """
    let entries = AutoEQService.parseIndex(index)
    #expect(entries.count == 4)
    #expect(entries[0].path == "oratory1990/over-ear/Sennheiser%20HD%20600")
    #expect(entries[1].source == "crinacle on GRAS 43AG-7")
    #expect(entries[2].name == "1MORE Aero (ANC On)")
    #expect(AutoEQService.search("hd 600", in: entries).count == 2)
    #expect(AutoEQService.search("airpods pro", in: entries).first?.name == "Apple AirPods Pro 2")
    #expect(AutoEQService.search("zzz", in: entries).isEmpty)
  }
}

@Suite struct SettingsTests {
  @Test func partialFilesKeepDefaults() throws {
    let json = #"{"volume": 0.5, "eq": {"mode": "expert"}, "unknownKey": 1}"#
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    #expect(settings.volume == 0.5)
    #expect(settings.sound.eq.mode == .expert)
    #expect(settings.sound.eq.graphic.count == 10)
    #expect(settings.limiter == true)
  }

  @Test func roundTripsThroughTheStore() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = SettingsStore(directory: directory)
    var settings = AppSettings()
    settings.sound.eq.graphic[3] = 4.5
    settings.shortcuts["toggle"] = Shortcut(keyCode: 14, modifiers: 256, label: "⌘E")
    settings.devices["usb"] = DeviceSetting(name: "DAC")
    settings.profiles = [SoundProfile(name: "Evening", sound: settings.sound)]
    settings.apps["com.apple.Music"] = AppSetting(name: "Music", volume: 0.4)
    settings.sound.space.room = .cathedral
    store.save(settings)
    #expect(store.load() == settings)
  }

  @Test func everyModeProducesBands() {
    var eq = EQSettings()
    eq.mode = .basic
    #expect(eq.bands().count == 3)
    eq.mode = .advanced
    #expect(eq.bands().count == 10)
    eq.mode = .fine
    #expect(eq.bands().count == 31)
    eq.mode = .expert
    #expect(eq.bands().count == EQSettings.defaultExpert.count)
  }

  @Test func builtInPresetsAreWellFormed() {
    for preset in BuiltInPresets.advanced {
      #expect(preset.graphic?.count == 10)
      #expect(preset.isBuiltIn)
      #expect((preset.graphic ?? []).allSatisfy { abs($0) <= 12 })
    }
  }

  @Test func volumeCurve() {
    #expect(EQBarController.volumeGain(0) == 0)
    #expect(EQBarController.volumeGain(1) == 1)
    #expect(abs(EQBarController.volumeGain(2) - pow(10, 12.0 / 20)) < 1e-9)
    #expect(EQBarController.volumeGain(0.5) == 0.25)
  }
}

@Suite struct MigrationTests {
  private let old = """
  {"enabled":false,"limiter":false,"volume":0.62,"balance":0.1,"crossfeed":"light","stereoWidth":1.2,
   "eq":{"enabled":true,"mode":"expert","autoPreamp":true,"expert":[{"type":"peak","frequency":900,"gain":3,"q":1.2}]},
   "spatial":{"enabled":true,"room":3,"roomAmount":11,"angle":15,"personalizedHRTF":true},
   "appVolumes":{"com.apple.Music":{"volume":0.4,"muted":true,"name":"Music"}},
   "userPresets":[{"id":"u1","name":"Mine","mode":"advanced","graphic":[1,2,3,4,5,6,7,8,9,10]}],
   "plugins":[{"id":"5C1E4C3E-0A41-4E9A-9C89-0E4B7F2C11AA","descriptor":{"type":1635083896,"subtype":1919312690,"manufacturer":1634758764,"name":"AUReverb2","manufacturerName":"Apple"},"bypassed":true}]}
  """

  @Test func version1SettingsCarryOver() throws {
    let s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
    #expect(!s.enabled && !s.limiter && s.volume == 0.62 && s.balance == 0.1)
    #expect(s.sound.eq.mode == .expert && s.sound.eq.expert.first?.frequency == 900)
    #expect(s.sound.space.room == .mediumHall && s.sound.space.roomEnabled)
    #expect(abs(s.sound.space.mix - 0.11) < 1e-9 && s.sound.space.crossfeed == 0.2 && s.sound.space.width == 1.2)
    #expect(s.apps["com.apple.Music"] == AppSetting(name: "Music", volume: 0.4, muted: true))
    #expect(s.userPresets.map(\.name) == ["Mine"])
    #expect(s.plugins.first?.descriptor.name == "AUReverb2" && s.plugins.first?.bypassed == true)
  }

  @Test func theOldFileIsKeptAndDamagedOnesDontCrash() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let store = SettingsStore(directory: directory)
    try Data(old.utf8).write(to: store.url)
    #expect(store.load().sound.space.room == .mediumHall)
    #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("settings-1.0.json").path))
    try Data("{\"volume\": 0.5, \"eq\"".utf8).write(to: store.url)
    #expect(store.load() == AppSettings())
    #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("settings-damaged.json").path))
    try Data(#"{"sound": {"space": {"room": "ballroom", "mix": "lots"}}, "volume": 0.3}"#.utf8).write(to: store.url)
    let odd = store.load()
    #expect(odd.volume == 0.3 && odd.sound.space == SpaceSettings())
  }
}

@Suite struct ControllerTests {
  private func controller() -> (EQBarController, URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return (EQBarController(store: SettingsStore(directory: directory)), directory)      // never started: no audio is touched
  }

  @Test func linksBecomeCommands() throws {
    func command(_ s: String) -> Command? { URL(string: s).flatMap(Command.init) }
    #expect(command("eqbar://toggle") == .toggle)
    #expect(command("EQBAR://ON") == .on)
    #expect(command("eqbar://volume?set=60") == .volume(0.6))
    #expect(command("eqbar://volume?set=nan") == nil)
    #expect(command("eqbar://profile?name=Late%20Night") == .profile("Late Night"))
    #expect(command("eqbar://profile/next") == .nextProfile)
    #expect(command("eqbar://mic/mute") == .muteMicrophone)
    #expect(command("eqbar://sleep?minutes=45") == .sleep(45))
    #expect(command("eqbar://record") == nil)
    #expect(command("eqbar://recording/start") == nil)
    #expect(command("https://toggle") == nil)
  }

  @Test func profilesSaveRecallAndNoticeChanges() {
    let (c, directory) = controller()
    defer { try? FileManager.default.removeItem(at: directory) }
    c.updateSound { $0.space.crossfeed = 0.3 }
    c.saveProfile(named: "Evening")
    #expect(c.activeProfile?.name == "Evening" && !c.profileIsModified)
    c.updateSound { $0.space.crossfeed = 0.9 }
    #expect(c.profileIsModified)
    c.saveProfile(named: "Loud")
    #expect(c.perform(.profile("eve")))
    #expect(c.settings.sound.space.crossfeed == 0.3)
    c.nextProfile()
    #expect(c.activeProfile?.name == "Loud")
    c.saveProfile(named: "evening")                       // same name: replaced, not duplicated
    #expect(c.settings.profiles.count == 2)
    c.updateDevice(uid: "dac", name: "DAC") { $0.profileID = c.activeProfile?.id }
    c.deleteProfile(id: c.activeProfile!.id)
    #expect(c.settings.devices["dac"]?.profileID == nil && c.activeProfile == nil)
    #expect(!c.perform(.profile("evening")))
  }

  @Test func profilesTravelBetweenMacs() throws {
    let (c, directory) = controller()
    defer { try? FileManager.default.removeItem(at: directory) }
    c.updateSound { $0.space.room = .plate; $0.impulse.path = "/private/room.wav" }
    c.saveProfile(named: "Plate")
    let data = try c.exportProfile(c.activeProfile!)
    #expect(!String(decoding: data, as: UTF8.self).contains("private"))
    #expect(c.importProfile(data) && c.activeProfile?.name == "Plate 2")
    #expect(!c.importProfile(Data("{}".utf8)) && !c.importProfile(Data("nonsense".utf8)))
  }

  @Test func defaultAppsAreForgotten() {
    let (c, directory) = controller()
    defer { try? FileManager.default.removeItem(at: directory) }
    c.updateApp(key: "x", name: "X") { $0.volume = 0.5 }
    #expect(c.settings.apps.count == 1)
    c.updateApp(key: "x", name: "X") { $0.volume = 1 }
    #expect(c.settings.apps.isEmpty)
  }

  @Test func switchesOnlyToNewlyConnectedChosenDevices() {
    var chosen = DeviceSetting(); chosen.autoSwitch = true
    let rules = ["buds": chosen, "tv": DeviceSetting()]
    #expect(EQBarController.deviceToSwitchTo(before: ["mac"], now: ["mac", "buds"], settings: rules) == "buds")
    #expect(EQBarController.deviceToSwitchTo(before: ["mac", "buds"], now: ["mac", "buds"], settings: rules) == nil)
    #expect(EQBarController.deviceToSwitchTo(before: ["mac"], now: ["mac", "tv"], settings: rules) == nil)
  }

  @Test func sleepFadesOverTheLastHalfMinute() {
    #expect(EQBarController.sleepLevel(remaining: 600) == 1)
    #expect(EQBarController.sleepLevel(remaining: 15) == 0.25)
    #expect(EQBarController.sleepLevel(remaining: 0) == 0)
  }

  @Test func headroomCoversTheFirstSixDecibels() {
    var s = SoundSettings()
    s.eq.mode = .expert
    s.eq.expert = [EQBand(type: .peak, frequency: 100, gain: 4, q: 1)]
    #expect(abs(SoundDesign.headroomDB(s, sampleRate: 48_000) + 4) < 0.05)
    s.eq.expert[0].gain = 12
    #expect(abs(SoundDesign.headroomDB(s, sampleRate: 48_000) + 9) < 0.05)
    // Without the limiter nothing catches the rest, so all of the boost is covered.
    #expect(abs(SoundDesign.headroomDB(s, limiter: false, sampleRate: 48_000) + 12) < 0.05)
    var situation = SoundDesign.Situation(sampleRate: 48_000)
    situation.limiter = false
    let p = SoundDesign.parameters(s, situation)
    #expect(abs(20 * log10(p.pointee.headroom) + 12) < 0.05)
    cs_params_free(p)
    s.eq.autoPreamp = false
    s.eq.preampDB = -2
    #expect(SoundDesign.headroomDB(s, sampleRate: 48_000) == -2)
  }

  @Test func outputChannelsAreFoundAcrossStreams() {
    #expect(TapEngine.pair(in: [2], preferred: (1, 2)) == ChannelPair(leftBuffer: 0, leftChannel: 0, rightBuffer: 0, rightChannel: 1))
    #expect(TapEngine.pair(in: [1, 1], preferred: (1, 2)) == ChannelPair(leftBuffer: 0, leftChannel: 0, rightBuffer: 1, rightChannel: 0))
    #expect(TapEngine.pair(in: [8], preferred: (3, 4)) == ChannelPair(leftBuffer: 0, leftChannel: 2, rightBuffer: 0, rightChannel: 3))
    #expect(TapEngine.pair(in: [1], preferred: (1, 2))?.isMono == true)
    #expect(TapEngine.pair(in: [], preferred: (1, 2)) == nil)
  }

  @Test func importsPerChannelFilters() throws {
    let text = "Preamp: -3 dB\nChannel: L\nFilter 1: ON PK Fc 100 Hz Gain 3 dB Q 1\nChannel: all\nFilter 2: ON PK Fc 200 Hz Gain 2 dB Q 1"
    let profile = try #require(ParametricEQParser.parse(text))
    #expect(profile.bands.map(\.channel) == [.left, .both])
    #expect(ParametricEQParser.parse(ParametricEQParser.format(profile))?.bands.map(\.channel) == [.left, .both])
  }
}

@Suite struct VolumeKeyTests {
  typealias C = EQBarController

  @Test func hardwareVolumeBelowMaximumStaysWithMacOS() {
    #expect(C.resolveVolumeKey(.up(fine: false), volume: 1, muted: false, hardwareVolume: 0.5, hardwareMuted: false) == nil)
    #expect(C.resolveVolumeKey(.down(fine: false), volume: 1, muted: false, hardwareVolume: 0.5, hardwareMuted: false) == nil)
    #expect(C.resolveVolumeKey(.mute, volume: 1, muted: false, hardwareVolume: 0.5, hardwareMuted: false) == nil)
  }

  @Test func volumeUpAtHardwareMaximumBoosts() throws {
    let r = try #require(C.resolveVolumeKey(.up(fine: false), volume: 1, muted: false, hardwareVolume: 1, hardwareMuted: false))
    #expect(r.volume == 1 + 1.0 / 16)
    #expect(r.muted == false)
    // A muted device gets unmuted by macOS first.
    #expect(C.resolveVolumeKey(.up(fine: false), volume: 1, muted: false, hardwareVolume: 1, hardwareMuted: true) == nil)
  }

  @Test func volumeDownLeavesBoostThenHandsBack() throws {
    let r = try #require(C.resolveVolumeKey(.down(fine: false), volume: 1.0625, muted: false, hardwareVolume: 1, hardwareMuted: false))
    #expect(r.volume == 1)
    #expect(C.resolveVolumeKey(.down(fine: false), volume: 1, muted: false, hardwareVolume: 1, hardwareMuted: false) == nil)
  }

  @Test func boostIsCappedAndFineStepsWork() throws {
    let top = try #require(C.resolveVolumeKey(.up(fine: false), volume: 2, muted: false, hardwareVolume: 1, hardwareMuted: false))
    #expect(top.volume == 2)
    let fine = try #require(C.resolveVolumeKey(.up(fine: true), volume: 1, muted: false, hardwareVolume: 1, hardwareMuted: false))
    #expect(fine.volume == 1 + 1.0 / 64)
  }

  @Test func outputsWithoutVolumeAreFullyControlled() throws {
    let down = try #require(C.resolveVolumeKey(.down(fine: false), volume: 0.5, muted: false, hardwareVolume: nil, hardwareMuted: false))
    #expect(down.volume == 0.4375)
    let floor = try #require(C.resolveVolumeKey(.down(fine: false), volume: 0, muted: false, hardwareVolume: nil, hardwareMuted: false))
    #expect(floor.volume == 0)
    let mute = try #require(C.resolveVolumeKey(.mute, volume: 0.5, muted: false, hardwareVolume: nil, hardwareMuted: false))
    #expect(mute.muted && mute.volume == 0.5)
    let up = try #require(C.resolveVolumeKey(.up(fine: false), volume: 0.5, muted: true, hardwareVolume: nil, hardwareMuted: false))
    #expect(up.volume == 0.5625 && !up.muted)
  }
}

@Suite struct UnifiedVolumeTests {
  @Test func devicesWithVolumeOnlyGetBoostFromEQBar() {
    // 0–100% is the device's own volume, so EQBar applies no attenuation of its own…
    #expect(EQBarController.softwareGain(volume: 0.3, deviceHasVolume: true) == 1)
    #expect(EQBarController.softwareGain(volume: 1, deviceHasVolume: true) == 1)
    // …and only the boost above it.
    #expect(abs(EQBarController.softwareGain(volume: 1.5, deviceHasVolume: true) - pow(10, 6.0 / 20)) < 1e-9)
  }

  @Test func outputsWithoutVolumeUseEQBarsCurve() {
    #expect(EQBarController.softwareGain(volume: 0.5, deviceHasVolume: false) == 0.25)
    #expect(EQBarController.softwareGain(volume: 0, deviceHasVolume: false) == 0)
  }
}

@Suite struct RateMatcherTests {
  private final class Bench {
    var rates: [String: Double], writes: [String] = [], jittery: Set<String> = []
    let supported: [String: [ClosedRange<Double>]]
    init(_ devices: [String: (now: Double, can: [Double])]) {
      rates = devices.mapValues(\.now)
      supported = devices.mapValues { $0.can.map { $0...$0 } }
    }
    lazy var matcher = RateMatcher(read: { [unowned self] in self.rates[$0] ?? 0 },
                                   write: { [unowned self] in self.writes.append("\($0) \(Int($1))"); if self.rates[$0] != nil { self.rates[$0] = $1 } },
                                   supported: { [unowned self] in self.supported[$0] ?? [] },
                                   steady: { [unowned self] in !self.jittery.contains($0) })
  }

  @Test func onlyTheExtraDeviceChangesAndGoesBack() {
    let b = Bench(["dac": (96_000, [48_000, 96_000]), "tv": (48_000, [48_000, 96_000])])
    #expect(b.matcher.match(main: "dac", extras: ["tv"]) == ["tv"])
    #expect(b.rates == ["dac": 96_000, "tv": 96_000])
    #expect(b.matcher.match(main: "dac", extras: ["tv"]) == ["tv"])       // again: nothing to do, nothing forgotten
    #expect(b.writes.count == 1)
    b.matcher.giveBack(except: ["dac", "tv"])
    #expect(b.rates["tv"] == 96_000)
    b.matcher.giveBack()
    #expect(b.rates == ["dac": 96_000, "tv": 48_000])
  }

  @Test func theBestSharedRateWinsWhenTheMainOneDoesntFit() {
    let b = Bench(["dac": (192_000, [44_100, 48_000, 96_000, 192_000]), "buds": (48_000, [44_100, 48_000])])
    #expect(b.matcher.match(main: "dac", extras: ["buds"]) == ["buds"])
    #expect(b.rates == ["dac": 48_000, "buds": 48_000])
    b.matcher.giveBack()
    #expect(b.rates["dac"] == 192_000)
  }

  @Test func aRateYouPickYourselfIsKept() {
    let b = Bench(["dac": (96_000, [48_000, 96_000, 192_000]), "tv": (48_000, [48_000, 96_000, 192_000])])
    _ = b.matcher.match(main: "dac", extras: ["tv"])
    b.rates["tv"] = 192_000
    b.matcher.giveBack()
    #expect(b.rates["tv"] == 192_000)
    b.rates["dac"] = 192_000
    #expect(b.matcher.match(main: "dac", extras: ["tv"]) == ["tv"])
    b.matcher.giveBack()
    #expect(b.rates == ["dac": 192_000, "tv": 192_000])
  }

  @Test func aDeviceThatChangesLateStillGoesBack() {
    var rates = ["dac": 96_000.0, "tv": 44_100.0], late: [String: Double] = [:]
    let matcher = RateMatcher(read: { rates[$0] ?? 0 }, write: { late[$0] = $1 }, supported: { _ in [44_100...44_100, 96_000...96_000] }, steady: { _ in true })
    #expect(matcher.match(main: "dac", extras: ["tv"]) == [])      // too slow to join this time
    rates.merge(late) { $1 }
    #expect(rates["tv"] == 96_000)
    matcher.giveBack()
    #expect(late["tv"] == 44_100)
  }

  @Test func ratesAreGivenBackAfterACrash() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: file) }
    var rates = ["dac": 96_000.0, "tv": 44_100.0]
    func matcher() -> RateMatcher {
      RateMatcher(read: { rates[$0] ?? 0 }, write: { if rates[$0] != nil { rates[$0] = $1 } }, supported: { _ in [44_100...44_100, 96_000...96_000] },
                  steady: { _ in true }, file: file)
    }
    #expect(matcher().match(main: "dac", extras: ["tv"]) == ["tv"])
    rates["tv"] = nil                                              // unplugged, and EQBar gone without cleaning up
    matcher().giveBack()
    rates["tv"] = 96_000                                           // back again
    matcher().giveBack()
    #expect(rates == ["dac": 96_000, "tv": 44_100])
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  @Test func aDeviceWithNoSharedRateStaysOut() {
    let b = Bench(["dac": (96_000, [96_000]), "phone": (8_000, [8_000]), "tv": (48_000, [48_000, 96_000])])
    #expect(b.matcher.match(main: "dac", extras: ["phone", "tv"]) == ["tv"])
    #expect(b.rates == ["dac": 96_000, "phone": 8_000, "tv": 96_000])
    #expect(b.matcher.match(main: "dac", extras: ["gone"]) == [])
    b.jittery = ["tv"]
    #expect(b.matcher.match(main: "dac", extras: ["tv"]) == [])
  }
}
