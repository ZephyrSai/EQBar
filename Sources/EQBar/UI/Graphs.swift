import AppKit
import EQBarCore

/// Live spectrum of what you hear with the tone curve on top.
/// In Expert mode the bands can be dragged: sideways for frequency, up and down for gain, scroll for width.
/// The analyzer only runs (and the audio thread only feeds it) while this view is on screen.
final class SpectrumView: NSView {
  private let controller: EQBarController
  private let showsSpectrum: Bool
  private var analyzer: SpectrumAnalyzer?
  private var timer: Timer?
  private var lastWritten: Int64 = -1
  private let bars = BarsView()
  private let front = FrontView()
  private let curveFrequencies = EQMath.logFrequencies(count: 140)
  private var curve: [Double] = []
  private var total: [Double] = []
  private var bands: [EQBand] = []
  private var active: UUID?
  /// Half the graph's height in dB; grows when the whole curve needs more room.
  private var rangeDB = 15.0

  init(controller: EQBarController, showsSpectrum: Bool, height: CGFloat) {
    self.controller = controller
    self.showsSpectrum = showsSpectrum
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    heightAnchor.constraint(equalToConstant: height).isActive = true
    UI.fill(self)
    wantsLayer = true
    layer?.cornerRadius = 9
    layer?.masksToBounds = true
    front.content = { [weak self] in self?.drawFront() }
    for view in [bars, front] {
      view.autoresizingMask = [.width, .height]
      view.frame = bounds
      addSubview(view)
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel("Tone curve and spectrum")
    refreshCurve()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    window == nil ? stop() : start()
  }

  /// The graph handles the mouse itself, not the views inside it.
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

  private func start() {
    guard showsSpectrum, timer == nil else { return }
    analyzer = SpectrumAnalyzer()
    controller.analyzerActive = true
    let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  private func stop() {
    timer?.invalidate()
    timer = nil
    analyzer = nil
    if showsSpectrum { controller.analyzerActive = false }
  }

  private func tick() {
    guard let analyzer else { return }
    if let ring = controller.analyzerRing, ring.totalWritten != lastWritten {
      lastWritten = ring.totalWritten
      if !analyzer.update(from: ring, sampleRate: controller.sampleRate) { analyzer.decay() }
    } else {
      analyzer.decay()
    }
    bars.show(analyzer.levels)
  }

  func refreshCurve() {
    let eq = controller.settings.sound.eq
    curve = controller.equalizerResponse(at: curveFrequencies)
    total = controller.response(at: curveFrequencies)
    bands = eq.mode == .expert && eq.enabled ? eq.expert.filter(\.enabled) : []
    if active == nil { rangeDB = min(30, max(15, ((curve + total).map(abs).max() ?? 0) + 2)) }     // not while dragging
    toolTip = eq.mode == .expert ? "Drag a band to move it, scroll over it to change its width, double-click to add one" : nil
    front.needsDisplay = true
  }

  // MARK: Geometry

  private func x(_ frequency: Double) -> CGFloat { CGFloat(log(frequency / 20) / log(1000)) * bounds.width }
  private func frequency(_ x: CGFloat) -> Double { 20 * pow(1000, Double(min(max(x / bounds.width, 0), 1))) }

  private func y(_ db: Double) -> CGFloat {
    bounds.midY + CGFloat(max(-rangeDB, min(rangeDB, db)) / rangeDB) * (bounds.height / 2 - 7)
  }
  private func gain(_ y: CGFloat) -> Double { max(-rangeDB, min(rangeDB, Double((y - bounds.midY) / (bounds.height / 2 - 7)) * rangeDB)) }
  private func point(_ band: EQBand) -> NSPoint { NSPoint(x: x(min(20_000, max(20, band.frequency))), y: y(band.type.usesGain ? band.gain : 0)) }

  // MARK: Dragging bands

  private func band(at p: NSPoint) -> EQBand? {
    bands.map { ($0, hypot(point($0).x - p.x, point($0).y - p.y)) }.filter { $0.1 < 12 }.min { $0.1 < $1.1 }?.0
  }

  private func edit(_ id: UUID, _ body: (inout EQBand) -> Void) {
    controller.updateEQ { eq in if let i = eq.expert.firstIndex(where: { $0.id == id }) { body(&eq.expert[i]) } }
  }

  override func mouseDown(with event: NSEvent) {
    guard controller.settings.sound.eq.mode == .expert else { return }
    let p = convert(event.locationInWindow, from: nil)
    active = band(at: p)?.id
    if active == nil, event.clickCount == 2 {
      let new = EQBand(type: .peak, frequency: frequency(p.x).rounded(), gain: (gain(p.y) * 2).rounded() / 2, q: 1)
      active = new.id
      controller.updateEQ { $0.expert.append(new) }
    }
    front.needsDisplay = true
  }

  override func mouseDragged(with event: NSEvent) {
    guard let active else { return }
    let p = convert(event.locationInWindow, from: nil), f = frequency(p.x), g = (gain(p.y) * 10).rounded() / 10
    edit(active) { band in
      band.frequency = f >= 1000 ? (f / 10).rounded() * 10 : f.rounded()
      if band.type.usesGain { band.gain = abs(g) < 0.4 ? 0 : g }
    }
  }

  override func mouseUp(with event: NSEvent) { active = nil; refreshCurve() }

  override func scrollWheel(with event: NSEvent) {
    guard let band = band(at: convert(event.locationInWindow, from: nil)), event.scrollingDeltaY != 0 else { return super.scrollWheel(with: event) }
    edit(band.id) { $0.q = min(12, max(0.1, $0.q * pow(1.01, Double(event.scrollingDeltaY)))) }
  }

  // MARK: Drawing

  private func path(_ values: [Double]) -> NSBezierPath {
    let path = NSBezierPath()
    for (i, f) in curveFrequencies.enumerated() {
      let p = NSPoint(x: x(f), y: y(values[i]))
      i == 0 ? path.move(to: p) : path.line(to: p)
    }
    return path
  }

  private func drawFront() {
    NSColor.labelColor.withAlphaComponent(0.08).setFill()
    for f in [100.0, 1000, 10_000] { NSRect(x: x(f), y: 0, width: 1, height: bounds.height).fill() }
    NSRect(x: 0, y: y(0), width: bounds.width, height: 1).fill()

    let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: NSColor.secondaryLabelColor]
    for (f, text) in [(100.0, "100"), (1000, "1k"), (10_000, "10k")] {
      NSAttributedString(string: text, attributes: small).draw(at: NSPoint(x: x(f) + 3, y: 2))
    }

    guard !curve.isEmpty else { return }
    // Everything together (bass, headphone and low-volume correction included), when it differs from the equalizer.
    if zip(curve, total).contains(where: { abs($0 - $1) > 0.1 }) {
      let everything = path(total)
      everything.lineWidth = 1.5
      everything.setLineDash([3, 3], count: 2, phase: 0)
      NSColor.secondaryLabelColor.setStroke()
      everything.stroke()
    }
    let on = controller.settings.sound.eq.enabled, line = path(curve)
    let area = path(curve)
    area.line(to: NSPoint(x: bounds.maxX, y: y(0)))
    area.line(to: NSPoint(x: 0, y: y(0)))
    area.close()
    (on ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).withAlphaComponent(0.14).setFill()
    area.fill()
    line.lineWidth = 2
    (on ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setStroke()
    line.stroke()

    for band in bands {
      let p = point(band), r: CGFloat = band.id == active ? 6 : 4.5
      let dot = NSBezierPath(ovalIn: NSRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
      NSColor.white.setFill()
      dot.fill()
      NSColor.controlAccentColor.setStroke()
      dot.lineWidth = 1.5
      dot.stroke()
      if band.id == active {
        let text = NSAttributedString(string: "\(UI.formatHz(band.frequency)) Hz  \(UI.formatDB(band.gain))", attributes: [
          .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.labelColor])
        let size = text.size(), tx = min(max(p.x - size.width / 2, 4), bounds.width - size.width - 4)
        text.draw(at: NSPoint(x: tx, y: p.y > bounds.midY ? p.y - 22 : p.y + 9))
      }
    }
  }
}

/// A row of vertical bands you can draw across. Used for 10 bands, 31 bands and each app's equalizer.
final class BandsView: NSView {
  private let frequencies: [Double]
  private let changed: ([Double]) -> Void
  private let limit = 12.0
  private let bottom: CGFloat = 14, top: CGFloat = 13
  private var lastIndex: Int?
  private var hovered: Int? { didSet { if hovered != oldValue { needsDisplay = true } } }
  var values: [Double] { didSet { if values != oldValue { needsDisplay = true } } }
  var dimmed = false { didSet { needsDisplay = true } }

  init(frequencies: [Double], width: CGFloat, height: CGFloat, changed: @escaping ([Double]) -> Void) {
    self.frequencies = frequencies
    self.changed = changed
    values = Array(repeating: 0, count: frequencies.count)
    super.init(frame: .zero)
    heightAnchor.constraint(equalToConstant: height).isActive = true
    UI.fill(self, width)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Equalizer bands")
    toolTip = "Drag across the bands to draw a curve. Double-click a band to reset it."
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  private var step: CGFloat { bounds.width / CGFloat(frequencies.count) }
  private func centre(_ i: Int) -> CGFloat { (CGFloat(i) + 0.5) * step }
  private func y(_ v: Double) -> CGFloat { bottom + CGFloat((v + limit) / (2 * limit)) * (bounds.height - bottom - top - 8) + 4 }

  override func draw(_ dirtyRect: NSRect) {
    let many = frequencies.count > 12, track: CGFloat = many ? 2 : 3, zero = y(0)
    let accent = dimmed ? NSColor.tertiaryLabelColor : NSColor.controlAccentColor
    NSColor.labelColor.withAlphaComponent(0.12).setFill()
    NSRect(x: 0, y: zero - 0.5, width: bounds.width, height: 1).fill()
    for (i, v) in values.enumerated() {
      let cx = centre(i), knob = y(v)
      NSColor.labelColor.withAlphaComponent(i == hovered ? 0.22 : 0.12).setFill()
      NSBezierPath(roundedRect: NSRect(x: cx - track / 2, y: y(-limit), width: track, height: y(limit) - y(-limit)), xRadius: track / 2, yRadius: track / 2).fill()
      accent.setFill()
      NSRect(x: cx - track / 2, y: min(zero, knob), width: track, height: abs(knob - zero)).fill()
      let w: CGFloat = many ? min(8, step - 2) : 16, h: CGFloat = many ? 5 : 8
      let handle = NSBezierPath(roundedRect: NSRect(x: cx - w / 2, y: knob - h / 2, width: w, height: h), xRadius: h / 2, yRadius: h / 2)
      (dimmed ? NSColor.secondaryLabelColor : (many ? accent : NSColor.white)).setFill()
      handle.fill()
      if !many { accent.setStroke(); handle.lineWidth = 1.5; handle.stroke() }

      func text(_ s: String, _ color: NSColor, at ty: CGFloat) {
        let t = NSAttributedString(string: s, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: color])
        t.draw(at: NSPoint(x: min(max(0, cx - t.size().width / 2), bounds.width - t.size().width), y: ty))
      }
      if !many || i % 5 == 2 { text(UI.shortHz(frequencies[i]), .secondaryLabelColor, at: 0) }
      if i == hovered || (!many && abs(v) > 0.01) {
        let number = String(format: v == v.rounded() ? "%+.0f" : "%+.1f", v)
        text(many ? "\(UI.shortHz(frequencies[i]))  \(number)" : number, .labelColor, at: bounds.height - 11)
      }
    }
  }

  private func index(_ p: NSPoint) -> Int { min(values.count - 1, max(0, Int(p.x / step))) }

  private func apply(_ p: NSPoint) {
    let i = index(p), raw = Double((p.y - y(-limit)) / (y(limit) - y(-limit))) * 2 * limit - limit
    let v = min(limit, max(-limit, (raw * 2).rounded() / 2)), snapped = abs(v) < 0.6 ? 0 : v
    var new = values
    // Fill in bands a quick drag jumped over.
    if let from = lastIndex, abs(from - i) > 1 {
      for j in min(from, i)...max(from, i) { new[j] = ((values[from] + (snapped - values[from]) * Double(abs(j - from)) / Double(abs(i - from))) * 2).rounded() / 2 }
    }
    new[i] = snapped
    lastIndex = i
    hovered = i
    values = new
    changed(new)
  }

  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    lastIndex = nil
    if event.clickCount == 2 { set(index(p), 0) } else { apply(p) }
  }
  override func mouseDragged(with event: NSEvent) { apply(convert(event.locationInWindow, from: nil)) }
  override func mouseUp(with event: NSEvent) { lastIndex = nil }
  override func mouseMoved(with event: NSEvent) { hovered = index(convert(event.locationInWindow, from: nil)) }
  override func mouseExited(with event: NSEvent) { hovered = nil }
  override func updateTrackingAreas() {
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
  }

  private func set(_ i: Int, _ v: Double) {
    var new = values
    new[i] = min(limit, max(-limit, v))
    values = new
    changed(new)
  }

  override func accessibilityChildren() -> [Any]? {
    values.indices.map { i in
      AccessibleItem(parent: self, frame: NSRect(x: CGFloat(i) * step, y: 0, width: step, height: bounds.height), role: .slider,
                     label: "\(UI.shortHz(frequencies[i])) hertz", value: UI.formatDB(values[i]),
                     step: { [weak self] in if let self { self.set(i, self.values[i] + $0) } })
    }
  }
}

/// A small, still picture of one curve.
final class CurveView: NSView {
  private let frequencies = EQMath.logFrequencies(count: 90, from: 20, to: 1000)
  var bands: [EQBand] = [] { didSet { if bands != oldValue { needsDisplay = true } } }
  var active = true { didSet { needsDisplay = true } }

  init(width: CGFloat, height: CGFloat) {
    super.init(frame: .zero)
    heightAnchor.constraint(equalToConstant: height).isActive = true
    UI.fill(self, width)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func draw(_ dirtyRect: NSRect) {
    let values = EQMath.response(bands.map { $0.biquad(sampleRate: 96_000) }, at: frequencies, sampleRate: 96_000)
    let zero = bounds.height * 0.3, scale = (bounds.height - zero - 4) / 18
    func point(_ i: Int) -> NSPoint { NSPoint(x: bounds.width * CGFloat(i) / CGFloat(values.count - 1), y: max(2, zero + CGFloat(values[i]) * scale)) }
    let color = active ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor
    NSColor.labelColor.withAlphaComponent(0.1).setFill()
    NSRect(x: 0, y: zero, width: bounds.width, height: 1).fill()
    let line = NSBezierPath()
    for i in values.indices { i == 0 ? line.move(to: point(i)) : line.line(to: point(i)) }
    let area = line.copy() as! NSBezierPath
    area.line(to: NSPoint(x: bounds.width, y: zero))
    area.line(to: NSPoint(x: 0, y: zero))
    color.withAlphaComponent(0.15).setFill()
    area.fill()
    color.setStroke()
    line.lineWidth = 2
    line.stroke()
    for (f, text) in [(50.0, "50 Hz"), (200, "200 Hz")] {
      let label = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor])
      label.draw(at: NSPoint(x: bounds.width * CGFloat(log(f / 20) / log(50)) + 2, y: 1))
    }
  }
}

/// Left and right level under the volume slider; orange from the right is the limiter working.
final class MeterView: NSView {
  private let controller: EQBarController
  private var timer: Timer?
  private var left: CGFloat = 0, right: CGFloat = 0, limiting: CGFloat = 0
  private let tracks = [CALayer(), CALayer()]

