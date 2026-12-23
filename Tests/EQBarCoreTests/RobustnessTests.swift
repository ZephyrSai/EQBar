import CSound
import Foundation
import Testing
@testable import EQBarCore

/// Damaged files, odd numbers, devices that come and go: nothing may silence, blast or lose anything.
@Suite struct RobustnessTests {
  private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

  private func controller(_ change: (inout AppSettings) -> Void = { _ in }) -> EQBarController {
    let c = EQBarController(store: SettingsStore(directory: folder()))      // never started: no audio is touched
    c.update(change)
    return c
  }

  // MARK: Numbers

  @Test(arguments: ["nan", "inf", "-inf", "1e300", "100000", "-100000"])
  func filterFilesCantCarryHarmfulNumbers(_ number: String) throws {
    let text = """
      Preamp: \(number) dB
      Filter 1: ON PK Fc 1000 Hz Gain \(number) dB Q \(number)
      Filter 2: ON LSC Fc \(number) Hz Gain 3 dB Q 0.7
      Filter 3: ON PK Fc 200 Hz Gain 2 dB Q 1
      """
    let json = #"{"preamp": "\#(number)", "bands": [{"frequency": 100, "gain": "\#(number)", "q": "\#(number)"}]}"#
    guard case .profile(let fromJSON)? = EQImport.parse(Data(json.utf8)) else { Issue.record("not read"); return }
    for profile in [try #require(ParametricEQParser.parse(text)), fromJSON] {
      #expect(profile.preampDB.isFinite && profile.preampDB <= 12 && profile.preampDB >= -40)
      for band in profile.bands {
        #expect(band.gain.isFinite && abs(band.gain) <= 30 && band.q.isFinite && band.q > 0 && band.frequency.isFinite && band.frequency > 0)
      }
      _ = try JSONEncoder().encode(profile)                // or the settings could no longer be saved
    }
  }

  @Test func oddNumbersInTheSettingsAreBroughtIntoRange() throws {
    let text = """
      {"volume": 40, "balance": -9, "duckingDepth": 900,
       "apps": {"x": {"volume": 77, "eq": [900,0,0,0,0,0,0,0,0,0]}},
       "devices": {"d": {"delay": 1e18, "trim": 500}},
       "sound": {"eq": {"graphic": [500,0,0,0,0,0,0,0,0,0], "preampDB": 300, "autoPreamp": false, "expert": [{"gain": 1e9, "q": -5, "frequency": 1e12}]},
                 "bass": {"enabled": true, "strength": 1e7}, "headphone": {"strength": 1e9}, "level": {"target": 200, "lowVolumeStrength": 1e9}}}
      """
    let s = try JSONDecoder().decode(AppSettings.self, from: Data(text.utf8))
    #expect(s.volume == 2 && s.balance == -1 && s.duckingDepth == 60)
    #expect(s.apps["x"]?.volume == 1.5 && s.apps["x"]?.eq.first == 24)
    #expect(s.devices["d"]?.delay == 500 && s.devices["d"]?.trim == 12)
    #expect(s.sound.eq.graphic[0] == 24 && s.sound.eq.preampDB == 12)
    #expect(s.sound.eq.expert[0].gain == 30 && s.sound.eq.expert[0].q == 0.05)
    #expect(s.sound.bass.strength == 1.5 && s.sound.headphone.strength == 1.5 && s.sound.level.target == -8 && s.sound.level.lowVolumeStrength == 1)
  }

  // MARK: Lists

