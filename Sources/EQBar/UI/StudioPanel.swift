import AppKit
import EQBarCore
import UniformTypeIdentifiers

/// Plugins, impulse responses, recording and the sleep timer.
final class StudioPanel: NSStackView, PanelContent {
  private let controller: EQBarController
  private weak var host: PanelHost?
  private var plugins: PluginsSection!
  private var impulseSwitch: NSSwitch!, impulseName: NSTextField!, impulseButton: NSButton!, impulseRemove: NSButton!
  private var record: NSButton!, recordState: NSTextField!, formatPopup: NSPopUpButton!, reveal: NSButton!
  private var sleepPopup: NSPopUpButton!, sleepState: NSTextField!, sleepButton: NSButton!
  private var timer: Timer?
  private static var lastRecording: URL?
  private let minutes = [15, 30, 45, 60, 90, 120]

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
    let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshClocks() }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  private func build() {
    plugins = PluginsSection(controller: controller, host: host)
    addArrangedSubview(Card([plugins]))

    impulseSwitch = UI.toggle(false) { [weak self] on in self?.controller.setImpulseEnabled(on) }
    impulseName = UI.label("", size: 10)
    impulseButton = UI.button("Choose…") { [weak self] in self?.chooseImpulse() }
    impulseRemove = UI.iconButton("xmark.circle", tooltip: "Remove", size: 12) { [weak self] in self?.controller.removeImpulse() }
    let impulse = UI.column([UI.title("Impulse Response"), impulseName], spacing: 1)
    addArrangedSubview(Card([UI.cardRow([UI.symbol("waveform"), impulse, UI.spacer(), impulseButton, impulseRemove, impulseSwitch])]))

    record = UI.button("Record") { [weak self] in self?.toggleRecording() }
    recordState = UI.label("", size: 10)
    formatPopup = UI.popup(RecordingFormat.allCases.map(\.title), selected: 0) { [weak self] i in
      self?.controller.update { $0.recordingFormat = RecordingFormat.allCases[i] }
    }
    reveal = UI.button("Show in Finder") { if let url = Self.lastRecording { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    let recording = UI.column([UI.title("Record What You Hear"), recordState], spacing: 1)
    addArrangedSubview(Card([UI.cardRow([UI.symbol("record.circle"), recording, UI.spacer(), record]),
                             UI.cardRow([UI.label("Format"), formatPopup, UI.spacer(), reveal])]))

    sleepPopup = UI.popup(minutes.map { "\($0) minutes" }, selected: 1) { _ in }
    sleepState = UI.label("", size: 10)
    sleepButton = UI.button("Start") { [weak self] in
      guard let self else { return }
      if self.controller.asleep || self.controller.sleepEnds != nil { self.controller.wake() }
      else { self.controller.startSleep(minutes: Double(self.minutes[self.sleepPopup.indexOfSelectedItem])) }
    }
    let sleep = UI.column([UI.title("Sleep Timer"), sleepState], spacing: 1)
    addArrangedSubview(Card([UI.cardRow([UI.symbol("moon.zzz"), sleep, UI.spacer(), sleepPopup, sleepButton])]))
  }

  func refresh() {
    plugins.refresh()
    let s = controller.settings, impulse = s.sound.impulse, has = !impulse.path.isEmpty
    impulseName.stringValue = controller.impulseError ?? (has ? impulse.name : "Real rooms and cabinets, from a file")
    impulseName.textColor = controller.impulseError == nil ? .secondaryLabelColor : .systemRed
    impulseName.toolTip = impulseName.stringValue
    impulseSwitch.state = impulse.enabled ? .on : .off
    impulseSwitch.isHidden = !has
    impulseRemove.isHidden = !has
    impulseButton.title = has ? "Change…" : "Choose…"
    formatPopup.selectItem(at: RecordingFormat.allCases.firstIndex(of: s.recordingFormat) ?? 0)
    formatPopup.isEnabled = controller.recorder == nil
    refreshClocks()
  }

  private func clock(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds.rounded()))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
  }

  private func refreshClocks() {
    if let recorder = controller.recorder {
      recordState.stringValue = "Recording  \(clock(recorder.seconds))"
      recordState.textColor = .systemRed
    } else {
      recordState.stringValue = Self.lastRecording == nil ? "Saved in Music, in the EQBar folder" : "Saved \(Self.lastRecording!.lastPathComponent)"
      recordState.textColor = .secondaryLabelColor
    }
    record.title = controller.recorder == nil ? "Record" : "Stop"
    record.contentTintColor = controller.recorder == nil ? nil : .systemRed
    record.isEnabled = controller.recorder != nil || controller.status == .running
    reveal.isHidden = Self.lastRecording == nil

    if controller.asleep {
      sleepState.stringValue = "Sound is off. Press Resume to bring it back."
    } else if let end = controller.sleepEnds {
      sleepState.stringValue = "Fades out in \(clock(end.timeIntervalSinceNow))"
    } else {
      sleepState.stringValue = "Fades the sound out gently"
    }
    sleepButton.title = controller.asleep ? "Resume" : (controller.sleepEnds == nil ? "Start" : "Cancel")
    sleepButton.isEnabled = controller.asleep || controller.sleepEnds != nil || controller.settings.enabled
    sleepPopup.isHidden = controller.asleep || controller.sleepEnds != nil
  }

  private func toggleRecording() {
    if controller.recorder == nil { controller.startRecording() } else { Self.lastRecording = controller.stopRecording() }
    refreshClocks()
  }

  private func chooseImpulse() {
    let panel = NSOpenPanel(), controller = self.controller
    panel.allowedContentTypes = [.audio]
    panel.message = "Choose an impulse response: a WAV, AIFF, FLAC or CAF file with 1, 2 or 4 channels"
    NSApp.activate(ignoringOtherApps: true)
    panel.begin { response in
      if response == .OK, let url = panel.url { controller.chooseImpulse(url) }
    }
  }
}