  init(controller: EQBarController) {
    self.controller = controller
    super.init(frame: .zero)
    heightAnchor.constraint(equalToConstant: 7).isActive = true
    UI.fill(self)
    toolTip = "Level, left and right. Orange means the limiter is holding back peaks."
    layerContentsRedrawPolicy = .never
    wantsLayer = true
    for track in tracks {
      track.cornerRadius = 1.5
      track.masksToBounds = true
      for part in [CALayer(), CALayer()] {
        part.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        track.addSublayer(part)
      }
      layer?.addSublayer(track)
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    timer?.invalidate()
    timer = nil
    guard window != nil else { return }
    let timer = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] _ in self?.tick() }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  private func tick() {
    func scaled(_ peak: Float) -> CGFloat { peak <= 0.001 ? 0 : CGFloat(1 + 20 * log10(Double(min(peak, 1))) / 60) }
    let m = controller.meters
    let new = (scaled(m?.outputPeakLeft ?? 0), scaled(m?.outputPeakRight ?? 0), CGFloat(min(12, m?.reduction ?? 0)) / 12)
    guard abs(new.0 - left) + abs(new.1 - right) + abs(new.2 - limiting) > 0.002 else { return }
    (left, right, limiting) = new
    place()
  }

  private func place() {
    for (track, (row, level)) in zip(tracks, [(CGFloat(4), left), (0, right)]) {
      track.frame = CGRect(x: 0, y: row, width: bounds.width, height: 3)
      track.sublayers?[0].frame = CGRect(x: 0, y: 0, width: bounds.width * level, height: 3)
      let orange = limiting > 0.01 ? bounds.width * 0.3 * limiting : 0
      track.sublayers?[1].frame = CGRect(x: bounds.width - orange, y: 0, width: orange, height: 3)
    }
  }

