import AppKit
import EQBarCore
import UniformTypeIdentifiers

enum Page: Int, CaseIterable {
  case equalizer, tone, space, apps, output, studio

  var title: String {
    switch self {
    case .equalizer: return "Equalizer"
    case .tone: return "Tone"
    case .space: return "Space"
    case .apps: return "Apps"
    case .output: return "Output"
    case .studio: return "Studio"
    }
  }

  var symbol: String {
    switch self {
    case .equalizer: return "slider.vertical.3"
    case .tone: return "dial.medium"
    case .space: return "cube.transparent"
    case .apps: return "square.grid.2x2"
    case .output: return "hifispeaker"
    case .studio: return "wand.and.stars"
    }
  }
}

/// Root of the menu. Created when the menu opens and released when it closes,
/// so the UI costs nothing while it isn't on screen.
final class PopoverViewController: NSViewController, PanelHost {
  private let controller: EQBarController
  private let onLayoutChange: () -> Void

  private let root = NSStackView()
  private var powerSwitch: NSSwitch!
  private var statusLabel: NSTextField!
  private var profileButton: NSPopUpButton!
  private var compareButton: NSButton!
  private var devicePopup: NSPopUpButton!
  private let nameRow = NSStackView()
  private var bannerContainer = NSStackView()
  private var volumeSlider: NSSlider!
  private var volumeValue: NSTextField!
  private var muteButton: NSButton!
  private var pages: PageBar!
  private var gearButton: NSButton!
  private let contentContainer = NSStackView()
  private var scroll: NSScrollView!
  private var scrollHeight: NSLayoutConstraint!
  private var content: PanelContent?
  private var observer: NSObjectProtocol?
  private var devices: [OutputDevice] = []
  private var deviceKey = ""

  private static var lastPage = Page.equalizer

  init(controller: EQBarController, onLayoutChange: @escaping () -> Void) {
    self.controller = controller
    self.onLayoutChange = onLayoutChange
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func loadView() {
    root.orientation = .vertical
    root.alignment = .leading
    root.spacing = 9
    root.edgeInsets = NSEdgeInsets(top: UI.inset, left: UI.inset, bottom: UI.inset, right: UI.inset)
    root.translatesAutoresizingMaskIntoConstraints = false
    root.widthAnchor.constraint(equalToConstant: UI.width).isActive = true
    // Shrink-wrap the content: never spread rows apart to fill extra height.
    root.setHuggingPriority(.required, for: .vertical)

    // Header: power, name and status, profile, compare, settings.
    powerSwitch = UI.toggle(controller.settings.enabled) { [weak self] on in self?.controller.setEnabled(on) }
    powerSwitch.toolTip = "Turn EQBar on or off"
    powerSwitch.setAccessibilityLabel("EQBar")
    statusLabel = UI.label("", size: 10)
    let titleColumn = UI.column([UI.label("EQBar", size: 13, weight: .semibold, color: .labelColor), statusLabel], spacing: 0)
    profileButton = UI.pullDown("Profiles", tooltip: "Save and recall the whole sound") { [weak self] in self?.profileMenu() ?? NSMenu() }
    profileButton.widthAnchor.constraint(lessThanOrEqualToConstant: 130).isActive = true
    compareButton = UI.button("Compare") { [weak self] in self?.controller.comparing.toggle() }
    compareButton.setButtonType(.pushOnPushOff)
    compareButton.toolTip = "Hear the original at the same loudness, so louder doesn't pass for better"
    gearButton = UI.iconButton("gearshape", tooltip: "Settings") { [weak self] in self?.showSettingsMenu() }
    root.addArrangedSubview(UI.fill(UI.row([powerSwitch, titleColumn, UI.spacer(), profileButton, compareButton, gearButton])))

    nameRow.isHidden = true
    root.addArrangedSubview(nameRow)
    bannerContainer.orientation = .vertical
    bannerContainer.alignment = .leading
    bannerContainer.isHidden = true
    root.addArrangedSubview(bannerContainer)

    // Volume, output and level.
    muteButton = UI.iconButton("speaker.wave.2.fill", tooltip: "Mute") { [weak self] in
      guard let self else { return }
      self.controller.setMuted(!self.controller.settings.muted)
    }
    muteButton.widthAnchor.constraint(equalToConstant: 20).isActive = true
    volumeSlider = UI.slider(controller.settings.volume, 0...2) { [weak self] v in
      self?.controller.setVolume(abs(v - 1) < 0.025 ? 1 : v)      // settles at 100%, so it's easy to leave boost
    }
    volumeSlider.toolTip = "System volume. Above 100% EQBar boosts up to +12 dB."
    volumeSlider.setAccessibilityLabel("Volume")
    volumeValue = UI.value(width: 48)
    devicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    devicePopup.controlSize = .small
    devicePopup.font = .systemFont(ofSize: 11)
    devicePopup.toolTip = "Output device"
    devicePopup.widthAnchor.constraint(equalToConstant: 118).isActive = true
    devicePopup.onAction { [weak self] in self?.deviceChosen() }
    root.addArrangedSubview(UI.fill(UI.row([muteButton, volumeSlider, volumeValue, devicePopup], spacing: 7)))
    root.addArrangedSubview(MeterView(controller: controller))

    pages = PageBar(Page.allCases.map { ($0.title, $0.symbol) }) { [weak self] i in self?.show(Page.allCases[i]) }
    root.addArrangedSubview(pages)

    // Pages scroll only when the screen is too small for them.
    contentContainer.orientation = .vertical
    contentContainer.alignment = .leading
    contentContainer.translatesAutoresizingMaskIntoConstraints = false
    contentContainer.setHuggingPriority(.required, for: .vertical)
    let document = FlippedView()
    document.translatesAutoresizingMaskIntoConstraints = false
    document.addSubview(contentContainer)
    scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    scroll.verticalScrollElasticity = .none
    scroll.borderType = .noBorder
    scroll.documentView = document
    scroll.translatesAutoresizingMaskIntoConstraints = false
    scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 100)
    NSLayoutConstraint.activate([
      contentContainer.topAnchor.constraint(equalTo: document.topAnchor),
      contentContainer.leadingAnchor.constraint(equalTo: document.leadingAnchor),
      contentContainer.bottomAnchor.constraint(equalTo: document.bottomAnchor),
      document.widthAnchor.constraint(equalToConstant: UI.contentWidth),
      scrollHeight
    ])
    root.addArrangedSubview(UI.fill(scroll))

    // Native frosted background with rounded corners; the menu bar panel itself is transparent.
    let background = NSVisualEffectView()
    background.material = .popover
    background.blendingMode = .behindWindow
    background.state = .active
    background.wantsLayer = true
    background.layer?.cornerRadius = 14
    background.layer?.cornerCurve = .continuous
    background.layer?.masksToBounds = true
    background.addSubview(root)
    NSLayoutConstraint.activate([
      root.topAnchor.constraint(equalTo: background.topAnchor),
      root.leadingAnchor.constraint(equalTo: background.leadingAnchor),
      root.trailingAnchor.constraint(equalTo: background.trailingAnchor),
      root.bottomAnchor.constraint(equalTo: background.bottomAnchor)
    ])
    view = background
    show(Self.lastPage)
    refresh()
  }

