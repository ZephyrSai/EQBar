import AppKit

/// Lets AppKit controls and menu items call a Swift closure instead of a target/selector pair.
final class ClosureTarget: NSObject {
  private let handler: () -> Void
  init(_ handler: @escaping () -> Void) { self.handler = handler }
  @objc func invoke(_ sender: Any?) { handler() }
}

private var closureTargetKey: UInt8 = 0

extension NSControl {
  func onAction(_ handler: @escaping () -> Void) {
    let target = ClosureTarget(handler)
    objc_setAssociatedObject(self, &closureTargetKey, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    self.target = target
    action = #selector(ClosureTarget.invoke(_:))
  }
}

extension NSMenuItem {
  convenience init(_ title: String, checked: Bool = false, enabled: Bool = true, handler: @escaping () -> Void) {
    self.init(title: title, action: #selector(ClosureTarget.invoke(_:)), keyEquivalent: "")
    let target = ClosureTarget(handler)
    objc_setAssociatedObject(self, &closureTargetKey, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    self.target = target
    state = checked ? .on : .off
    isEnabled = enabled
  }
}

/// Small factory for the popover's controls so every view looks consistent.
enum UI {
  static let width: CGFloat = 376
  static let inset: CGFloat = 12
  static var contentWidth: CGFloat { width - inset * 2 }
  static let cardInset: CGFloat = 10
  /// Width available inside a card.
  static var cardWidth: CGFloat { contentWidth - cardInset * 2 }

  static func label(_ text: String, size: CGFloat = 11, weight: NSFont.Weight = .regular,
                    color: NSColor = .secondaryLabelColor, align: NSTextAlignment = .left) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.alignment = align
    label.lineBreakMode = .byTruncatingTail
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return label
  }

  static func wrappingLabel(_ text: String, size: CGFloat = 11, color: NSColor = .secondaryLabelColor,
                            width: CGFloat = contentWidth) -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: size)
    label.textColor = color
    label.preferredMaxLayoutWidth = width
    // A fixed width gives the label a deterministic height, so the popover sizes exactly to its content.
    label.widthAnchor.constraint(equalToConstant: width).isActive = true
    return label
  }

  static func value(_ text: String = "", width: CGFloat = 46) -> NSTextField {
    let label = self.label(text, size: 11, color: .labelColor, align: .right)
    label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    label.widthAnchor.constraint(equalToConstant: width).isActive = true
    return label
  }

