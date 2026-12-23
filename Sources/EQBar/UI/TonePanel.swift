import AppKit
import EQBarCore

/// Bass, character and levels.
final class TonePanel: NSStackView, PanelContent {
  private let controller: EQBarController
  private weak var host: PanelHost?

  private var bassSwitch: NSSwitch!
  private var curves: NSSegmentedControl!
  private let curveView = CurveView(width: UI.cardWidth, height: 64)
  private var summary: NSTextField!
  private var strength: SliderRow!, warmth: SliderRow!
  private var custom: [SliderRow] = []
  private var clarity: SliderRow!, voice: SliderRow!, tube: SliderRow!
  private var lowSwitch: NSSwitch!, levelSwitch: NSSwitch!
  private var low: SliderRow!, target: SliderRow!, night: SliderRow!
  private var shownCurve: BassCurve?

  init(controller: EQBarController, host: PanelHost) {
    self.controller = controller
    self.host = host
    super.init(frame: .zero)
    orientation = .vertical
    alignment = .leading
    spacing = 8
    build()
    refresh()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  private func bass(_ body: @escaping (inout BassSettings) -> Void) { controller.updateSound { body(&$0.bass) } }

  private func build() {
    bassSwitch = UI.toggle(false) { [weak self] on in self?.bass { $0.enabled = on } }
    curves = UI.segmented(BassCurve.allCases.map(\.title), selected: 0) { [weak self] i in
      self?.bass { $0.curve = BassCurve.allCases[i]; $0.enabled = true }
    }
    curves.segmentDistribution = .fillEqually
    summary = UI.label("", size: 10)
    strength = SliderRow("Strength", 0.25...1.5, reset: 0.7, tooltip: "How much of the curve is applied", format: UI.percent) { [weak self] v in
      self?.bass { $0.strength = v; $0.enabled = true }
    }
    warmth = SliderRow("Warmth", 0...1, reset: 0.25, tooltip: "Adds soft overtones to low notes, so small speakers and earbuds can carry them", format: UI.percent) { [weak self] v in
      self?.bass { $0.warmth = v; $0.enabled = true }
    }
    func row(_ title: String, _ range: ClosedRange<Double>, _ reset: Double, _ tip: String, _ format: @escaping (Double) -> String,
             _ key: WritableKeyPath<CustomBass, Double>) -> SliderRow {
      SliderRow(title, range, reset: reset, tooltip: tip, format: format) { [weak self] v in self?.bass { $0.custom[keyPath: key] = v } }
    }
    let hz: (Double) -> String = { String(format: "%.0f Hz", $0) }
    custom = [row("Deep bass", -6...14, 9.5, "The lowest notes, felt more than heard", UI.formatDB, \.sub),
              row("Punch", -6...12, 3, "Kick drums and bass guitar", UI.formatDB, \.punch),
              row("Upper bass", -6...6, -1, "Less here keeps voices clear", UI.formatDB, \.upper),
              row("Centre", 40...140, 65, "Where the punch sits", hz, \.centre),
              row("Rumble filter", 10...35, 12, "Removes what's too low to hear and only wastes power", hz, \.subsonic)]
    addArrangedSubview(Card([UI.cardRow([UI.symbol("waveform.path"), UI.title("Bass"), UI.spacer(), bassSwitch]),
                             UI.fill(curves, UI.cardWidth), curveView, summary, strength, warmth] + custom))

    func amount(_ title: String, _ tip: String, _ key: WritableKeyPath<SoundSettings, Double>) -> SliderRow {
      SliderRow(title, 0...1, reset: 0, tooltip: tip, format: { $0 < 0.005 ? "Off" : UI.percent($0) }) { [weak self] v in
        self?.controller.updateSound { $0[keyPath: key] = v }
      }
    }
    clarity = amount("Clarity", "Brings out attacks and detail without making everything brighter", \.tone.clarity)
    voice = amount("Voice", "Speech and singing step forward, for films, calls and podcasts", \.tone.voice)
    tube = amount("Tube", "The soft, rounded colour of a valve amplifier", \.tone.tube)
    addArrangedSubview(Card([UI.cardRow([UI.symbol("sparkles"), UI.title("Character")]), clarity, voice, tube]))

    lowSwitch = UI.toggle(false) { [weak self] on in self?.controller.updateSound { $0.level.lowVolume = on } }
    low = SliderRow("Full when quiet", 0...1, reset: 0.6, tooltip: "Our ears lose bass and treble when music is quiet. This adds back exactly that much as you turn down.",
                    format: UI.percent) { [weak self] v in self?.controller.updateSound { $0.level.lowVolumeStrength = v; $0.level.lowVolume = true } }
    levelSwitch = UI.toggle(false) { [weak self] on in self?.controller.updateSound { $0.level.autoLevel = on } }
    target = SliderRow("Even loudness", -28 ... -8, reset: -16, tooltip: "Quiet and loud tracks, videos and ads play at about the same loudness. −16 suits most listening.",
                       format: { String(format: "%.0f LUFS", $0).replacingOccurrences(of: "-", with: "−") }) { [weak self] v in
      self?.controller.updateSound { $0.level.target = v.rounded(); $0.level.autoLevel = true }
    }
    night = SliderRow("Night mode", 0...1, reset: 0, tooltip: "Whispers come up and explosions go down",
                      format: { $0 < 0.005 ? "Off" : UI.percent($0) }) { [weak self] v in self?.controller.updateSound { $0.level.night = v } }
    addArrangedSubview(Card([UI.cardRow([UI.symbol("speaker.wave.2"), UI.title("Loudness")]),
                             withSwitch(low, lowSwitch), withSwitch(target, levelSwitch), night]))
  }

  private func withSwitch(_ row: SliderRow, _ toggle: NSSwitch) -> NSView {
    row.fit(UI.cardWidth - 34)
    return UI.cardRow([row, toggle])
  }

  func refresh() {
    let s = controller.settings.sound, b = s.bass
    bassSwitch.state = b.enabled ? .on : .off
    curves.selectedSegment = BassCurve.allCases.firstIndex(of: b.curve) ?? 0
    summary.stringValue = b.curve.summary
    curveView.bands = b.curve.bands(strength: b.strength, custom: b.custom)
    curveView.active = b.enabled
    strength.set(b.strength, enabled: b.enabled)
    warmth.set(b.warmth, enabled: b.enabled)
    for (row, value) in zip(custom, [b.custom.sub, b.custom.punch, b.custom.upper, b.custom.centre, b.custom.subsonic]) {
      row.set(value, enabled: b.enabled)
    }
    if shownCurve != b.curve {
      shownCurve = b.curve
      custom.forEach { $0.isHidden = b.curve != .custom }
      host?.layoutChanged()
    }
    clarity.set(s.tone.clarity)
    voice.set(s.tone.voice)
    tube.set(s.tone.tube)
    lowSwitch.state = s.level.lowVolume ? .on : .off
    low.set(s.level.lowVolumeStrength, enabled: s.level.lowVolume)
    levelSwitch.state = s.level.autoLevel ? .on : .off
    target.set(s.level.target, enabled: s.level.autoLevel)
    night.set(s.level.night)
  }
}

/// Crossfeed, width and rooms.
final class SpacePanel: NSStackView, PanelContent {
  private let controller: EQBarController
  private let picture = SpaceView(width: UI.contentWidth, height: 128)
  private var crossfeed: SliderRow!, width: SliderRow!, mix: SliderRow!, warmth: SliderRow!
  private var mono: NSButton!, roomSwitch: NSSwitch!
  private var rooms: [NSSegmentedControl] = []

