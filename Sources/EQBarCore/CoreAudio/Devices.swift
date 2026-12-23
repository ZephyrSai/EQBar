import AudioToolbox
import CoreAudio
import Foundation

public struct OutputDevice: Equatable, Hashable {
  public let id: AudioDeviceID
  public let uid: String
  public let name: String
  public let transportType: UInt32
}

/// One hardware format an output stream supports, as Audio MIDI Setup lists them.
public struct DeviceFormat: Equatable {
  public let streamID: AudioStreamID
  public let sampleRate: Double
  public let channels: Int
  public let bits: Int
  public let isFloat: Bool
  let description: AudioStreamBasicDescription

  init(streamID: AudioStreamID, description: AudioStreamBasicDescription) {
    self.streamID = streamID
    self.description = description
    sampleRate = description.mSampleRate
    channels = Int(description.mChannelsPerFrame)
    bits = Int(description.mBitsPerChannel)
    isFloat = description.mFormatFlags & kAudioFormatFlagIsFloat != 0
  }

  /// "2 ch 24-bit Integer"
  public var title: String { "\(channels) ch \(bits)-bit \(isFloat ? "Float" : "Integer")" }
  /// "96.0 kHz"
  public var rateTitle: String { String(format: "%.1f kHz", sampleRate / 1000) }
  /// "2 ch 24-bit Integer 96.0 kHz"
  public var fullTitle: String { "\(title) \(rateTitle)" }

  public static func == (a: DeviceFormat, b: DeviceFormat) -> Bool {
    a.streamID == b.streamID && a.sampleRate == b.sampleRate && a.channels == b.channels
      && a.bits == b.bits && a.isFloat == b.isFloat
  }
}

public enum Devices {
  private static let standardRates: [Double] = [8000, 11025, 16000, 22050, 32000, 44100, 48000,
                                                88200, 96000, 176400, 192000, 352800, 384000, 705600, 768000]

  /// Formats of the device's first output stream, sorted by rate, plus the one in use.
  public static func outputFormats(_ id: AudioDeviceID) -> (current: DeviceFormat?, available: [DeviceFormat]) {
    let streams = AudioObject.getArray(id, .init(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput),
                                       of: AudioStreamID.self)
    guard let stream = streams.first else { return (nil, []) }
    let current = (try? AudioObject.get(stream, .init(kAudioStreamPropertyPhysicalFormat),
                                        initial: AudioStreamBasicDescription()))
      .map { DeviceFormat(streamID: stream, description: $0) }

    var formats: [DeviceFormat] = []
    let ranged = AudioObject.getArray(stream, .init(kAudioStreamPropertyAvailablePhysicalFormats),
                                      of: AudioStreamRangedDescription.self)
    for entry in ranged {
      let low = entry.mSampleRateRange.mMinimum, high = entry.mSampleRateRange.mMaximum
      // Some devices report a continuous range; offer the standard rates inside it.
      let rates = low == high ? [low] : standardRates.filter { $0 >= low && $0 <= high }
      for rate in rates where rate > 0 {
        var description = entry.mFormat
        description.mSampleRate = rate
        let format = DeviceFormat(streamID: stream, description: description)
        if !formats.contains(format) { formats.append(format) }
      }
    }
    formats.sort { ($0.sampleRate, $0.channels, $0.bits, $0.isFloat ? 1 : 0) < ($1.sampleRate, $1.channels, $1.bits, $1.isFloat ? 1 : 0) }
    return (current, formats)
  }

  /// Changes the hardware format system-wide, like Audio MIDI Setup does.
  public static func setOutputFormat(_ format: DeviceFormat, device: AudioDeviceID) throws {
    if nominalSampleRate(device) != format.sampleRate {
      try AudioObject.set(device, .init(kAudioDevicePropertyNominalSampleRate), Float64(format.sampleRate))
    }
    try AudioObject.set(format.streamID, .init(kAudioStreamPropertyPhysicalFormat), format.description)
  }

  public static func defaultOutput() -> AudioDeviceID? {
    let id = try? AudioObject.get(AudioObject.system,
                                  .init(kAudioHardwarePropertyDefaultOutputDevice),
                                  initial: AudioDeviceID(kAudioObjectUnknown))
    guard let id, id != kAudioObjectUnknown else { return nil }
    return id
  }

  public static func setDefaultOutput(_ id: AudioDeviceID) {
    try? AudioObject.set(AudioObject.system, .init(kAudioHardwarePropertyDefaultOutputDevice), id)
    try? AudioObject.set(AudioObject.system, .init(kAudioHardwarePropertyDefaultSystemOutputDevice), id)
  }

