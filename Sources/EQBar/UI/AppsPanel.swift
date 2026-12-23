import AppKit
import EQBarCore

/// Volume, equalizer and output for each app. Polls the audio process list only while visible.
final class AppsPanel: NSStackView, PanelContent {
  private let controller: EQBarController
  private weak var host: PanelHost?
  private let rows = NSStackView()
  private let ducking: SliderRow
  private let duckingCard: Card
  private var shown: [String] = []
  private var timer: Timer?
  /// Apps whose equalizer is unfolded, remembered while EQBar runs.
  static var expanded: Set<String> = []

  init(controller: EQBarController, host: PanelHost) {
    self.controller = controller
    self.host = host
    ducking = SliderRow("Others drop by", 3...30, reset: 14, tooltip: "How far other apps step back while a priority app is talking",
                        format: { String(format: "%.0f dB", $0) }) { v in controller.update { $0.duckingDepth = v.rounded() } }
    duckingCard = Card([UI.cardRow([UI.symbol("phone.arrow.up.right"), UI.title("While a Priority App Talks")]), ducking])
    super.init(frame: .zero)
    orientation = .vertical
    alignment = .leading
    spacing = 8
    rows.orientation = .vertical
    rows.alignment = .leading
    rows.spacing = 6
    addArrangedSubview(rows)
    addArrangedSubview(duckingCard)
    addArrangedSubview(UI.wrappingLabel("Apps show up here while they make sound. EQBar remembers what you set for each one.", size: 10, color: .tertiaryLabelColor))
    reload()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    timer?.invalidate()
    timer = nil
    guard window != nil else { return }
    let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.reload() }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  func refresh() {
    rows.arrangedSubviews.forEach { ($0 as? AppRow)?.update() }
    ducking.set(controller.settings.duckingDepth)
    let hide = !controller.settings.apps.values.contains(where: \.priority)
    if duckingCard.isHidden != hide {
      duckingCard.isHidden = hide
      host?.layoutChanged()
    }
  }

  private func reload() {
    let apps = controller.audioApps(), keys = apps.map { "\($0.key)|\($0.isPlaying)" }
    guard keys != shown || rows.arrangedSubviews.isEmpty else { return }
    shown = keys
    rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
    if apps.isEmpty {
      let empty = Card([UI.cardRow([UI.symbol("speaker.zzz", size: 15), UI.label("Nothing is playing right now", size: 12)])])
      rows.addArrangedSubview(empty)
    }
    for app in apps {
      rows.addArrangedSubview(AppRow(app: app, controller: controller, expanded: Self.expanded.contains(app.key)) { [weak self] open in
        if open { Self.expanded.insert(app.key) } else { Self.expanded.remove(app.key) }
        self?.host?.layoutChanged()
      })
    }
    refresh()
    host?.layoutChanged()
  }
}

private final class AppRow: NSStackView {
  private let app: AudioApp
  private let controller: EQBarController
  private let resized: (Bool) -> Void
  private var name: NSTextField!, detail: NSTextField!
  private var slider: NSSlider!, value: NSTextField!, mute: NSButton!, more: NSButton!
  private var bands: BandsView!

