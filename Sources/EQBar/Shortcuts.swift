import AppKit
import Carbon.HIToolbox
import EQBarCore

/// Keyboard shortcuts that work in every app. Uses the system's hot key service, which needs no permission.
final class Hotkeys {
  private let handler: (ShortcutAction) -> Void
  private var refs: [EventHotKeyRef] = []
  private var registered: [String: Shortcut] = [:]
  private var eventHandler: EventHandlerRef?
  private(set) var failed: Set<String> = []

  init(handler: @escaping (ShortcutAction) -> Void) { self.handler = handler }

  func update(_ shortcuts: [String: Shortcut]) {
    guard shortcuts != registered else { return }
    clear()
    registered = shortcuts
    guard !shortcuts.isEmpty else { return }
    if eventHandler == nil {
      var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
      InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
        var id = EventHotKeyID()
        GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                          MemoryLayout<EventHotKeyID>.size, nil, &id)
        let hotkeys = Unmanaged<Hotkeys>.fromOpaque(context!).takeUnretainedValue()
        if ShortcutAction.allCases.indices.contains(Int(id.id)) { hotkeys.handler(ShortcutAction.allCases[Int(id.id)]) }
        return noErr
      }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
    }
    for (i, action) in ShortcutAction.allCases.enumerated() {
      guard let shortcut = shortcuts[action.rawValue] else { continue }
      var ref: EventHotKeyRef?
      let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, EventHotKeyID(signature: 0x4551_4252, id: UInt32(i)),
                                       GetApplicationEventTarget(), 0, &ref)
      if status == noErr, let ref { refs.append(ref) } else { failed.insert(action.rawValue) }
    }
  }

  private func clear() {
    refs.forEach { UnregisterEventHotKey($0) }
    refs = []
    failed = []
    registered = [:]
  }

  deinit {
    clear()
    if let eventHandler { RemoveEventHandler(eventHandler) }
  }
}

/// Click, then press the keys.
final class ShortcutField: NSButton {
  var shortcut: Shortcut? { didSet { show() } }
  var changed: ((Shortcut?) -> Void)?
  private var listening = false { didSet { show() } }

  init() {
    super.init(frame: .zero)
    bezelStyle = .rounded
    controlSize = .small
    font = .systemFont(ofSize: 11)
    setButtonType(.momentaryPushIn)
    widthAnchor.constraint(equalToConstant: 130).isActive = true
    onAction { [weak self] in
      self?.listening = true
      self?.window?.makeFirstResponder(self)
    }
    show()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  private func show() { title = listening ? "Press keys…" : (shortcut?.label ?? "Add") }
  override var acceptsFirstResponder: Bool { true }
  override func resignFirstResponder() -> Bool { listening = false; return super.resignFirstResponder() }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard listening else { return super.performKeyEquivalent(with: event) }
    keyDown(with: event)
    return true
  }

  override func keyDown(with event: NSEvent) {
    guard listening else { return super.keyDown(with: event) }
    if event.keyCode == UInt16(kVK_Escape) { listening = false; return }
    if event.keyCode == UInt16(kVK_Delete) { listening = false; changed?(nil); return }
    let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
    let isFunctionKey = event.modifierFlags.contains(.function) && Self.names[Int(event.keyCode)]?.hasPrefix("F") == true
    // A bare letter would swallow normal typing everywhere.
    guard !flags.isDisjoint(with: [.command, .option, .control]) || isFunctionKey else { NSSound.beep(); return }
    var carbon: UInt32 = 0, label = ""
    for (flag, code, symbol) in [(NSEvent.ModifierFlags.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")]
    where flags.contains(flag) { carbon |= UInt32(code); label += symbol }
    label += Self.names[Int(event.keyCode)] ?? (event.charactersIgnoringModifiers ?? "").uppercased()
    listening = false
    changed?(Shortcut(keyCode: UInt32(event.keyCode), modifiers: carbon, label: label))
  }

  private static let names: [Int: String] = [
    kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
    kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
    kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
    kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19"]
}

final class ShortcutsWindow: NSObject, NSWindowDelegate {
  static let shared = ShortcutsWindow()
  private var window: NSWindow?

  func show(controller: EQBarController, failed: @escaping () -> Set<String>) {
    if let window { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); return }
    let problem = UI.label("", size: 10, color: .systemOrange)
    var rows: [NSView] = []
    for action in ShortcutAction.allCases {
      let label = UI.label(action.title, size: 12, color: .labelColor), field = ShortcutField()
      label.widthAnchor.constraint(equalToConstant: 200).isActive = true
      field.shortcut = controller.settings.shortcuts[action.rawValue]
      field.setAccessibilityLabel(action.title)
      field.changed = { [weak field] new in
        field?.shortcut = new
        controller.update { $0.shortcuts[action.rawValue] = new }
        problem.stringValue = failed().contains(action.rawValue) ? "Another app already uses \(new?.label ?? "that")." : ""
      }
      rows.append(UI.row([label, field]))
    }
    let hint = UI.wrappingLabel("Click a button and press the keys. Delete removes a shortcut.\n\nThe Shortcuts app, Raycast and Stream Deck can open links such as eqbar://toggle, eqbar://profile?name=Evening, eqbar://volume?set=60 or eqbar://sleep?minutes=30.", size: 11, width: 338)
    hint.isSelectable = true
    let stack = UI.column(rows + [problem, hint], spacing: 9)
    stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
    let content = NSViewController()
    content.view = stack
    let window = NSWindow(contentViewController: content)
    window.title = "EQBar Shortcuts"
    window.styleMask = [.titled, .closable]
    window.isReleasedWhenClosed = false
    window.delegate = self
    self.window = window
    window.center()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) { window = nil }
}