  /// The connected device with this UID.
  public static func id(uid: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(kAudioHardwarePropertyTranslateUIDToDevice)
    var name = uid as CFString
    var device = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = withUnsafeMutablePointer(to: &name) {
      AudioObjectGetPropertyData(AudioObject.system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
    }
    return status == noErr && device != kAudioObjectUnknown ? device : nil
  }

  /// Frames between handing audio to the device and hearing it, as far as the device tells.
  public static func outputLatency(_ id: AudioDeviceID) -> Int {
    func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> Int {
      Int((try? AudioObject.get(object, .init(selector, scope), initial: UInt32(0))) ?? 0)
    }
    let scope = kAudioObjectPropertyScopeOutput
    let stream = AudioObject.getArray(id, .init(kAudioDevicePropertyStreams, scope), of: AudioStreamID.self).first
    return read(id, kAudioDevicePropertyLatency, scope) + read(id, kAudioDevicePropertySafetyOffset, scope)
      + (stream.map { read($0, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) } ?? 0)
  }

  /// How far below its maximum the device is playing, in dB (0 at full volume).
  public static func hardwareAttenuation(_ id: AudioDeviceID) -> Double? {
    let address = AudioObjectPropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    guard let scalar = try? AudioObject.get(id, address, initial: Float32(1)) else { return nil }
    // Ask the device to translate its own scale; per-channel controls answer on element 1.
    for element in [kAudioObjectPropertyElementMain, 1] {
      let convert = AudioObjectPropertyAddress(kAudioDevicePropertyVolumeScalarToDecibels, kAudioObjectPropertyScopeOutput, element)
      if let now = translate(id, convert, scalar), let full = translate(id, convert, 1) { return min(0, Double(now - full)) }
    }
    return scalar > 0 ? 40 * log10(Double(scalar)) : -80
  }

  private static func translate(_ id: AudioDeviceID, _ address: AudioObjectPropertyAddress, _ value: Float32) -> Float32? {
    var a = address, v = value, size = UInt32(MemoryLayout<Float32>.size)
    guard AudioObjectHasProperty(id, &a), AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr, v.isFinite else { return nil }
    return v
  }

  // MARK: Microphone

  public static func defaultInput() -> AudioDeviceID? {
    let id = try? AudioObject.get(AudioObject.system, .init(kAudioHardwarePropertyDefaultInputDevice), initial: AudioDeviceID(kAudioObjectUnknown))
    return id == kAudioObjectUnknown ? nil : id
  }

  public static func setDefaultInput(_ id: AudioDeviceID) {
    try? AudioObject.set(AudioObject.system, .init(kAudioHardwarePropertyDefaultInputDevice), id)
  }

  public static func inputDevices() -> [OutputDevice] {
    AudioObject.getArray(AudioObject.system, .init(kAudioHardwarePropertyDevices), of: AudioDeviceID.self).compactMap { id in
      guard AudioObject.bufferChannels(id, scope: kAudioObjectPropertyScopeInput).reduce(0, +) > 0,
            let uid = uid(id), let name = name(id), !uid.hasPrefix("eqbar.aggregate"),
            !name.contains("CADefaultDeviceAggregate") else { return nil }
      return OutputDevice(id: id, uid: uid, name: name, transportType: transportType(id))
    }
  }

  private static let inputVolume = AudioObjectPropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput)
  private static let inputMute = AudioObjectPropertyAddress(kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput)

  public static func inputLevel(_ id: AudioDeviceID) -> Double? {
    guard AudioObject.has(id, inputVolume), AudioObject.isSettable(id, inputVolume) else { return nil }
    return (try? AudioObject.get(id, inputVolume, initial: Float32(0))).map(Double.init)
  }

  public static func setInputLevel(_ id: AudioDeviceID, _ level: Double) {
    try? AudioObject.set(id, inputVolume, Float32(min(1, max(0, level))))
  }

  /// nil when the device has no mute of its own.
  public static func isInputMuted(_ id: AudioDeviceID) -> Bool? {
    guard AudioObject.has(id, inputMute), AudioObject.isSettable(id, inputMute) else { return nil }
    return ((try? AudioObject.get(id, inputMute, initial: UInt32(0))) ?? 0) != 0
  }

  public static func setInputMuted(_ id: AudioDeviceID, _ muted: Bool) {
    try? AudioObject.set(id, inputMute, UInt32(muted ? 1 : 0))
  }

  public static func uid(_ id: AudioDeviceID) -> String? {
    AudioObject.getString(id, .init(kAudioDevicePropertyDeviceUID))
  }

  public static func name(_ id: AudioDeviceID) -> String? {
    AudioObject.getString(id, .init(kAudioObjectPropertyName))
  }

