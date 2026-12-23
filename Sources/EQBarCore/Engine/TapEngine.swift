import CoreAudio
import Foundation

/// An app whose audio gets its own tap so it can have its own equalizer, volume or output.
public struct AppTap: Equatable {
  public let key: String
  public let processes: [AudioObjectID]

  public init(key: String, processes: [AudioObjectID]) {
    self.key = key
    self.processes = processes
  }
}

/// What one engine captures and where it plays.
public struct EngineSpec: Equatable {
  public var deviceUID: String
  /// Further devices playing the same thing.
  public var alsoPlayOn: [String] = []
  /// Capture every app that isn't handled separately. False for engines that only serve routed apps.
  public var everythingElse = true
  /// Processes the general capture must leave alone: ignored apps and apps routed to other outputs.
  public var excluded: [AudioObjectID] = []
  public var apps: [AppTap] = []
  public var keepAwake = false

  public init(deviceUID: String) { self.deviceUID = deviceUID }
}

/// Captures audio with Core Audio process taps and plays the processed result on an output device —
/// no virtual driver, no admin rights.
///
/// Layout: a private aggregate device whose clock is the real output device, containing
///   • one stereo tap of every process except EQBar itself and any handled separately, and
///   • one stereo tap per app with settings of its own.
/// Tapped processes are muted at the source while EQBar reads them, so only the processed mix is heard.
/// Because input and output share one clock there is no resampling and no buffer drifting in between.
/// With tap auto-start the I/O thread only runs while something is actually playing.
public final class TapEngine {
  public let spec: EngineSpec
  public let deviceID: AudioDeviceID
  /// Devices in output order: the main one first.
  public let devices: [(id: AudioDeviceID, uid: String, latency: Int)]
  public let sampleRate: Double
  public let context: RenderContext

  private var tapIDs: [AudioObjectID] = []
  private var aggregateID = AudioObjectID(kAudioObjectUnknown)
  private var procID: AudioDeviceIOProcID?
  private var stopped = false

  /// `joining`: the extra devices that run at the main device's rate, if not all of them do.
  public init(spec: EngineSpec, joining: [String]? = nil) throws {
    self.spec = spec
    guard let device = Devices.id(uid: spec.deviceUID) else {
      throw CoreAudioError(status: OSStatus(kAudioHardwareBadDeviceError), context: "Finding the output device")
    }
    deviceID = device
    let extras = (joining ?? spec.alsoPlayOn).filter { $0 != spec.deviceUID }.compactMap { uid in Devices.id(uid: uid).map { ($0, uid) } }
    devices = ([(device, spec.deviceUID)] + extras).map { ($0.0, $0.1, Devices.outputLatency($0.0)) }

    // Make sure EQBar's own audio is never captured (that would be a feedback loop).
    guard let ownProcess = AudioProcesses.ownObject() else {
      throw CoreAudioError(status: OSStatus(kAudioHardwareUnspecifiedError), context: "Finding EQBar's audio process")
    }

    var built: (taps: [AudioObjectID], aggregate: AudioObjectID) = ([], AudioObjectID(kAudioObjectUnknown))
    do {
      // 1. Taps.
      if spec.everythingElse {
        let excluded = [ownProcess] + spec.excluded + spec.apps.flatMap(\.processes)
        built.taps.append(try Self.createTap(CATapDescription(stereoGlobalTapButExcludeProcesses: excluded), name: "EQBar"))
      }
      for app in spec.apps {
        built.taps.append(try Self.createTap(CATapDescription(stereoMixdownOfProcesses: app.processes), name: "EQBar \(app.key)"))
      }
      let tapUIDs = try built.taps.map { tap -> String in
        guard let uid = AudioObject.getString(tap, .init(kAudioTapPropertyUID)) else {
          throw CoreAudioError(status: OSStatus(kAudioHardwareUnspecifiedError), context: "Reading tap UID")
        }
        return uid
      }

      // 2. Private aggregate clocked by the main output device. Other devices have clocks of their own,
      //    so Core Audio keeps them in step at its best resampling quality.
      var subDevices: [[String: Any]] = [[kAudioSubDeviceUIDKey: spec.deviceUID]]
      for (_, uid) in extras {
        subDevices.append([kAudioSubDeviceUIDKey: uid, kAudioSubDeviceDriftCompensationKey: true,
                           kAudioSubDeviceDriftCompensationQualityKey: kAudioAggregateDriftCompensationMaxQuality])
      }
      let description: [String: Any] = [
        kAudioAggregateDeviceNameKey: "EQBar",
        kAudioAggregateDeviceUIDKey: "eqbar.aggregate." + UUID().uuidString,
        kAudioAggregateDeviceMainSubDeviceKey: spec.deviceUID,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceTapAutoStartKey: !spec.keepAwake,
        kAudioAggregateDeviceSubDeviceListKey: subDevices,
        kAudioAggregateDeviceTapListKey: tapUIDs.map { [kAudioSubTapUIDKey: $0, kAudioSubTapDriftCompensationKey: true] }
      ]
      var aggregate = AudioObjectID(kAudioObjectUnknown)
      try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate), "Creating aggregate device")
      built.aggregate = aggregate
      if devices.count > 1 { Self.steadyBuffer(aggregate, devices: devices.map(\.id)) }

