import Accelerate
import CoreAudio
import Foundation

/// Development aid: `EQBAR_SELFTEST=BlackHole2ch_UID[,another device's UID][,quick]` runs the real engine on
/// virtual outputs, with real taps on one quiet test player, and measures what arrives at each output.
/// It never touches other apps, the default output or the settings, so it's safe to run while music plays.
public enum SelfTest {
  /// Reads a tap on what EQBar sends to one device, on that device's own clock.
  private final class Probe {
    private var tap = AudioObjectID(kAudioObjectUnknown), aggregate = AudioObjectID(kAudioObjectUnknown), proc: AudioDeviceIOProcID?
    let uid: String, rate: Double
    private let capacity: Int, data: UnsafeMutablePointer<Float>
    private(set) var frames = 0
    private var times: UnsafeMutablePointer<(frame: Int, host: UInt64)>, timeCount = 0

    init(process: AudioObjectID, device uid: String, seconds: Double) throws {
      self.uid = uid
      capacity = Int(seconds * 192_000)
      data = .allocate(capacity: capacity * 2)
      data.initialize(repeating: 0, count: capacity * 2)
      times = .allocate(capacity: 65_536)
      times.initialize(repeating: (0, 0), count: 65_536)
      rate = Devices.id(uid: uid).map(Devices.nominalSampleRate) ?? 48_000
      let description = CATapDescription(processes: [process], deviceUID: uid, stream: 0)
      description.isPrivate = true
      description.muteBehavior = .unmuted
      try check(AudioHardwareCreateProcessTap(description, &tap), "Creating a probe")
      let parts: [String: Any] = [
        kAudioAggregateDeviceNameKey: "EQBar probe", kAudioAggregateDeviceUIDKey: "eqbar.probe." + UUID().uuidString,
        kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: AudioObject.getString(tap, .init(kAudioTapPropertyUID)) ?? ""]]
      ]
      try check(AudioHardwareCreateAggregateDevice(parts as CFDictionary, &aggregate), "Creating the probe device")
      try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { [unowned self] _, input, time, _, _ in self.read(input, time.pointee.mHostTime) }, "Probe callback")
      try check(AudioDeviceStart(aggregate, proc), "Starting the probe")
    }

    private func read(_ list: UnsafePointer<AudioBufferList>, _ host: UInt64) {
      let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
      guard let b = buffers.last, let source = b.mData?.assumingMemoryBound(to: Float.self) else { return }
      let channels = max(1, Int(b.mNumberChannels)), n = Int(b.mDataByteSize) / (4 * channels)
      guard frames + n <= capacity else { return }
      if timeCount < 65_536 { times[timeCount] = (frames, host); timeCount += 1 }
      for i in 0..<n {
        data[(frames + i) * 2] = source[i * channels]
        data[(frames + i) * 2 + 1] = source[i * channels + min(1, channels - 1)]
      }
      frames += n
    }

    /// When the tone first arrived, in milliseconds of the Mac's own clock.
    func onset(above threshold: Float) -> Double? {
      guard let frame = (0..<frames).first(where: { abs(data[$0 * 2]) > threshold }),
            let mark = (0..<timeCount).last(where: { times[$0].frame <= frame }) else { return nil }
      var base = mach_timebase_info_data_t()
      mach_timebase_info(&base)
      return Double(times[mark].host) * Double(base.numer) / Double(base.denom) / 1e6 + Double(frame - times[mark].frame) / rate * 1000
    }

    /// What arrived during the last `seconds`.
    func last(_ seconds: Double, channel: Int) -> [Double] {
      let n = min(frames, Int(seconds * rate)), start = frames - n
      return (0..<n).map { Double(data[(start + $0) * 2 + channel]) }
    }

    func stop() {
      if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
      proc = nil
      if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
      if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
      aggregate = AudioObjectID(kAudioObjectUnknown)
      tap = AudioObjectID(kAudioObjectUnknown)
    }

    deinit { stop(); data.deallocate(); times.deallocate() }
  }

  /// Best-fitting tone near `f`, and everything that isn't that tone.
  private static func fit(_ x: [Double], _ f: Double, _ rate: Double) -> (level: Double, residual: Double, worst: Double) {
    guard x.count > 4_800 else { return (0, 1, 1) }
    var best = (level: 0.0, residual: 1e9, worst: 0.0), centre = f, span = 0.5
    for _ in 0..<5 {
      let middle = centre
      for step in -6...6 {
        let w = 2 * Double.pi * (middle + Double(step) / 6 * span) / rate
        var ss = 0.0, cc = 0.0, sc = 0.0, xs = 0.0, xc = 0.0
        for i in x.indices { let s = sin(w * Double(i)), c = cos(w * Double(i)); ss += s * s; cc += c * c; sc += s * c; xs += x[i] * s; xc += x[i] * c }
        let d = ss * cc - sc * sc, a = (xs * cc - xc * sc) / d, b = (xc * ss - xs * sc) / d
        var energy = 0.0, worst = 0.0
        for i in x.indices { let r = x[i] - a * sin(w * Double(i)) - b * cos(w * Double(i)); energy += r * r; worst = max(worst, abs(r)) }
        let residual = (energy / Double(x.count)).squareRoot()
        if residual < best.residual { best = ((a * a + b * b).squareRoot(), residual, worst); centre = middle + Double(step) / 6 * span }
      }
      span /= 5
    }
    return best
  }

  private static func db(_ v: Double) -> Double { 20 * log10(max(v, 1e-12)) }
  private static func wait(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
  private static func cpuSeconds() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
  }

  /// Returns true when everything passed. Prints as it goes.
  public static func run(devices uids: [String], quick: Bool = false) -> Bool {
    setvbuf(stdout, nil, _IOLBF, 0)
    var passed = true
    func report(_ ok: Bool, _ text: String) { print(ok ? "ok    " : "FAIL  ", text); if !ok { passed = false } }
    guard CapturePermission.status == .authorized else { print("FAIL   no permission to capture sound yet"); return false }
    guard uids.allSatisfy({ Devices.id(uid: $0) != nil }), let main = uids.first.flatMap(Devices.id(uid:)) else { print("FAIL   device not found"); return false }

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("eqbar-selftest-\(getpid())", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    // Two seconds of silence, then left 1 kHz and right 1.7 kHz, 40 dB down.
    let tone = folder.appendingPathComponent("tone.wav")
    // Real speakers get a tone too quiet to hear, and keep their format.
    let virtual = uids.compactMap(Devices.id(uid:)).allSatisfy { Devices.transportType($0) == kAudioDeviceTransportTypeVirtual }
    let level = virtual ? 0.01 : 0.0001
    var samples = [Float](repeating: 0, count: 48_000 * 2 * 60)
    for i in 96_000..<(samples.count / 2) {
      samples[i * 2] = Float(level * sin(2 * .pi * 1000 * Double(i) / 48_000))
      samples[i * 2 + 1] = Float(level * sin(2 * .pi * 1700 * Double(i) / 48_000))
    }
    writeWAV(samples, to: tone)
    let player = Process()
    player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    player.arguments = [tone.path]
    do { try player.run() } catch { print("FAIL   no player: \(error)"); return false }
    defer { player.terminate() }
    var process: AudioObjectID?
    for _ in 0..<30 where process == nil {
      wait(0.05)
      process = AudioProcesses.all().first { $0.pid == player.processIdentifier }?.objectID
    }
    guard let process else { print("FAIL   the test player never appeared"); return false }

    var spec = EngineSpec(deviceUID: uids[0])
    spec.alsoPlayOn = Array(uids.dropFirst())
    spec.everythingElse = false
    spec.apps = [AppTap(key: "selftest", processes: [process])]

    func publish(_ engine: TapEngine, _ sound: SoundSettings, delay: [Double] = [], recorder: Recorder? = nil) {
      var situation = SoundDesign.Situation(sampleRate: engine.sampleRate)
      situation.limiter = true
      engine.context.mailbox.publish(ParamSnapshot(
        params: SoundDesign.parameters(sound, situation), strips: engine.context.taps.map { _ in .init() },
        outputs: engine.context.outputs.indices.map { i in .init(delay: i < delay.count ? Int(delay[i] * engine.sampleRate) : 0) },
        recorder: recorder, silenceFrames: Int(engine.sampleRate * 3), sampleRate: engine.sampleRate))
    }

    let matcher = RateMatcher(), rates = uids.map { Devices.id(uid: $0).map(Devices.nominalSampleRate) ?? 0 }
    defer { matcher.giveBack() }

    func measure(_ name: String, _ body: (TapEngine, [Probe]) throws -> Void) {
      do {
        let engine = try TapEngine(spec: spec, joining: matcher.match(main: uids[0], extras: spec.alsoPlayOn))
        defer { engine.stop() }
        publish(engine, SoundSettings())
        try engine.start()
        guard let own = AudioProcesses.ownObject() else { return }
        for uid in uids where !engine.devices.contains(where: { $0.uid == uid }) { print("       \(uid) can't play along, left out") }
        let probes = try engine.devices.map(\.uid).map { try Probe(process: own, device: $0, seconds: 16) }
        defer { probes.forEach { $0.stop() } }
        try body(engine, probes)
      } catch { report(false, "\(name): \(error)") }
    }

    /// Where a steady tone breaks: two neighbouring samples predict the next one exactly.
    func breaks(_ x: [Double], _ f: Double, _ rate: Double) -> String {
      let k = 2 * cos(2 * .pi * f / rate)
      var found: [(Int, Int)] = []
      for i in 2..<max(2, x.count) where abs(x[i] - k * x[i - 1] + x[i - 2]) > level * 0.002 {
        if let last = found.last, i - last.0 - last.1 < 40 { found[found.count - 1].1 = i - last.0 + 1 } else { found.append((i, 1)) }
      }
      return "\(found.count) breaks " + found.prefix(8).map { "\($0.0)+\($0.1)" }.joined(separator: " ")
    }

    func checkTone(_ name: String, _ probes: [Probe]) {
      for probe in probes {
        for (channel, f) in [(0, 1000.0), (1, 1700.0)] {
          let x = probe.last(1, channel: channel), r = fit(x, f, probe.rate)
          let ok = abs(db(r.level / level)) < 0.05 && db(r.residual / level) < -70
          report(ok, String(format: "%@ → %@ %@: level %+.3f dB, everything else %.1f dB below the tone", name, probe.uid, channel == 0 ? "left" : "right",
                            db(r.level / level), -db(r.residual / max(r.level, 1e-9))) + (ok ? "" : " (\(breaks(x, f, probe.rate)))"))
        }
      }
    }

    measure("untouched sound") { engine, probes in
      wait(4.5)
      let onsets = probes.map { $0.onset(above: Float(level / 2000)) }
      for (i, device) in engine.devices.enumerated() {
        let own = Double(device.latency) / engine.sampleRate * 1000
        print(String(format: "       %@: device latency %.1f ms, tone handed over %+.1f ms after the first output", device.uid, own, (onsets[i] ?? .nan) - (onsets[0] ?? .nan)))
      }
      report(engine.context.outputs.count == engine.devices.count, "\(engine.context.outputs.count) outputs at \(engine.sampleRate) Hz")
      checkTone("untouched sound", probes)
      if quick { return }

      // Everything on, then off again: the sound must come back exactly.
      var sound = SoundSettings()
      sound.eq.mode = .fine; sound.eq.fine = (0..<31).map { Double($0 % 5) - 2 }
      sound.bass.enabled = true; sound.tone.clarity = 0.3; sound.tone.tube = 0.3; sound.tone.voice = 0.3
      sound.space.crossfeed = 0.4; sound.space.width = 1.2; sound.space.roomEnabled = true; sound.space.room = .cathedral
      sound.level.autoLevel = true; sound.level.night = 0.4; sound.level.lowVolume = true
      publish(engine, sound)
      let cycles = engine.context.cycles, cpu = cpuSeconds()
      wait(3)
      let used = (cpuSeconds() - cpu) / 3 * 100
      let out = probes[0].last(1, channel: 0)
      report(out.allSatisfy { $0.isFinite && abs($0) < 1 } && out.contains { abs($0) > level / 10 }, "everything on: sound is fine")
      report(engine.context.cycles > cycles + 50, String(format: "%d audio cycles in 3 s, %.1f%% of one core for engine and measurement", engine.context.cycles - cycles, used))
      for i in 0..<60 {
        sound.space.room = Room.allCases[i % 9]
        sound.bass.strength = Double(i % 10) / 10
        publish(engine, sound)
        wait(0.02)
      }
      publish(engine, SoundSettings())
      wait(4)
      checkTone("after 60 quick changes", probes)
    }

    // Recording, while playing.
    if !quick { measure("recording") { engine, _ in
      for format in RecordingFormat.allCases {
        let url = folder.appendingPathComponent("take-\(format.rawValue)"), recorder = try Recorder(url: url, format: format, sampleRate: engine.sampleRate)
        publish(engine, SoundSettings(), recorder: recorder)
        wait(1)
        publish(engine, SoundSettings())
        wait(0.15)
        recorder.finish()
        let size = (try? FileManager.default.attributesOfItem(atPath: recorder.url.path)[.size] as? Int) ?? 0
        report(size > 4_000, "recording as \(format.title): \(size / 1024) KB")
      }
    } }

    // The same at another sample rate, then put the device back.
    let (before, formats) = Devices.outputFormats(main)
    if virtual, !quick, let before, let other = formats.first(where: { $0.sampleRate == (before.sampleRate == 96_000 ? 48_000 : 96_000) && $0.bits == before.bits && $0.channels == before.channels }) {
      do {
        try Devices.setOutputFormat(other, device: main)
        wait(0.6)
        measure("at \(other.rateTitle)") { engine, probes in
          wait(3)
          report(engine.sampleRate == other.sampleRate, "engine follows the device to \(engine.sampleRate) Hz")
          checkTone("at \(other.rateTitle)", probes)
        }
        try Devices.setOutputFormat(before, device: main)
        wait(0.4)
        report(Devices.nominalSampleRate(main) == before.sampleRate, "device is back at \(before.rateTitle)")
      } catch { report(false, "changing the sample rate: \(error)"); try? Devices.setOutputFormat(before, device: main) }
    }
    matcher.giveBack()
    wait(0.3)
    report(uids.map { Devices.id(uid: $0).map(Devices.nominalSampleRate) ?? 0 } == rates, "every device is back at its own rate")
    report(player.isRunning, "the player was never interrupted")
    print(passed ? "PASSED" : "FAILED")
    return passed
  }

  private static func writeWAV(_ samples: [Float], to url: URL) {
    var data = Data()
    func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    let bytes = samples.count * 4
    data.append(contentsOf: "RIFF".utf8); put(UInt32(36 + bytes)); data.append(contentsOf: "WAVEfmt ".utf8)
    put(UInt32(16)); put(UInt16(3)); put(UInt16(2)); put(UInt32(48_000)); put(UInt32(384_000)); put(UInt16(8)); put(UInt16(32))
    data.append(contentsOf: "data".utf8); put(UInt32(bytes))
    samples.withUnsafeBytes { data.append(contentsOf: $0) }
    try? data.write(to: url)
  }
}