  public static func transportType(_ id: AudioDeviceID) -> UInt32 {
    (try? AudioObject.get(id, .init(kAudioDevicePropertyTransportType), initial: UInt32(0))) ?? 0
  }

  public static func nominalSampleRate(_ id: AudioDeviceID) -> Double {
    (try? AudioObject.get(id, .init(kAudioDevicePropertyNominalSampleRate), initial: Float64(0))) ?? 0
  }

  public static func supportedRates(_ id: AudioDeviceID) -> [ClosedRange<Double>] {
    AudioObject.getArray(id, .init(kAudioDevicePropertyAvailableNominalSampleRates), of: AudioValueRange.self)
      .filter { $0.mMinimum <= $0.mMaximum }.map { $0.mMinimum...$0.mMaximum }
  }

  /// The most frames a device takes in one go.
  public static func largestBlock(_ id: AudioObjectID) -> UInt32? {
    guard let range = try? AudioObject.get(id, .init(kAudioDevicePropertyBufferFrameSizeRange), initial: AudioValueRange()), range.mMaximum > 0 else { return nil }
    return UInt32(range.mMaximum)
  }

  /// Some virtual devices only take very short blocks. In a group every device has to use the same size,
  /// and that makes all of them stutter.
  public static func canPlayAlong(_ id: AudioDeviceID) -> Bool { (largestBlock(id) ?? 512) >= 512 }

  public static func outputChannelCount(_ id: AudioDeviceID) -> Int {
    AudioObject.bufferChannels(id, scope: kAudioObjectPropertyScopeOutput).reduce(0, +)
  }

  public static func inputStreamCount(_ id: AudioDeviceID) -> Int {
    AudioObject.getArray(id, .init(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput),
                         of: AudioStreamID.self).count
  }

  /// 1-based channel numbers macOS uses for stereo playback on this device.
  public static func preferredStereoChannels(_ id: AudioDeviceID) -> (Int, Int) {
    let pair = AudioObject.getArray(id, .init(kAudioDevicePropertyPreferredChannelsForStereo,
                                              kAudioObjectPropertyScopeOutput), of: UInt32.self)
    if pair.count == 2, pair[0] > 0, pair[1] > 0 { return (Int(pair[0]), Int(pair[1])) }
    return (1, 2)
  }

  /// The device volume macOS shows in the menu bar and Control Center (0–1).
  public static let mainVolumeAddress = AudioObjectPropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                                                   kAudioObjectPropertyScopeOutput)
  public static let muteAddress = AudioObjectPropertyAddress(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)

  /// True when macOS can change this device's volume itself (HDMI and DisplayPort often can't).
  public static func hasHardwareVolume(_ id: AudioDeviceID) -> Bool {
    AudioObject.has(id, mainVolumeAddress) && AudioObject.isSettable(id, mainVolumeAddress)
  }

  /// The device's system volume (0–1), or nil if it has none.
  public static func hardwareVolume(_ id: AudioDeviceID) -> Float? {
    guard hasHardwareVolume(id) else { return nil }
    return try? AudioObject.get(id, mainVolumeAddress, initial: Float32(0))
  }

  public static func setHardwareVolume(_ id: AudioDeviceID, _ volume: Float) {
    try? AudioObject.set(id, mainVolumeAddress, Float32(max(0, min(1, volume))))
  }

  public static func hasHardwareMute(_ id: AudioDeviceID) -> Bool {
    AudioObject.has(id, muteAddress) && AudioObject.isSettable(id, muteAddress)
  }

  public static func isHardwareMuted(_ id: AudioDeviceID) -> Bool {
    guard AudioObject.has(id, muteAddress) else { return false }
    return ((try? AudioObject.get(id, muteAddress, initial: UInt32(0))) ?? 0) != 0
  }

  public static func setHardwareMute(_ id: AudioDeviceID, _ muted: Bool) {
    try? AudioObject.set(id, muteAddress, UInt32(muted ? 1 : 0))
  }

  public static func outputDevices() -> [OutputDevice] {
    let ids = AudioObject.getArray(AudioObject.system, .init(kAudioHardwarePropertyDevices), of: AudioDeviceID.self)
    return ids.compactMap { id in
      guard outputChannelCount(id) > 0,
            let uid = uid(id),
            let name = name(id),
            !uid.hasPrefix("eqbar.aggregate"), !name.contains("CADefaultDeviceAggregate") else { return nil }
      let canBeDefault = (try? AudioObject.get(id, .init(kAudioDevicePropertyDeviceCanBeDefaultDevice,
                                                         kAudioObjectPropertyScopeOutput), initial: UInt32(1))) ?? 1
      guard canBeDefault != 0 else { return nil }
      return OutputDevice(id: id, uid: uid, name: name, transportType: transportType(id))
    }
  }
}