  static func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = spacing
    return stack
  }

  static func column(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    return stack
  }

  /// Makes a view as wide as the menu's content (or a given width).
  @discardableResult
  static func fill(_ view: NSView, _ width: CGFloat = contentWidth) -> NSView {
    view.widthAnchor.constraint(equalToConstant: width).isActive = true
    return view
  }

  /// A row as wide as a card's inside.
  static func cardRow(_ views: [NSView], spacing: CGFloat = 8) -> NSView { fill(row(views, spacing: spacing), cardWidth) }

  static func title(_ text: String) -> NSTextField { label(text, size: 12, weight: .semibold, color: .labelColor) }

  static func symbol(_ name: String, size: CGFloat = 12, color: NSColor = .secondaryLabelColor) -> NSImageView {
    let view = NSImageView()
    view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
    view.contentTintColor = color
    view.setContentHuggingPriority(.required, for: .horizontal)
    return view
  }

  static func pullDown(_ title: String, tooltip: String, menu: @escaping () -> NSMenu) -> NSPopUpButton {
    let button = MenuButton(frame: .zero, pullsDown: true)
    button.controlSize = .small
    button.font = .systemFont(ofSize: 11)
    button.toolTip = tooltip
    button.make = menu
    button.setTitle(title)
    return button
  }

  static func spacer() -> NSView {
    let view = NSView()
    view.setContentHuggingPriority(.init(1), for: .horizontal)
    view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return view
  }

  static func slider(_ value: Double, _ range: ClosedRange<Double>, handler: @escaping (Double) -> Void) -> NSSlider {
    let slider = NSSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound, target: nil, action: nil)
    slider.controlSize = .small
    slider.isContinuous = true
    slider.onAction { [weak slider] in if let slider { handler(slider.doubleValue) } }
    slider.setContentHuggingPriority(.init(1), for: .horizontal)
    return slider
  }

  static func verticalSlider(_ value: Double, _ range: ClosedRange<Double>, height: CGFloat,
                             handler: @escaping (Double) -> Void) -> NSSlider {
    let slider = self.slider(value, range, handler: handler)
    slider.isVertical = true
    slider.translatesAutoresizingMaskIntoConstraints = false
    slider.heightAnchor.constraint(equalToConstant: height).isActive = true
    slider.widthAnchor.constraint(equalToConstant: 20).isActive = true
    return slider
  }

  static func popup(_ items: [String], selected: Int, handler: @escaping (Int) -> Void) -> NSPopUpButton {
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    popup.controlSize = .small
    popup.font = .systemFont(ofSize: 11)
    popup.addItems(withTitles: items)
    if selected >= 0 && selected < items.count { popup.selectItem(at: selected) }
    popup.onAction { [weak popup] in if let popup { handler(popup.indexOfSelectedItem) } }
    return popup
  }

  static func segmented(_ labels: [String], selected: Int, handler: @escaping (Int) -> Void) -> NSSegmentedControl {
    let control = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: nil, action: nil)
    control.controlSize = .small
    control.font = .systemFont(ofSize: 11)
    control.selectedSegment = selected
    control.onAction { [weak control] in if let control { handler(control.selectedSegment) } }
    return control
  }

  static func checkbox(_ title: String, on: Bool, handler: @escaping (Bool) -> Void) -> NSButton {
    let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
    box.controlSize = .small
    box.font = .systemFont(ofSize: 11)
    box.state = on ? .on : .off
    box.onAction { [weak box] in if let box { handler(box.state == .on) } }
    return box
  }

  static func toggle(_ on: Bool, handler: @escaping (Bool) -> Void) -> NSSwitch {
    let toggle = NSSwitch()
    toggle.controlSize = .mini
    toggle.state = on ? .on : .off
    toggle.onAction { [weak toggle] in if let toggle { handler(toggle.state == .on) } }
    return toggle
  }

  static func button(_ title: String, handler: @escaping () -> Void) -> NSButton {
    let button = NSButton(title: title, target: nil, action: nil)
    button.controlSize = .small
    button.bezelStyle = .rounded
    button.font = .systemFont(ofSize: 11)
    button.onAction(handler)
    return button
  }

  static func iconButton(_ symbol: String, tooltip: String, size: CGFloat = 13, handler: @escaping () -> Void) -> NSButton {
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
      .withSymbolConfiguration(.init(pointSize: size, weight: .regular)) ?? NSImage()
    let button = NSButton(image: image, target: nil, action: nil)
    button.isBordered = false
    button.bezelStyle = .regularSquare
    button.toolTip = tooltip
    button.contentTintColor = .secondaryLabelColor
    button.onAction(handler)
    return button
  }

  static func separator() -> NSView {
    let box = NSBox()
    box.boxType = .separator
    return fill(box)
  }

  static func numberField(_ value: Double, range: ClosedRange<Double>, decimals: Int, width: CGFloat,
                          handler: @escaping (Double) -> Void) -> NSTextField {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.usesGroupingSeparator = false
    formatter.minimumFractionDigits = 0
    formatter.maximumFractionDigits = decimals
    formatter.minimum = NSNumber(value: range.lowerBound)
    formatter.maximum = NSNumber(value: range.upperBound)
    let field = NSTextField(string: formatter.string(from: NSNumber(value: value)) ?? "")
    field.formatter = formatter
    field.controlSize = .small
    field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    field.alignment = .right
    field.cell?.sendsActionOnEndEditing = true
    field.widthAnchor.constraint(equalToConstant: width).isActive = true
    field.onAction { [weak field] in
      guard let field, let number = formatter.number(from: field.stringValue) else { return }
      handler(min(range.upperBound, max(range.lowerBound, number.doubleValue)))
    }
    return field
  }

  static func formatDB(_ db: Double) -> String {
    String(format: "%@%.1f dB", db > 0.05 ? "+" : "", abs(db) < 0.05 ? 0 : db)
  }

  static func formatHz(_ hz: Double) -> String {
    hz >= 1000 ? String(format: hz >= 10_000 ? "%.0fk" : "%.1fk", hz / 1000) : String(format: "%.0f", hz)
  }
}