      // 3. Work out where each tap's channels and each output's stereo pair sit in the I/O buffers.
      let rate = Devices.nominalSampleRate(aggregate)
      sampleRate = rate > 0 ? rate : Devices.nominalSampleRate(device)
      let tapLayouts = try Self.tapLayouts(aggregate: aggregate, taps: built.taps)
      let outputLayouts = try Self.outputLayouts(aggregate: aggregate, devices: devices.map(\.id))
      let frameSize = (try? AudioObject.get(aggregate, .init(kAudioDevicePropertyBufferFrameSize), initial: UInt32(512))) ?? 512
      context = RenderContext(sampleRate: sampleRate, maxFrames: max(4096, Int(frameSize)), taps: tapLayouts, outputs: outputLayouts)
    } catch {
      Self.destroy(aggregate: built.aggregate, taps: built.taps)
      throw error
    }

    tapIDs = built.taps
    aggregateID = built.aggregate
  }

  /// Begins I/O. Publish a first snapshot before calling this, so nothing plays with default settings.
  public func start() throws {
    let context = self.context
    var proc: AudioDeviceIOProcID?
    do {
      try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, nil) { _, input, _, output, _ in
        context.render(input: input, output: output)
      }, "Creating I/O callback")
      procID = proc
      try check(AudioDeviceStart(aggregateID, procID), "Starting audio")
    } catch {
      stop()
      throw error
    }
  }

  deinit { stop() }

  /// Tears everything down; tapped apps immediately play directly again. Idempotent.
  public func stop() {
    guard !stopped else { return }
    stopped = true
    if let procID {
      AudioDeviceStop(aggregateID, procID)
      AudioDeviceDestroyIOProcID(aggregateID, procID)
      self.procID = nil
    }
    Self.destroy(aggregate: aggregateID, taps: tapIDs)
    aggregateID = AudioObjectID(kAudioObjectUnknown)
    tapIDs = []
  }

  // MARK: - Helpers

  private static func createTap(_ description: CATapDescription, name: String) throws -> AudioObjectID {
    description.name = name
    description.uuid = UUID()
    description.isPrivate = true
    description.muteBehavior = .mutedWhenTapped
    var tap = AudioObjectID(kAudioObjectUnknown)
    try check(AudioHardwareCreateProcessTap(description, &tap), "Creating process tap")
    return tap
  }

  /// A group takes the smallest block size any member asks for, which can be too short for the others and
  /// makes them stutter. Nothing here needs low latency, so give every device a comfortable block.
  private static func steadyBuffer(_ aggregate: AudioObjectID, devices: [AudioDeviceID]) {
    func size(_ id: AudioObjectID) -> UInt32 { (try? AudioObject.get(id, .init(kAudioDevicePropertyBufferFrameSize), initial: UInt32(0))) ?? 0 }
    let rate = Devices.nominalSampleRate(aggregate)
    var wanted = max(UInt32(rate > 100_000 ? 2048 : rate > 50_000 ? 1024 : 512), devices.map(size).max() ?? 0)
    wanted = min(wanted, Devices.largestBlock(aggregate) ?? wanted)
    if size(aggregate) != wanted { try? AudioObject.set(aggregate, .init(kAudioDevicePropertyBufferFrameSize), wanted) }
  }

  private static func destroy(aggregate: AudioObjectID, taps: [AudioObjectID]) {
    if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
    for tap in taps { AudioHardwareDestroyProcessTap(tap) }
  }

  /// Taps follow the sub-device's own input streams, in tap-list order, at the end of the input buffer list.
  private static func tapLayouts(aggregate: AudioObjectID, taps: [AudioObjectID]) throws -> [ChannelPair] {
    let inputBuffers = AudioObject.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeInput)
    var perTap: [(buffers: Int, channels: Int)] = []
    for tap in taps {
      let format = try AudioObject.get(tap, .init(kAudioTapPropertyFormat), initial: AudioStreamBasicDescription())
      let channels = max(1, Int(format.mChannelsPerFrame))
      let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
      perTap.append((nonInterleaved ? channels : 1, channels))
    }
    let needed = perTap.reduce(0) { $0 + $1.buffers }
    guard inputBuffers.count >= needed else {
      throw CoreAudioError(status: OSStatus(kAudioHardwareUnspecifiedError),
                           context: "Matching tap streams (\(inputBuffers.count) buffers, \(needed) expected)")
    }
    var buffer = inputBuffers.count - needed
    return perTap.map { tap in
      defer { buffer += tap.buffers }
      if tap.buffers > 1 { return ChannelPair(leftBuffer: buffer, leftChannel: 0, rightBuffer: buffer + 1, rightChannel: 0) }
      let stereo = inputBuffers[buffer] >= 2
      return ChannelPair(leftBuffer: buffer, leftChannel: 0, rightBuffer: buffer, rightChannel: stereo ? 1 : 0)
    }
  }

  /// Each device's streams follow one another in sub-device order. Within a device, macOS names the two
  /// channels it uses for stereo (1-based, counted across that device's streams).
  private static func outputLayouts(aggregate: AudioObjectID, devices: [AudioDeviceID]) throws -> [ChannelPair] {
    let buffers = AudioObject.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeOutput)
    guard buffers.contains(where: { $0 > 0 }) else {
      throw CoreAudioError(status: OSStatus(kAudioHardwareUnspecifiedError), context: "Reading output channels")
    }
    var first = 0
    return devices.compactMap { device in
      let count = devices.count == 1 ? buffers.count
        : AudioObject.bufferChannels(device, scope: kAudioObjectPropertyScopeOutput).count
      let own = Array(buffers[min(first, buffers.count)..<min(first + count, buffers.count)])
      defer { first += count }
      return pair(in: own, preferred: Devices.preferredStereoChannels(device)).map {
        ChannelPair(leftBuffer: $0.leftBuffer + first, leftChannel: $0.leftChannel,
                    rightBuffer: $0.rightBuffer + first, rightChannel: $0.rightChannel)
      }
    }
  }

  static func pair(in buffers: [Int], preferred: (Int, Int)) -> ChannelPair? {
    func locate(_ channel: Int) -> (Int, Int)? {
      var remaining = channel - 1
      for (index, count) in buffers.enumerated() {
        if remaining < count { return (index, remaining) }
        remaining -= count
      }
      return nil
    }
    if let left = locate(preferred.0), let right = locate(preferred.1) {
      return ChannelPair(leftBuffer: left.0, leftChannel: left.1, rightBuffer: right.0, rightChannel: right.1)
    }
    guard let left = locate(1) else { return nil }
    let right = locate(2) ?? left
    return ChannelPair(leftBuffer: left.0, leftChannel: left.1, rightBuffer: right.0, rightChannel: right.1)
  }
}
