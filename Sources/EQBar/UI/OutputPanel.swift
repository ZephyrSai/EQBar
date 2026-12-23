import AppKit
import CoreAudio
import EQBarCore

extension OutputDevice {
  var symbolName: String {
    let lower = name.lowercased()
    if lower.contains("airpods max") { return "airpodsmax" }
    if lower.contains("airpods pro") { return "airpodspro" }
    if lower.contains("airpods") { return "airpods" }
    if lower.contains("homepod") { return "homepod.fill" }
    switch transportType {
    case kAudioDeviceTransportTypeBuiltIn: return lower.contains("headphone") ? "headphones" : "laptopcomputer"
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "headphones"
    case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
    case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
    case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypePCI: return "hifispeaker"
    default: return "speaker.wave.2"
    }
  }
}

/// Where sound goes, in what quality, and what happens when devices connect.
final class OutputPanel: NSStackView, PanelContent {
  private let controller: EQBarController
  private weak var host: PanelHost?
  private let deviceRows = NSStackView()
  private var format: NSPopUpButton!
  private var balance: SliderRow!, delay: SliderRow!
  private var swap: NSButton!, awake: NSButton!
  private var micName: NSTextField!, mic: NSSlider!, micMute: NSButton!
  private var shown = ""
  private var timer: Timer?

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

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    timer?.invalidate()
    timer = nil
    guard window != nil else { return }
    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshMicrophone() }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  private func build() {
    deviceRows.orientation = .vertical
    deviceRows.alignment = .leading
    deviceRows.spacing = 5
    addArrangedSubview(Card([UI.cardRow([UI.symbol("hifispeaker"), UI.title("Play On")]), deviceRows]))

    format = UI.pullDown("", tooltip: "Sample rate and bit depth of the current output, for the whole Mac") { [weak self] in self?.formatMenu() ?? NSMenu() }
    format.setContentHuggingPriority(.init(1), for: .horizontal)
    balance = SliderRow("Balance", -1...1, reset: 0, tooltip: "Left or right louder", format: { v in
      abs(v) < 0.005 ? "Centre" : String(format: "%@ %.0f%%", v < 0 ? "L" : "R", abs(v) * 100)
    }) { [weak self] v in self?.controller.update { $0.balance = v } }
    delay = SliderRow("Delay", 0...500, reset: 0, tooltip: "Holds sound back so it matches the picture on a slow TV or projector", format: { String(format: "%.0f ms", $0) }) { [weak self] v in
      guard let self else { return }
      self.controller.updateDevice(uid: self.controller.outputDeviceUID, name: self.controller.outputDeviceName) { $0.delay = v.rounded() }
    }
    swap = UI.checkbox("Swap left and right", on: false) { [weak self] on in self?.controller.update { $0.swapChannels = on } }
    awake = UI.checkbox("Keep output awake", on: false) { [weak self] on in self?.controller.setKeepAwake(on) }
    awake.toolTip = "For DACs and Bluetooth speakers that miss the first moment of sound. Uses a little more power."
    let label = UI.label("Format", color: .labelColor)
    label.widthAnchor.constraint(equalToConstant: 92).isActive = true
    addArrangedSubview(Card([UI.cardRow([label, format]), balance, delay, UI.cardRow([swap, UI.spacer(), awake])]))

    micName = UI.label("", size: 10)
    mic = UI.slider(0.5, 0...1) { [weak self] v in self?.controller.setMicrophoneLevel(v) }
    mic.toolTip = "Microphone level"
    mic.setAccessibilityLabel("Microphone level")
    micMute = UI.button("Mute") { [weak self] in
      guard let self else { return }
      self.controller.setMicrophoneMuted(!self.controller.microphoneMuted)
      self.refreshMicrophone()
    }
    addArrangedSubview(Card([UI.cardRow([UI.symbol("mic"), UI.title("Microphone"), micName, UI.spacer()]), UI.cardRow([mic, micMute])]))
  }

  func refresh() {
    let s = controller.settings
    let key = "\(controller.deviceRevision)|\(controller.outputDeviceUID)|\(s.alsoPlayOn)|\(s.devices.keys.sorted())|\(s.devices.values.map(\.autoSwitch))|\(s.devices.values.map(\.profileID))|\(s.profiles.map(\.name))"
    if key != shown {
      shown = key
      rebuildDevices()
      let (current, available) = controller.outputFormats()
      format.item(at: 0)?.title = current?.fullTitle ?? "Unknown"
      format.isEnabled = !available.isEmpty
    }
    balance.set(s.balance)
    delay.set(controller.deviceSetting(controller.outputDeviceUID).delay)
    swap.state = s.swapChannels ? .on : .off
    awake.state = s.keepAwake ? .on : .off
    refreshMicrophone()
  }

  private func refreshMicrophone() {
    let level = controller.microphoneLevel, muted = controller.microphoneMuted, name = controller.microphoneName
    micName.stringValue = name ?? "No microphone"
    if mic.window?.firstResponder !== mic || NSEvent.pressedMouseButtons == 0 { mic.doubleValue = level ?? 0 }
    mic.isEnabled = level != nil && !muted
    micMute.isEnabled = name != nil
    micMute.title = muted ? "Unmute" : "Mute"
    micMute.contentTintColor = muted ? .systemRed : nil
  }

  private func rebuildDevices() {
    deviceRows.arrangedSubviews.forEach { $0.removeFromSuperview() }
    for device in controller.outputDevices() { deviceRows.addArrangedSubview(row(device)) }
    host?.layoutChanged()
  }

  private func row(_ device: OutputDevice) -> NSView {
    let current = device.uid == controller.outputDeviceUID, also = controller.settings.alsoPlayOn.contains(device.uid), own = controller.deviceSetting(device.uid)
    let icon = UI.symbol(device.symbolName, size: 14, color: current ? .controlAccentColor : .secondaryLabelColor)
    icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
    let name = UI.label(device.name, size: 12, weight: current ? .semibold : .regular, color: .labelColor)
    var facts: [String] = []
    if current { facts.append("Playing here") } else if also { facts.append("Playing along") }
    if own.autoSwitch { facts.append("Switches automatically") }
    if let profile = controller.settings.profiles.first(where: { $0.id == own.profileID }) { facts.append(profile.name) }
    let detail = UI.label(facts.joined(separator: " · "), size: 9)
    detail.isHidden = facts.isEmpty
    let titles = UI.column([name, detail], spacing: 0)
    titles.setContentHuggingPriority(.init(1), for: .horizontal)

    var views: [NSView] = [icon, titles, UI.spacer()]
    if !current {
      let use = UI.button("Use") { [weak self] in self?.controller.selectOutput(device.id) }
      use.toolTip = "Play on \(device.name)"
      let along = UI.iconButton(also ? "plus.circle.fill" : "plus.circle", tooltip: also ? "Stop playing along" : "Play here as well as on the main output", size: 13) { [weak self] in
        self?.controller.setAlsoPlay(on: device.uid, !also)
      }
      if also { along.contentTintColor = .controlAccentColor }
      views += [use, along]
    } else {
      views.append(UI.symbol("checkmark", size: 12, color: .controlAccentColor))
    }
    let more = UI.iconButton("ellipsis.circle", tooltip: "Options for \(device.name)", size: 13) {}
    more.onAction { [weak self, weak more] in if let self, let more { self.showMenu(device, from: more) } }
    views.append(more)
    return UI.cardRow(views, spacing: 7)
  }

  private func showMenu(_ device: OutputDevice, from button: NSView) {
    let own = controller.deviceSetting(device.uid), menu = NSMenu()
    menu.addItem(NSMenuItem("Switch Here When It Connects", checked: own.autoSwitch) { [weak self] in
      self?.controller.updateDevice(uid: device.uid, name: device.name) { $0.autoSwitch.toggle() }
    })
    let profiles = NSMenu()
    profiles.addItem(NSMenuItem("Keep Current Sound", checked: own.profileID == nil) { [weak self] in
      self?.controller.updateDevice(uid: device.uid, name: device.name) { $0.profileID = nil }
    })
    if !controller.settings.profiles.isEmpty { profiles.addItem(.separator()) }
    for profile in controller.settings.profiles {
      profiles.addItem(NSMenuItem(profile.name, checked: own.profileID == profile.id) { [weak self] in
        self?.controller.updateDevice(uid: device.uid, name: device.name) { $0.profileID = profile.id }
      })
    }
    let item = NSMenuItem(title: "Sound Profile for This Output", action: nil, keyEquivalent: "")
    item.submenu = profiles
    menu.addItem(item)
    if controller.settings.alsoPlayOn.contains(device.uid) {
      let levels = NSMenu()
      for db in [6.0, 3, 0, -3, -6, -9, -12, -18] {
        levels.addItem(NSMenuItem(db == 0 ? "Same as main output" : UI.formatDB(db), checked: own.trim == db) { [weak self] in
          self?.controller.updateDevice(uid: device.uid, name: device.name) { $0.trim = db }
        })
      }
      let level = NSMenuItem(title: "Level While Playing Along", action: nil, keyEquivalent: "")
      level.submenu = levels
      menu.addItem(level)
    }
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
  }

  private func formatMenu() -> NSMenu {
    let (current, available) = controller.outputFormats(), menu = NSMenu()
    var lastRate = -1.0
    for format in available {
      if format.sampleRate != lastRate {
        if lastRate > 0 { menu.addItem(.separator()) }
        lastRate = format.sampleRate
        let header = NSMenuItem(title: format.rateTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
      }
      let item = NSMenuItem(format.title, checked: format == current) { [weak self] in
        do { try self?.controller.setOutputFormat(format) } catch {
          let alert = NSAlert()
          alert.messageText = "Couldn't switch to \(format.fullTitle)"
          alert.informativeText = "\(error)"
          alert.runModal()
        }
      }
      item.indentationLevel = 1
      menu.addItem(item)
    }
    return menu
  }
}