  private func colours() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      for track in tracks {
        track.backgroundColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
        track.sublayers?[0].backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        track.sublayers?[1].backgroundColor = NSColor.systemOrange.cgColor
      }
    }
  }

  override func layout() { super.layout(); place(); colours() }
  override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); colours() }

  /// Only for pictures of the menu; on screen the layers show themselves.
  override func draw(_ dirtyRect: NSRect) {
    for (row, level) in [(CGFloat(4), left), (0, right)] {
      let track = NSRect(x: 0, y: row, width: bounds.width, height: 3)
      let clip = NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5)
      NSColor.labelColor.withAlphaComponent(0.1).setFill()
      clip.fill()
      NSGraphicsContext.saveGraphicsState()
      clip.addClip()
      NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
      NSRect(x: 0, y: row, width: bounds.width * level, height: 3).fill()
      if limiting > 0.01 {
        NSColor.systemOrange.setFill()
        NSRect(x: bounds.width * (1 - 0.3 * limiting), y: row, width: bounds.width * 0.3 * limiting, height: 3).fill()
      }
      NSGraphicsContext.restoreGraphicsState()
    }
  }
}

/// Spectrum bars as one shape. A view that redraws itself 30 times a second makes macOS set aside
/// about 100 MB of graphics memory for the app; moving a layer costs next to nothing.
private final class BarsView: NSView {
  private let shape = CAShapeLayer()
  private var levels: [Float] = []

