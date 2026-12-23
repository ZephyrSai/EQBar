import AppKit
import EQBarCore

/// Development aid: `EQBAR_SNAPSHOT=/some/dir` draws the menu off screen with stand-in apps and devices
/// and saves every page to PNG, in light and dark, without touching the Mac's sound. Use it together with
/// `EQBAR_SETTINGS=/some/empty/dir` so the real settings stay out of it.
enum DebugSnapshots {
  static func runIfRequested(controller: EQBarController) -> Bool {
    guard let path = ProcessInfo.processInfo.environment["EQBAR_SNAPSHOT"] else { return false }
    guard ProcessInfo.processInfo.environment["EQBAR_SETTINGS"] != nil else {
      NSLog("EQBar: set EQBAR_SETTINGS to an empty folder too, so your own settings aren't changed")
      NSApp.terminate(nil)
      return true
    }
    let demo = controller.startDemo()
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let hd600 = ParametricEQParser.parse("""
      Preamp: -6.3 dB
      Filter 1: ON LSC Fc 105 Hz Gain 6.5 dB Q 0.70
      Filter 2: ON PK Fc 125 Hz Gain -2.7 dB Q 0.55
      Filter 3: ON PK Fc 1301 Hz Gain -1.4 dB Q 1.60
      Filter 4: ON PK Fc 3158 Hz Gain -1.8 dB Q 2.40
      Filter 5: ON HSC Fc 10000 Hz Gain -3.1 dB Q 0.70
      """)!
    let dac = controller.outputDevices()
    controller.updateSound { s in
      s.space.crossfeed = 0.3; s.space.width = 1.1; s.space.roomEnabled = true; s.space.room = .mediumHall
      s.bass.enabled = true; s.bass.strength = 0.5; s.tone.clarity = 0.25
    }
    controller.setVolume(0.62)
    controller.saveProfile(named: "Late Night")
    controller.saveProfile(named: "Evening")

    let steps: [(name: String, delay: TimeInterval, action: (PopoverViewController) -> Void)] = [
      ("equalizer", 1.2, { vc in
        controller.updateEQ { $0.mode = .advanced; $0.graphic = [5, 4, 2, 0, -1, -1, 1, 2.5, 3, 2] }
        controller.applyHeadphone(hd600, name: "Sennheiser HD 600", source: "oratory1990")
        controller.updateActiveProfile()
        vc.show(.equalizer)
      }),
      ("equalizer-31", 0.8, { vc in
        controller.updateEQ { $0.mode = .fine; $0.fine = (0..<31).map { (4 * cos(Double($0) / 5) * 2).rounded() / 2 } }
        vc.show(.equalizer)
      }),
      ("equalizer-expert", 0.8, { vc in
        controller.updateEQ { $0.mode = .expert; $0.expert = hd600.bands }
        vc.show(.equalizer)
      }),
      ("equalizer-basic", 0.6, { vc in controller.updateEQ { $0.mode = .basic; $0.basic = BasicGains(bass: 4, mid: -1.5, treble: 3) }; vc.show(.equalizer) }),
      ("tone", 0.6, { vc in controller.updateActiveProfile(); vc.show(.tone) }),
      ("tone-custom", 0.6, { vc in controller.updateSound { $0.bass.curve = .custom }; vc.show(.tone) }),
      ("space", 0.6, { vc in controller.updateSound { $0.bass.curve = .punch }; vc.show(.space) }),
      ("apps", 0.8, { vc in
        controller.updateApp(key: "com.apple.Music", name: "Music") { $0.eq = [3, 3, 2, 0, 0, -1, 0, 1, 2, 3] }
        controller.updateApp(key: "com.apple.Safari", name: "Safari") { $0.volume = 0.6; $0.outputUID = dac[1].uid }
        controller.updateApp(key: "com.apple.FaceTime", name: "FaceTime") { $0.volume = 1.2; $0.priority = true }
        AppsPanel.expanded = ["com.apple.Music"]
        vc.show(.apps)
      }),
      ("output", 0.8, { vc in
        controller.updateDevice(uid: dac[2].uid, name: dac[2].name) { $0.autoSwitch = true; $0.profileID = controller.settings.profiles.first?.id }
        controller.setAlsoPlay(on: dac[1].uid, true)
        vc.show(.output)
      }),
      ("studio", 1.5, { vc in
        for name in ["AUDynamicsProcessor", "AUMatrixReverb"] {
          if let plugin = PluginCatalog.effects().first(where: { $0.name == name }) { controller.addPlugin(plugin) }
        }
        vc.show(.studio)
      }),
      ("headphones", 3, { vc in
        vc.openHeadphones()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
          if let field = vc.view.firstDescendant(of: NSSearchField.self) {
            field.stringValue = "HD 600"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
          }
        }
      }),
      ("name", 0.6, { vc in vc.show(.space); vc.askForName("Profile name", initial: "Train") { _ in } })
    ]

    let window = SnapshotWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    let menu = PopoverViewController(controller: controller) { [weak window] in
      if let window, let size = window.contentViewController?.preferredContentSize { window.setContentSize(size) }
    }
    window.contentViewController = menu
    let looks = [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")]
    window.orderBack(nil)

    func run(_ index: Int) {
      guard index < steps.count else {
        demo.stop()
        NSLog("EQBar: snapshots written to %@", directory.path)
        return NSApp.terminate(nil)
      }
      let step = steps[index]
      step.action(menu)
      func capture(_ look: Int) {
        guard look < looks.count else { return run(index + 1) }
        window.appearance = NSAppearance(named: looks[look].0)
        DispatchQueue.main.asyncAfter(deadline: .now() + (look == 0 ? step.delay : 0.25)) {
          save(window, to: directory.appendingPathComponent("\(step.name)-\(looks[look].1).png"))
          capture(look + 1)
        }
      }
      capture(0)
    }
    if ProcessInfo.processInfo.environment["EQBAR_HOLD"] != nil {
      // Just keep one page open with moving levels, for measuring memory and CPU. Taking pictures would skew both.
      steps.first { $0.name == ProcessInfo.processInfo.environment["EQBAR_HOLD"] }?.action(menu)
      return true
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { run(0) }
    return true
  }

  /// Renders the whole window, background included.
  private static func save(_ window: NSWindow, to url: URL) {
    guard let view = window.contentView else { return }
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    // Twice the size whatever the screen, so the pictures are sharp.
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return }
    rep.size = view.bounds.size
    // The frosted glass behind the menu doesn't draw into a picture; stand in for it.
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    window.effectiveAppearance.performAsCurrentDrawingAppearance {
      NSColor.windowBackgroundColor.setFill()
      NSBezierPath(roundedRect: view.bounds, xRadius: 14, yRadius: 14).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: url)
  }
}

extension NSView {
  func firstDescendant<T: NSView>(of type: T.Type) -> T? {
    for subview in subviews {
      if let match = subview as? T { return match }
      if let match = subview.firstDescendant(of: type) { return match }
    }
    return nil
  }
}

/// Draws its controls the way they look in the window you're using.
private final class SnapshotWindow: NSWindow {
  override var isKeyWindow: Bool { true }
  override var isMainWindow: Bool { true }
  #if DEBUG
  /// AppKit asks this before colouring switches and sliders; the window never takes focus, so answer for it.
  @objc(hasKeyAppearance) var hasKeyAppearance: Bool { true }
  @objc(_hasActiveAppearance) var hasActiveAppearance: Bool { true }
  #endif
}