/// A pull-down whose menu is built each time it opens.
final class MenuButton: NSPopUpButton, NSMenuDelegate {
  var make: (() -> NSMenu)?

  override func setTitle(_ string: String) {
    removeAllItems()
    addItem(withTitle: string)
    menu?.delegate = self
    menu?.autoenablesItems = false
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    guard let fresh = make?() else { return }
    while menu.items.count > 1 { menu.removeItem(at: 1) }
    for item in fresh.items { fresh.removeItem(item); menu.addItem(item) }
  }
}

/// A softly tinted box that groups related controls.
final class Card: NSStackView {
  init(_ views: [NSView] = [], spacing: CGFloat = 8) {
    super.init(frame: .zero)
    orientation = .vertical
    alignment = .leading
    self.spacing = spacing
    edgeInsets = NSEdgeInsets(top: UI.cardInset, left: UI.cardInset, bottom: UI.cardInset, right: UI.cardInset)
    wantsLayer = true
    views.forEach(addArrangedSubview)
    UI.fill(self)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override var wantsUpdateLayer: Bool { true }
  override func updateLayer() {
    layer?.cornerRadius = 9
    layer?.cornerCurve = .continuous
    effectiveAppearance.performAsCurrentDrawingAppearance {
      layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.055).cgColor
    }
  }
}

/// Name, slider and value on one line. Double-click the name to go back to the default.
final class SliderRow: NSStackView {
  private let slider: NSSlider
  private let value: NSTextField
  private let name: NSTextField
  private let format: (Double) -> String

  init(_ title: String, _ range: ClosedRange<Double>, reset: Double, width: CGFloat = UI.cardWidth, tooltip: String,
       format: @escaping (Double) -> String, handler: @escaping (Double) -> Void) {
    self.format = format
    name = UI.label(title, color: .labelColor)
    value = UI.value(width: 58)
    // The slider settles on the default when it comes close, so "unchanged" is easy to find again.
    let snap = (range.upperBound - range.lowerBound) * 0.018
    slider = UI.slider(reset, range) { handler(abs($0 - reset) < snap ? reset : $0) }
    super.init(frame: .zero)
    orientation = .horizontal
    alignment = .centerY
    spacing = 8
    name.widthAnchor.constraint(equalToConstant: 92).isActive = true
    slider.setAccessibilityLabel(title)
    for view in [name, slider, value] { view.toolTip = tooltip; addArrangedSubview(view) }
    let click = NSClickGestureRecognizer(target: self, action: #selector(resetToDefault))
    click.numberOfClicksRequired = 2
    name.addGestureRecognizer(click)
    self.reset = { handler(reset) }
    fixedWidth = widthAnchor.constraint(equalToConstant: width)
    fixedWidth.isActive = true
  }

  private var fixedWidth: NSLayoutConstraint!
  func fit(_ width: CGFloat) { fixedWidth.constant = width }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  private var reset: () -> Void = {}
  @objc private func resetToDefault() { reset() }

  func set(_ v: Double, enabled: Bool = true) {
    slider.doubleValue = v
    slider.isEnabled = enabled
    value.stringValue = format(v)
    value.textColor = enabled ? .labelColor : .tertiaryLabelColor
    name.textColor = enabled ? .labelColor : .tertiaryLabelColor
  }
}

/// The menu's pages: an icon over a short name.
final class PageBar: NSView {
  private let items: [(title: String, symbol: String)]
  private let handler: (Int) -> Void
  private var images: [NSImage?] = []
  private var hovered: Int?
  var selected = 0 { didSet { needsDisplay = true; NSAccessibility.post(element: self, notification: .selectedChildrenChanged) } }