  init() {
    super.init(frame: .zero)
    layerContentsRedrawPolicy = .never
    layer = shape
    wantsLayer = true
    shape.actions = ["path": NSNull(), "fillColor": NSNull(), "backgroundColor": NSNull()]
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func show(_ new: [Float]) {
    guard new != levels || shape.path == nil else { return }
    levels = new
    shape.path = path()
  }

  private func path() -> CGPath {
    let path = CGMutablePath(), width = bounds.width / CGFloat(max(1, levels.count))
    for (i, level) in levels.enumerated() {
      let height = CGFloat((Double(level) + 90) / 90) * bounds.height
      if height > 0.5 { path.addRect(CGRect(x: CGFloat(i) * width + 0.5, y: 0, width: max(1, width - 1), height: height)) }
    }
    return path
  }

  private func colours() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      shape.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor
      shape.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
    }
  }

  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); colours() }
  override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); colours() }

  /// Only for pictures of the menu; on screen the layer shows itself.
  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    NSColor.labelColor.withAlphaComponent(0.06).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
    NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
    context.addPath(path())
    context.fillPath()
  }
}

private final class FrontView: NSView {
  var content: (() -> Void)?
  override func draw(_ dirtyRect: NSRect) { content?() }
}

/// Seen from above: you, two speakers as far apart as Width says, sound crossing over, and the room around you.
final class SpaceView: NSView {
  var space = SpaceSettings() { didSet { if space != oldValue { needsDisplay = true } } }