  init(app: AudioApp, controller: EQBarController, expanded: Bool, resized: @escaping (Bool) -> Void) {
    self.app = app
    self.controller = controller
    self.resized = resized
    super.init(frame: .zero)

    let icon = NSImageView()
    let image = NSRunningApplication(processIdentifier: app.pid)?.icon
      ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.key).map { NSWorkspace.shared.icon(forFile: $0.path) }
      ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)
    image?.size = NSSize(width: 26, height: 26)
    icon.image = image
    icon.widthAnchor.constraint(equalToConstant: 26).isActive = true
    icon.heightAnchor.constraint(equalToConstant: 26).isActive = true

    name = UI.label(app.name, size: 12, weight: .medium, color: app.isPlaying ? .labelColor : .secondaryLabelColor)
    detail = UI.label("", size: 9)
    let titles = UI.column([name, detail], spacing: 0)
    titles.widthAnchor.constraint(equalToConstant: 92).isActive = true
    slider = UI.slider(1, 0...1.5) { [weak self] v in self?.edit { $0.volume = abs(v - 1) < 0.03 ? 1 : v; $0.muted = false } }
    slider.toolTip = "Above 100% boosts up to +6 dB"
    slider.setAccessibilityLabel("\(app.name) volume")
    value = UI.value(width: 40)
    mute = UI.iconButton("speaker.wave.2.fill", tooltip: "Mute \(app.name)", size: 11) { [weak self] in self?.edit { $0.muted.toggle() } }
    more = UI.iconButton("ellipsis.circle", tooltip: "Equalizer, output and more", size: 12) { [weak self] in self?.showMenu() }
    bands = BandsView(frequencies: GraphicEQ.frequencies, width: UI.cardWidth, height: 104) { [weak self] v in
      self?.edit { $0.eq = v.contains { abs($0) > 0.01 } ? v : [] }
    }
    bands.isHidden = !expanded
    addArrangedSubview(Card([UI.cardRow([icon, titles, slider, value, mute, more], spacing: 7), bands]))
    update()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  private func edit(_ body: (inout AppSetting) -> Void) {
    controller.updateApp(key: app.key, name: app.name, body)
    update()
  }

  func update() {
    let s = controller.appSetting(app.key)
    slider.doubleValue = s.volume
    slider.isEnabled = !s.ignored
    mute.isEnabled = !s.ignored
    value.stringValue = s.ignored ? "–" : (s.muted ? "Muted" : UI.percent(s.volume))
    mute.image = NSImage(systemSymbolName: s.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", accessibilityDescription: s.muted ? "Unmute" : "Mute")?
      .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
    mute.contentTintColor = s.muted ? .systemRed : .secondaryLabelColor
    bands.values = s.eq.isEmpty ? Array(repeating: 0, count: GraphicEQ.frequencies.count) : s.eq
    var facts: [String] = []
    if s.ignored { facts.append("Left alone") }
    if let uid = s.outputUID { facts.append("→ " + (controller.outputDevices().first { $0.uid == uid }?.name ?? "Unplugged output")) }
    if s.hasEQ { facts.append("Equalizer") }
    if s.priority { facts.append("Priority") }
    detail.stringValue = facts.isEmpty ? (app.isPlaying ? "Playing" : "Quiet") : facts.joined(separator: " · ")
    detail.textColor = facts.isEmpty ? .secondaryLabelColor : .controlAccentColor
  }

  private func showMenu() {
    let s = controller.appSetting(app.key), menu = NSMenu()
    menu.autoenablesItems = false
    menu.addItem(NSMenuItem("Equalizer", checked: !bands.isHidden, enabled: !s.ignored) { [weak self] in
      guard let self else { return }
      self.bands.isHidden.toggle()
      self.resized(!self.bands.isHidden)
    })
    if s.hasEQ { menu.addItem(NSMenuItem("Reset Equalizer") { [weak self] in self?.edit { $0.eq = [] } }) }
    let outputs = NSMenu()
    outputs.addItem(NSMenuItem("Main Output", checked: s.outputUID == nil) { [weak self] in self?.edit { $0.outputUID = nil } })
    outputs.addItem(.separator())
    for device in controller.outputDevices() {
      outputs.addItem(NSMenuItem(device.name, checked: s.outputUID == device.uid) { [weak self] in self?.edit { $0.outputUID = device.uid } })
    }
    let play = NSMenuItem(title: "Play On", action: nil, keyEquivalent: "")
    play.submenu = outputs
    play.isEnabled = !s.ignored
    menu.addItem(play)
    let priority = NSMenuItem("Priority: Others Go Quiet", checked: s.priority, enabled: !s.ignored) { [weak self] in self?.edit { $0.priority.toggle() } }
    priority.toolTip = "For calls: other apps turn down while this one makes sound"
    menu.addItem(priority)
    let ignore = NSMenuItem("Leave This App Alone", checked: s.ignored) { [weak self] in self?.edit { $0.ignored.toggle() } }
    ignore.toolTip = "EQBar doesn't touch its sound at all"
    menu.addItem(ignore)
    menu.addItem(.separator())
    menu.addItem(NSMenuItem("Reset", enabled: !s.isDefault) { [weak self] in self?.edit { $0 = AppSetting(name: $0.name) } })
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.height + 4), in: more)
  }
}