  init(_ items: [(title: String, symbol: String)], handler: @escaping (Int) -> Void) {
    self.items = items
    self.handler = handler
    super.init(frame: .zero)
    images = items.map { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.title)?.withSymbolConfiguration(.init(pointSize: 14, weight: .medium)) }
    heightAnchor.constraint(equalToConstant: 44).isActive = true
    UI.fill(self)
    setAccessibilityElement(true)
    setAccessibilityRole(.tabGroup)
    setAccessibilityLabel("Pages")
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  private func rect(_ i: Int) -> NSRect {
    let w = bounds.width / CGFloat(items.count)
    return NSRect(x: CGFloat(i) * w, y: 0, width: w, height: bounds.height).insetBy(dx: 1.5, dy: 0)
  }

  override func draw(_ dirtyRect: NSRect) {
    for (i, item) in items.enumerated() {
      let r = rect(i), on = i == selected
      if on || i == hovered {
        (on ? NSColor.controlAccentColor.withAlphaComponent(0.2) : NSColor.labelColor.withAlphaComponent(0.06)).setFill()
        NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
      }
      let color = on ? NSColor.controlAccentColor : NSColor.secondaryLabelColor
      if let image = images[i] {
        let tinted = image.withSymbolConfiguration(.init(paletteColors: [color])) ?? image, size = tinted.size
        tinted.draw(in: NSRect(x: r.midX - size.width / 2, y: 29 - size.height / 2, width: size.width, height: size.height))
      }
      let text = NSAttributedString(string: item.title, attributes: [
        .font: NSFont.systemFont(ofSize: 10, weight: on ? .semibold : .regular), .foregroundColor: on ? NSColor.labelColor : NSColor.secondaryLabelColor])
      text.draw(at: NSPoint(x: r.midX - text.size().width / 2, y: 3))
    }
  }

  private func index(_ event: NSEvent) -> Int? {
    let x = convert(event.locationInWindow, from: nil).x
    let i = Int(x / (bounds.width / CGFloat(items.count)))
    return items.indices.contains(i) ? i : nil
  }

  override func mouseDown(with event: NSEvent) { if let i = index(event) { handler(i) } }
  override func mouseMoved(with event: NSEvent) { let i = index(event); if i != hovered { hovered = i; needsDisplay = true } }
  override func mouseExited(with event: NSEvent) { hovered = nil; needsDisplay = true }
  override func updateTrackingAreas() {
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
  }

  override var acceptsFirstResponder: Bool { true }
  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 123: handler(max(0, selected - 1))
    case 124: handler(min(items.count - 1, selected + 1))
    default: super.keyDown(with: event)
    }
  }

  override func accessibilityChildren() -> [Any]? {
    items.indices.map { i in
      AccessibleItem(parent: self, frame: rect(i), role: .radioButton, label: items[i].title, value: i == selected ? "1" : "0",
                     press: { [weak self] in self?.handler(i) })
    }
  }
}

/// Makes one part of a custom-drawn view reachable for VoiceOver.
final class AccessibleItem: NSAccessibilityElement {
  private let press: (() -> Void)?
  private let step: ((Double) -> Void)?

  init(parent: NSView, frame: NSRect, role: NSAccessibility.Role, label: String, value: String,
       press: (() -> Void)? = nil, step: ((Double) -> Void)? = nil) {
    self.press = press
    self.step = step
    super.init()
    setAccessibilityParent(parent)
    setAccessibilityRole(role)
    setAccessibilityLabel(label)
    setAccessibilityValue(value)
    setAccessibilityFrameInParentSpace(frame)
  }

  override func accessibilityPerformPress() -> Bool { press?(); return press != nil }
  override func accessibilityPerformIncrement() -> Bool { step?(1); return step != nil }
  override func accessibilityPerformDecrement() -> Bool { step?(-1); return step != nil }
}

/// A tab's view inside the popover.
protocol PanelContent: NSView {
  /// Re-reads the controller's settings into the controls.
  func refresh()
}

/// What pages can ask of the menu around them.
protocol PanelHost: AnyObject {
  func layoutChanged()
  /// Shows a name field at the top of the menu.
  func askForName(_ prompt: String, initial: String, done: @escaping (String) -> Void)
  func openHeadphones()
}