  init(controller: EQBarController, host: PanelHost) {
    self.controller = controller
    super.init(frame: .zero)
    orientation = .vertical
    alignment = .leading
    spacing = 8
    build()
    refresh()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  private func space(_ body: @escaping (inout SpaceSettings) -> Void) { controller.updateSound { body(&$0.space) } }

  private func build() {
    addArrangedSubview(picture)
    crossfeed = SliderRow("Crossfeed", 0...1, reset: 0, tooltip: "Lets each ear hear a little of the other side, like speakers do. Easier on the ears with headphones; voices stay exactly as they were.",
                          format: { $0 < 0.005 ? "Off" : UI.percent($0) }) { [weak self] v in self?.space { $0.crossfeed = v } }
    width = SliderRow("Width", 0.5...1.6, reset: 1, tooltip: "Narrower or wider stereo", format: UI.percent) { [weak self] v in self?.space { $0.width = v } }
    mono = UI.checkbox("Mono", on: false) { [weak self] on in self?.space { $0.mono = on } }
    mono.toolTip = "The same sound in both ears"
    addArrangedSubview(Card([UI.cardRow([UI.symbol("person.wave.2"), UI.title("Stereo"), UI.spacer(), mono]), crossfeed, width]))

    roomSwitch = UI.toggle(false) { [weak self] on in self?.space { $0.roomEnabled = on } }
    rooms = (0..<3).map { row in
      let control = UI.segmented(Room.allCases[row * 3..<row * 3 + 3].map(\.title), selected: -1) { [weak self] i in
        self?.space { $0.room = Room.allCases[row * 3 + i]; $0.roomEnabled = true }
      }
      control.segmentDistribution = .fillEqually
      return control
    }
    mix = SliderRow("Amount", 0...1, reset: 0.25, tooltip: "How much of the room you hear. The original sound always stays in front.", format: UI.percent) { [weak self] v in
      self?.space { $0.mix = v; $0.roomEnabled = true }
    }
    warmth = SliderRow("Softness", 0...1, reset: 0.45, tooltip: "Bare walls at the left, curtains and carpets at the right", format: UI.percent) { [weak self] v in
      self?.space { $0.warmth = v; $0.roomEnabled = true }
    }
    let choices = UI.column(rooms.map { UI.fill($0, UI.cardWidth) }, spacing: 5)
    addArrangedSubview(Card([UI.cardRow([UI.symbol("cube.transparent"), UI.title("Room"), UI.spacer(), roomSwitch]), choices, mix, warmth]))
  }

  func refresh() {
    let s = controller.settings.sound.space
    picture.space = s
    crossfeed.set(s.crossfeed, enabled: !s.mono)
    width.set(s.width, enabled: !s.mono)
    mono.state = s.mono ? .on : .off
    roomSwitch.state = s.roomEnabled ? .on : .off
    let index = Room.allCases.firstIndex(of: s.room) ?? 0
    for (row, control) in rooms.enumerated() { control.selectedSegment = index / 3 == row ? index % 3 : -1 }
    mix.set(s.mix, enabled: s.roomEnabled)
    warmth.set(s.warmth, enabled: s.roomEnabled)
  }
}
