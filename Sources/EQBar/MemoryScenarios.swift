import AppKit
import AudioToolbox
import EQBarCore

/// Development aid: `EQBAR_MEMTEST=/path/report.txt` drives the app through every feature and records
/// the process's physical footprint (what Activity Monitor shows as "Memory") after each step.
/// Settings are restored at the end. Never runs otherwise.
enum MemoryScenarios {
  struct Hooks {
    let openPopover: () -> PopoverViewController?
    let closePopover: () -> Void
    let statusButton: () -> NSView?
  }

  static func footprintMB() -> (now: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return (0, 0) }
    return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
  }

  static func runIfRequested(controller: EQBarController, hooks: Hooks) {
    guard let path = ProcessInfo.processInfo.environment["EQBAR_MEMTEST"],
          ProcessInfo.processInfo.environment["EQBAR_SETTINGS"] != nil else { return }     // never on the real settings
    let original = controller.settings
    var lines: [String] = []
    var popover: PopoverViewController?

    func record(_ name: String) {
      let before = footprintMB()
      malloc_zone_pressure_relief(nil, 0)
      let after = footprintMB()
      let line = String(format: "%-46@ %6.1f MB   settled %6.1f MB   peak %6.1f MB",
                        name as NSString, before.now, after.now, after.peak)
      lines.append(line)
      NSLog("EQBar memtest: %@", line)
    }

    func room(_ room: Room) { controller.updateSound { $0.space.roomEnabled = true; $0.space.mix = 0.4; $0.space.room = room } }
    // (name, action, seconds to wait before measuring)
    var steps: [(String, () -> Void, Double)] = [
      ("idle, menu never opened", {}, 1),
      ("menu open, Equalizer", { controller.updateSound { $0.eq.mode = .advanced }; popover = hooks.openPopover(); popover?.show(.equalizer) }, 1.5),
      ("  31 bands", { controller.updateSound { $0.eq.mode = .fine } }, 1),
      ("  Expert", { controller.updateSound { $0.eq.mode = .expert } }, 1),
      ("  Tone", { popover?.show(.tone) }, 1),
      ("  Space", { popover?.show(.space) }, 1),
      ("  Apps (polling)", { popover?.show(.apps) }, 3.5),
      ("  Output", { popover?.show(.output) }, 1.5),
      ("  Studio", { popover?.show(.studio) }, 1),
      ("  headphone search 'HD 600'", {
        popover?.openHeadphones()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
          if let field = popover?.view.firstDescendant(of: NSSearchField.self) {
            field.stringValue = "HD 600"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
          }
        }
      }, 3.5),
      ("menu closed", { popover = nil; hooks.closePopover() }, 3),
      ("everything on, cathedral", {
        room(.cathedral)
        controller.updateSound { s in
          s.bass.enabled = true; s.space.crossfeed = 0.4; s.space.width = 1.2; s.tone = .init()
          s.tone.clarity = 0.3; s.tone.voice = 0.3; s.tone.tube = 0.3; s.level.lowVolume = true; s.level.autoLevel = true; s.level.night = 0.4
        }
      }, 3),
      ("  40 rapid room changes", {
        for i in 0..<40 { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.05) { room(Room.allCases[i % 9]) } }
      }, 4),
      ("original sound", { controller.resetSound() }, 3),
      ("app volume 50% (extra tap)", {
        if let app = AudioProcesses.apps().first { controller.updateApp(key: app.key, name: app.name) { $0.volume = 0.5 } }
      }, 3),
      ("app volume back to 100%", {
        for key in controller.settings.apps.keys { controller.updateApp(key: key, name: "") { $0 = AppSetting() } }
        controller.scheduleRebuild(after: 0)
      }, 3),
      ("plugin added (Apple AUDelay)", {
        if let delay = PluginCatalog.effects().first(where: { $0.subtype == kAudioUnitSubType_Delay && $0.manufacturer == kAudioUnitManufacturer_Apple }) {
          controller.addPlugin(delay)
        }
      }, 3),
      ("plugin removed", { for plugin in controller.settings.plugins { controller.removePlugin(id: plugin.id) } }, 3)
    ]
    for cycle in 1...8 {
      steps.append(("menu open/close \(cycle)", {
        let vc = hooks.openPopover()
        vc?.show(Page.allCases[cycle % 6])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { hooks.closePopover() }
      }, 1.8))
    }
    steps.append(("restore settings", { controller.update { $0 = original }; controller.scheduleRebuild(after: 0) }, 3))
    steps.append(("final idle", {}, 3))

    if let focus = ProcessInfo.processInfo.environment["EQBAR_MEMTEST_STEPS"] {
      let hold = 8.0
      switch focus {
      case "popover":
        steps = [("idle", {}, hold),
                 ("popover open EQ", { popover = hooks.openPopover() }, hold),
                 ("popover closed", { popover = nil; hooks.closePopover() }, hold)]
      case let list where list.hasPrefix("pages:"):          // e.g. pages:equalizer/fine,space — each held open for a while
        steps = [("menu open", { popover = hooks.openPopover() }, 3)]
        for name in list.dropFirst(6).split(separator: ",").map(String.init) {
          let parts = name.split(separator: "/").map(String.init)
          steps.append((name, {
            if parts.count > 1, let mode = EQMode(rawValue: parts[1]) { controller.updateSound { $0.eq.mode = mode } }
            if let page = Page.allCases.first(where: { $0.title.lowercased() == parts[0] }) { popover?.show(page) }
          }, hold))
        }
        steps.append(("menu closed", { popover = nil; hooks.closePopover() }, hold))
      case "autoeq-quick":
        steps = [("idle", {}, 1.5),
                 ("popover open EQ", { popover = hooks.openPopover() }, 2.5),
                 ("autoeq page", { AutoEQPanel.focusSearchOnShow = false; popover?.openHeadphones() }, 4),
                 ("popover closed", { popover = nil; hooks.closePopover() }, 2)]
      default: break
      }
    }

    func run(_ index: Int) {
      guard index < steps.count else {
        try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        NSLog("EQBar memtest: report written to %@", path)
        return
      }
      let (name, action, wait) = steps[index]
      action()
      DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
        record(name)
        run(index + 1)
      }
    }
    // Let launch settle first.
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { run(0) }
  }
}