  @Test func oneUnreadableEntryDoesntTakeTheOthersAlong() throws {
    let directory = folder(), store = SettingsStore(directory: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let good = "3F2504E0-4F89-11D3-9A0C-0305E82C3301"
    let text = """
      {"sound": {}, "userPresets": [{"id": "a", "name": "A", "mode": "advanced"}, {"id": "b", "name": "B", "mode": "holographic"}, {"id": "c", "name": "C", "mode": "expert"}],
       "profiles": [{"id": "\(good)", "name": "Evening", "sound": {}}, {"id": "broken", "name": "Morning", "sound": {}}],
       "apps": {"x": {"volume": 0.5}, "y": 3}, "alsoPlayOn": ["tv", 5], "shortcuts": {"menu": {}, "toggle": {"keyCode": 1, "modifiers": 2, "label": "x"}}}
      """
    try Data(text.utf8).write(to: store.url)
    let s = store.load()
    #expect(s.userPresets.map(\.name) == ["A", "C"] && s.profiles.map(\.name) == ["Evening"])
    #expect(s.apps.keys.sorted() == ["x"] && s.alsoPlayOn == ["tv"] && s.shortcuts.keys.sorted() == ["toggle"])
    // What couldn't be read is still on disk after the next save.
    store.save(s)
    #expect(try Data(contentsOf: directory.appendingPathComponent("settings-partly-read.json")) == Data(text.utf8))
    #expect(store.load() == s)
  }

  @Test func onlySixtyFourBandsAreTaken() {
    let c = controller(), bands = (1...80).map { EQBand(frequency: Double($0) * 100, gain: 1) }
    c.applyParametric(ParametricProfile(preampDB: 0, bands: bands), name: "Many")
    #expect(c.settings.sound.eq.expert.count == 64 && c.notice != nil)
    c.applyHeadphone(ParametricProfile(preampDB: 0, bands: bands), name: "Many", source: "File")
    #expect(c.settings.sound.headphone.bands().count == 64)
  }

  // MARK: Sleep timer

  @Test func soundComesBackAfterTheSleepTimer() {
    let c = controller()
    c.asleep = true
    c.setEnabled(false)
    #expect(!c.asleep)
    c.asleep = true
    c.setEnabled(true)
    #expect(!c.asleep)
    c.asleep = true
    c.setMuted(true)
    #expect(c.asleep)
    c.setMuted(false)
    #expect(!c.asleep)
    // Turning the volume down in bed doesn't cancel the timer.
    c.startSleep(minutes: 10)
    c.setVolume(0.3)
    #expect(c.sleepEnds != nil)
    c.setEnabled(false)
    #expect(c.sleepEnds == nil)
  }

  // MARK: Volume

  @Test func everyOutputKeepsItsOwnVolumeAndBoostStaysBehind() {
    let c = controller()
    c.outputDeviceUID = "tv"; c.outputHasHardwareVolume = false
    c.volumeFollowsOutput()
    c.setVolume(0.2)
    c.outputDeviceUID = "buds"; c.outputHasHardwareVolume = true
    c.volumeFollowsOutput()
    c.update { $0.volume = 0.8 }                    // what the earbuds report
    c.outputDeviceUID = "tv"; c.outputHasHardwareVolume = false
    c.volumeFollowsOutput()
    #expect(c.settings.volume == 0.2)
    c.setVolume(1.7)
    c.outputDeviceUID = "dac"; c.outputHasHardwareVolume = true
    c.volumeFollowsOutput()
    #expect(c.settings.volume == 1)                 // no boost on a device that never asked for it
    c.outputDeviceUID = "tv"; c.outputHasHardwareVolume = false
    c.volumeFollowsOutput()
    #expect(c.settings.volume == 1)
    // A new output without a volume of its own starts where the slider was.
    c.update { $0.volume = 0.4 }
    c.outputDeviceUID = "projector"
    c.volumeFollowsOutput()
    #expect(c.settings.volume == 0.4)
  }

  // MARK: Microphone

  @Test func theMicrophoneNeverLooksMutedWhileItIsLive() {
    var levels = ["a": 0.7, "b": 0.4], muted = ["c": false]
    let mic = MicrophoneMute(level: { levels[$0] }, setLevel: { levels[$0] = $1 }, muted: { muted[$0] }, setMuted: { muted[$0] = $1 })
    mic.set(true, on: "a")
    #expect(mic.isMuted("a") && levels["a"] == 0)
    #expect(!mic.isMuted("b"))
    mic.set(true, on: "b")
    mic.set(false, on: "b")
    #expect(levels == ["a": 0, "b": 0.4])
    mic.set(true, on: "c")
    #expect(mic.isMuted("c") && muted["c"] == true)
    mic.restoreLevels()
    #expect(levels == ["a": 0.7, "b": 0.4] && !mic.isMuted("a"))
  }

  // MARK: Unsaved sound

  @Test func soundThatWasNeverSavedCanBeBroughtBack() {
    let c = controller()
    c.saveProfile(named: "Plain")
    c.updateSound { $0.space.crossfeed = 0.7 }
    #expect(c.settings.previousSound == nil)
    c.perform(.profile("Plain"))
    #expect(c.settings.sound.space.crossfeed == 0 && c.settings.previousSound?.space.crossfeed == 0.7)
    c.restorePreviousSound()
    #expect(c.settings.sound.space.crossfeed == 0.7 && c.activeProfile?.name == "Plain")
    // Trying one preset after another keeps the hand-made equalizer, not the last preset.
    c.updateEQ { $0.graphic[0] = 7 }
    c.perform(.preset("Rock"))
    c.perform(.preset("Jazz"))
    c.restorePreviousSound()
    #expect(c.settings.sound.eq.graphic[0] == 7)
  }

  // MARK: Links

  @Test func linksCantBlastOrListen() {
    func command(_ s: String) -> Command? { URL(string: s).flatMap(Command.init) }
    #expect(command("eqbar://volume?set=900") == .volume(1))
    #expect(command("eqbar://mic/unmute") == nil && command("eqbar://mic/toggle") == nil)
    #expect(command("eqbar://mic/mute") == .muteMicrophone)
  }

  // MARK: Impulse files

  @Test func filesWithTheSameNameStayApart() throws {
    let source = folder(), c = controller()
    defer { try? FileManager.default.removeItem(at: source) }
    var copies: [String] = []
    for (i, content) in ["one", "two", "one"].enumerated() {
      let url = source.appendingPathComponent("\(i)/room.wav")
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(content.utf8).write(to: url)
      c.chooseImpulse(url)
      copies.append(c.settings.sound.impulse.path)
      #expect(c.settings.sound.impulse.name == "room")
    }
    #expect(copies[0] != copies[1] && copies[0] == copies[2])
    #expect(try String(contentsOfFile: copies[0], encoding: .utf8) == "one")
    #expect(try String(contentsOfFile: copies[1], encoding: .utf8) == "two")
  }
}