  init(width: CGFloat, height: CGFloat) {
    super.init(frame: .zero)
    heightAnchor.constraint(equalToConstant: height).isActive = true
    UI.fill(self, width)
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel("Picture of the listening space")
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func draw(_ dirtyRect: NSRect) {
    let accent = NSColor.controlAccentColor
    let head = NSPoint(x: bounds.midX, y: bounds.height * 0.27)
    let on = space.roomEnabled && space.mix > 0
    NSColor.labelColor.withAlphaComponent(0.055).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()

    if on {
      // The room, and the echoes that fill it.
      let size = CGFloat((space.room.shape.size - 0.018) / 0.046), w = bounds.width * (0.56 + 0.4 * size), h = bounds.height * (0.74 + 0.16 * size)
      let walls = NSBezierPath(roundedRect: NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h), xRadius: 10, yRadius: 10)
      accent.withAlphaComponent(0.05 + 0.1 * space.mix).setFill()
      walls.fill()
      accent.withAlphaComponent(0.5).setStroke()
      walls.lineWidth = 1.5
      walls.stroke()
      NSGraphicsContext.saveGraphicsState()
      walls.addClip()
      for ring in 1...7 {
        let r = CGFloat(ring) * 24 * (0.8 + 0.5 * size)
        accent.withAlphaComponent(CGFloat(space.mix) * 0.5 * pow(0.78, CGFloat(ring))).setStroke()
        let circle = NSBezierPath(ovalIn: NSRect(x: head.x - r, y: head.y - r, width: 2 * r, height: 2 * r))
        circle.lineWidth = 1.2
        circle.stroke()
      }
      NSGraphicsContext.restoreGraphicsState()
    }

    let spread = space.mono ? 0 : CGFloat(34 + 58 * (space.width - 0.5) / 1.1), speakerY = bounds.height * 0.77
    let speakers = space.mono ? [CGFloat(0)] : [-spread, spread]
    for offset in speakers {
      let speaker = NSPoint(x: head.x + offset, y: speakerY), near = offset < 0 ? -8.0 : 8.0
      func beam(to ear: CGFloat, _ alpha: CGFloat, _ width: CGFloat) {
        let line = NSBezierPath()
        line.move(to: NSPoint(x: speaker.x, y: speaker.y - 8))
        line.line(to: NSPoint(x: head.x + ear, y: head.y + 5))
        line.lineWidth = width
        accent.withAlphaComponent(alpha).setStroke()
        line.stroke()
      }
      beam(to: space.mono ? 0 : near, 0.75, 1.6)
      if !space.mono && space.crossfeed > 0 { beam(to: -near, 0.12 + 0.5 * space.crossfeed, 1.2) }
      let box = NSBezierPath(roundedRect: NSRect(x: speaker.x - 7, y: speaker.y - 8, width: 14, height: 16), xRadius: 3, yRadius: 3)
      NSColor.labelColor.withAlphaComponent(0.85).setFill()
      box.fill()
      NSColor.windowBackgroundColor.setFill()
      NSBezierPath(ovalIn: NSRect(x: speaker.x - 4, y: speaker.y - 6, width: 8, height: 8)).fill()
    }
    NSColor.labelColor.withAlphaComponent(0.85).setFill()
    NSBezierPath(ovalIn: NSRect(x: head.x - 8, y: head.y - 8, width: 16, height: 16)).fill()
    for ear in [-9.5, 6.5] { NSBezierPath(roundedRect: NSRect(x: head.x + ear, y: head.y - 4, width: 3, height: 8), xRadius: 1.5, yRadius: 1.5).fill() }
  }
}

extension UI {
  static func shortHz(_ hz: Double) -> String {
    hz < 1000 ? String(format: "%.0f", hz.rounded()) : String(format: hz.truncatingRemainder(dividingBy: 1000) < 1 ? "%.0fk" : "%.1fk", hz / 1000)
  }
  static func percent(_ v: Double) -> String { String(format: "%.0f%%", v * 100) }
}