  override func viewWillAppear() {
    super.viewWillAppear()
    Self.configureFieldEditor(of: view.window)
    observer = NotificationCenter.default.addObserver(forName: EQBarController.didChange, object: controller,
                                                      queue: .main) { [weak self] _ in self?.refresh() }
  }

  override func viewDidDisappear() {
    super.viewDidDisappear()
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
  }

  /// The popover's text fields only take search terms and numbers. Turning off macOS's language features
  /// (inline predictions, Writing Tools, completion, autocorrect) stops the system loading its text
  /// models into EQBar the first time a field is shown or focused.
  static func configureFieldEditor(of window: NSWindow?) {
    guard let editor = window?.fieldEditor(true, for: nil) as? NSTextView else { return }
    editor.inlinePredictionType = .no
    editor.isAutomaticTextCompletionEnabled = false
    editor.isAutomaticSpellingCorrectionEnabled = false
    editor.isContinuousSpellCheckingEnabled = false
    editor.isGrammarCheckingEnabled = false
    editor.isAutomaticTextReplacementEnabled = false
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
    editor.isAutomaticDataDetectionEnabled = false
    editor.isAutomaticLinkDetectionEnabled = false
    if #available(macOS 15.0, *) {
      editor.writingToolsBehavior = .none
      editor.mathExpressionCompletionType = .no
    }
  }

  // MARK: - Pages

  func show(_ page: Page) {
    Self.lastPage = page
    pages.selected = page.rawValue
    switch page {
    case .equalizer: setContent(EQPanel(controller: controller, host: self))
    case .tone: setContent(TonePanel(controller: controller, host: self))
    case .space: setContent(SpacePanel(controller: controller, host: self))
    case .apps: setContent(AppsPanel(controller: controller, host: self))
    case .output: setContent(OutputPanel(controller: controller, host: self))
    case .studio: setContent(StudioPanel(controller: controller, host: self))
    }
  }

  func openHeadphones() {
    Self.lastPage = .equalizer
    pages.selected = Page.equalizer.rawValue
    setContent(AutoEQPanel(controller: controller) { [weak self] in self?.show(.equalizer) })
  }

  private func setContent(_ panel: PanelContent) {
    content?.removeFromSuperview()
    content = panel
    contentContainer.addArrangedSubview(panel)
    layoutChanged()
    scroll.documentView?.scroll(.zero)
  }

  func layoutChanged() {
    guard isViewLoaded, content != nil else { return }
    contentContainer.layoutSubtreeIfNeeded()
    let wanted = contentContainer.fittingSize.height
    scrollHeight.constant = wanted
    root.layoutSubtreeIfNeeded()
    let limit = (view.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 900, extra = root.fittingSize.height - (limit - 20)
    if extra > 0 {
      scrollHeight.constant = max(200, wanted - extra)
      root.layoutSubtreeIfNeeded()
    }
    preferredContentSize = root.fittingSize
    onLayoutChange()
  }

  func askForName(_ prompt: String, initial: String, done: @escaping (String) -> Void) {
    let field = NSTextField(string: initial)
    field.placeholderString = prompt
    field.controlSize = .small
    field.font = .systemFont(ofSize: 12)
    field.setContentHuggingPriority(.init(1), for: .horizontal)
    let close = { [weak self] in
      guard let self else { return }
      self.view.window?.makeFirstResponder(nil)
      self.nameRow.isHidden = true
      self.layoutChanged()
    }
    let save = { [weak field] in
      let name = (field?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { return NSSound.beep() }
      close()
      done(name)
    }
    let button = UI.button("Save", handler: save)
    button.keyEquivalent = "\r"
    nameRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
    nameRow.addArrangedSubview(UI.fill(UI.row([field, button, UI.button("Cancel", handler: close)])))
    nameRow.isHidden = false
    layoutChanged()
    view.window?.makeFirstResponder(field)
  }

  // MARK: - Refresh

  private func refresh() {
    let s = controller.settings
    powerSwitch.state = s.enabled ? .on : .off
    statusLabel.stringValue = statusText()
    volumeSlider.doubleValue = s.volume
    volumeSlider.trackFillColor = s.volume > 1 ? .systemOrange : nil
    volumeValue.stringValue = s.muted ? "Muted" : volumeText(s.volume)
    let symbol = s.muted || s.volume == 0 ? "speaker.slash.fill"
      : s.volume > 1 ? "speaker.wave.3.fill" : "speaker.wave.2.fill"
    muteButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: s.muted ? "Unmute" : "Mute")?
      .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
    compareButton.state = controller.comparing ? .on : .off
    compareButton.title = controller.comparing ? "Original" : "Compare"
    compareButton.isEnabled = s.enabled
    profileButton.item(at: 0)?.title = controller.activeProfile.map { $0.name + (controller.profileIsModified ? " •" : "") } ?? "Profiles"
    refreshDevices()
    refreshBanner()
    content?.refresh()
  }

  private func volumeText(_ v: Double) -> String {
    v > 1 ? String(format: "+%.1f dB", (v - 1) * 12) : String(format: "%.0f%%", v * 100)
  }

  private func statusText() -> String {
    if controller.asleep { return "Asleep" }
    if controller.recorder != nil { return "Recording" }
    switch controller.status {
    case .off: return "Off"
    case .starting: return "Starting…"
    case .running: return UI.rate(controller.sampleRate)
    case .permissionRequired: return "Needs permission"
    case .failed: return "Problem"
    }
  }

  private func refreshDevices() {
    let key = "\(controller.deviceRevision)|\(controller.outputDeviceUID)"
    guard key != deviceKey else { return }
    deviceKey = key
    devices = controller.outputDevices()
    devicePopup.removeAllItems()
    let menu = NSMenu()       // two devices may share a name, which NSPopUpButton's own list would merge
    for device in devices { menu.addItem(NSMenuItem(title: device.name, action: nil, keyEquivalent: "")) }
    devicePopup.menu = menu
    if let index = devices.firstIndex(where: { $0.id == controller.outputDeviceID }) { devicePopup.selectItem(at: index) }
  }

  private func deviceChosen() {
    let index = devicePopup.indexOfSelectedItem
    guard devices.indices.contains(index) else { return }
    controller.selectOutput(devices[index].id)
  }

  // MARK: - Profiles

  private func profileMenu() -> NSMenu {
    let menu = NSMenu(), active = controller.activeProfile
    for profile in controller.settings.profiles {
      menu.addItem(NSMenuItem(profile.name, checked: profile.id == active?.id) { [weak self] in self?.controller.applyProfile(id: profile.id) })
    }
    if !controller.settings.profiles.isEmpty { menu.addItem(.separator()) }
    menu.addItem(NSMenuItem("Save Sound as Profile…") { [weak self] in
      guard let self else { return }
      self.askForName("Profile name", initial: "") { [controller = self.controller] in controller.saveProfile(named: $0) }
    })
    if let active {
      menu.addItem(NSMenuItem("Update “\(active.name)”", enabled: controller.profileIsModified) { [weak self] in self?.controller.updateActiveProfile() })
      menu.addItem(NSMenuItem("Undo Changes", enabled: controller.profileIsModified) { [weak self] in self?.controller.applyProfile(id: active.id) })
      menu.addItem(NSMenuItem("Export “\(active.name)”…") { [weak self] in self?.export(active) })
      menu.addItem(NSMenuItem("Delete “\(active.name)”") { [weak self] in self?.controller.deleteProfile(id: active.id) })
    }
    menu.addItem(NSMenuItem("Import Profile…") { [weak self] in self?.importProfile() })
    menu.addItem(.separator())
    let previous = NSMenuItem("Bring Back Previous Sound", enabled: controller.settings.previousSound != nil) { [weak self] in
      self?.controller.restorePreviousSound()
    }
    previous.toolTip = "The last sound a profile or preset replaced before you saved it"
    menu.addItem(previous)
    menu.addItem(NSMenuItem("Reset to Original Sound") { [weak self] in self?.controller.resetSound() })
    return menu
  }

  private func export(_ profile: SoundProfile) {
    let panel = NSSavePanel(), controller = self.controller
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "\(profile.name.replacingOccurrences(of: "/", with: "-")).json"
    NSApp.activate(ignoringOtherApps: true)
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      do { try controller.exportProfile(profile).write(to: url, options: .atomic) } catch { NSAlert(error: error).runModal() }
    }
  }

  private func importProfile() {
    let panel = NSOpenPanel(), controller = self.controller
    panel.allowedContentTypes = [.json]
    panel.message = "Choose a profile exported from EQBar"
    NSApp.activate(ignoringOtherApps: true)
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      if let data = try? Data(contentsOf: url), controller.importProfile(data) { return }
      let alert = NSAlert()
      alert.messageText = "That isn't an EQBar profile"
      alert.informativeText = "Export one from EQBar's Profiles menu to see what it looks like."
      alert.runModal()
    }
  }

  private var lastBanner: String?

  private var needsAccessibility: Bool {
    ProcessInfo.processInfo.environment["EQBAR_SNAPSHOT"] == nil && controller.settings.volumeKeys && controller.settings.enabled && !Permissions.accessibilityGranted
  }

  private func refreshBanner() {
    // Rebuild only when what should be shown changes; refresh() runs on every settings change.
    var key = ""
    switch controller.status {
    case .permissionRequired: key = "permission"
    case .failed(let message): key = "failed:" + message
    default: break
    }
    if let notice = controller.notice { key += "|" + notice }
    if needsAccessibility { key += "|accessibility|\(controller.settings.accessibilityPrompted)" }
    guard key != lastBanner else { return }
    lastBanner = key
    bannerContainer.arrangedSubviews.forEach { $0.removeFromSuperview() }
    defer {
      bannerContainer.isHidden = bannerContainer.arrangedSubviews.isEmpty   // no gap when there's nothing to say
      layoutChanged()
    }

    if case .permissionRequired = controller.status {
      bannerContainer.addArrangedSubview(UI.wrappingLabel(
        "EQBar needs the System Audio Recording permission to process your Mac's sound. Nothing leaves your Mac.",
        color: .systemOrange))
      bannerContainer.addArrangedSubview(UI.row([
        UI.button("Open System Settings") { NSWorkspace.shared.open(CapturePermission.settingsURL) },
        UI.button("Try Again") { [weak self] in self?.controller.retryPermission() }
      ]))
    } else if case .failed(let message) = controller.status {
      bannerContainer.addArrangedSubview(UI.wrappingLabel(message, color: .systemRed))
      bannerContainer.addArrangedSubview(UI.button("Try Again") { [weak self] in self?.controller.scheduleRebuild(after: 0) })
    }

    if let notice = controller.notice {
      bannerContainer.addArrangedSubview(UI.wrappingLabel(notice, color: .systemOrange))
      bannerContainer.addArrangedSubview(UI.button("OK") { [weak self] in self?.controller.clearNotice() })
    }

    if needsAccessibility {
      let asked = controller.settings.accessibilityPrompted
      bannerContainer.addArrangedSubview(UI.wrappingLabel(asked
        ? "To use the volume keys for boost and HDMI volume, switch EQBar on in System Settings → Privacy & Security → Accessibility, then relaunch EQBar."
        : "Allow Accessibility so the volume keys can boost past 100% and control HDMI and DisplayPort volume. EQBar only reacts to the volume and mute keys.",
        color: .systemOrange))
      var buttons: [NSView] = []
      if asked {
        buttons.append(UI.button("Open Settings") {
          // Re-requesting puts EQBar back in the list if it was removed.
          Permissions.promptAccessibility()
          Permissions.openAccessibilitySettings()
          (NSApp.delegate as? AppDelegate)?.watchForAccessibility()
        })
        buttons.append(UI.button("Relaunch EQBar") { Permissions.relaunch() })
      } else {
        buttons.append(UI.button("Allow…") { [weak self] in
          self?.controller.markAccessibilityPrompted()
          Permissions.promptAccessibility()
          (NSApp.delegate as? AppDelegate)?.watchForAccessibility()
          self?.refreshBanner()
        })
      }
      buttons.append(UI.button("Not Now") { [weak self] in self?.controller.update { $0.volumeKeys = false } })
      bannerContainer.addArrangedSubview(UI.row(buttons))
    }
  }

  // MARK: - Settings menu

  private func showSettingsMenu() {
    let s = controller.settings, menu = NSMenu()
    menu.autoenablesItems = false
    menu.addItem(NSMenuItem("Launch at Login", checked: LoginItem.isEnabled) { LoginItem.toggle() })
    menu.addItem(NSMenuItem("Keyboard Shortcuts…") { [controller] in
      ShortcutsWindow.shared.show(controller: controller) { (NSApp.delegate as? AppDelegate)?.failedShortcuts ?? [] }
    })
    let styles = NSMenu()
    for style in MenuBarStyle.allCases {
      styles.addItem(NSMenuItem(style.title, checked: s.menuBarStyle == style) { [weak self] in self?.controller.update { $0.menuBarStyle = style } })
    }
    let stylesItem = NSMenuItem(title: "Menu Bar", action: nil, keyEquivalent: "")
    stylesItem.submenu = styles
    menu.addItem(stylesItem)
    menu.addItem(.separator())
    menu.addItem(NSMenuItem("Show Spectrum", checked: s.showSpectrum) { [weak self] in
      self?.controller.update { $0.showSpectrum.toggle() }
      self?.show(Self.lastPage)
    })
    let limiter = NSMenuItem("Protect Against Clipping", checked: s.limiter) { [weak self] in self?.controller.update { $0.limiter.toggle() } }
    limiter.toolTip = "Catches peaks that would distort. Leave this on unless you're measuring."
    menu.addItem(limiter)
    let keysItem = NSMenuItem("Volume Keys: Boost & HDMI Volume", checked: s.volumeKeys) { [weak self] in
      guard let self else { return }
      self.controller.update { $0.volumeKeys.toggle() }
      if self.controller.settings.volumeKeys && !Permissions.accessibilityGranted {
        self.controller.markAccessibilityPrompted()
        Permissions.promptAccessibility()
      }
    }
    keysItem.toolTip = "Volume Up past the device's maximum boosts up to +12 dB, and the keys control outputs that have no volume of their own (HDMI, DisplayPort). Needs Accessibility."
    menu.addItem(keysItem)

    let permissions = NSMenu()
    let audioAllowed = CapturePermission.status == .authorized || controller.status == .running
    permissions.addItem(NSMenuItem("System Audio Recording: \(audioAllowed ? "Allowed" : "Not Allowed")", checked: audioAllowed) {
      NSWorkspace.shared.open(CapturePermission.settingsURL)
    })
    let axAllowed = Permissions.accessibilityGranted
    permissions.addItem(NSMenuItem("Accessibility (volume keys): \(axAllowed ? "Allowed" : "Not Allowed")", checked: axAllowed) {
      Permissions.openAccessibilitySettings()
    })
    let permissionsItem = NSMenuItem(title: "Permissions", action: nil, keyEquivalent: "")
    permissionsItem.submenu = permissions
    menu.addItem(permissionsItem)
    menu.addItem(.separator())
    menu.addItem(NSMenuItem("About EQBar") { AboutPanel.show() })
    menu.addItem(NSMenuItem("Quit EQBar") { NSApp.terminate(nil) })
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: gearButton.bounds.height + 4), in: gearButton)
  }
}

extension UI {
  static func rate(_ hz: Double) -> String {
    let k = hz / 1000
    return k == k.rounded() ? String(format: "%.0f kHz", k) : String(format: "%.1f kHz", k)
  }
}
