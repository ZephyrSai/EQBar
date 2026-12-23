import CoreAudio
import CSound
import Foundation

/// Development aid: stand-in apps, devices and music, so the menu can be photographed without
/// touching the Mac's sound or showing anyone's real devices.
public final class Demo {
  let apps: [AudioApp]
  let devices: [OutputDevice]
  let ring = SampleRing()
  let formats: [DeviceFormat]
  private var phase = 0.0, timer: Timer?, low = 0.0, seed: UInt64 = 11

  public init() {
    let names = [("com.apple.Music", "Music"), ("com.apple.Safari", "Safari"), ("com.apple.FaceTime", "FaceTime"), ("com.apple.podcasts", "Podcasts")]
    apps = names.enumerated().map { AudioApp(key: $1.0, name: $1.1, pid: -1, processObjects: [AudioObjectID(90_000 + $0)], isPlaying: $0 < 3) }
    devices = [OutputDevice(id: 1, uid: "demo.dac", name: "USB DAC", transportType: kAudioDeviceTransportTypeUSB),
               OutputDevice(id: 2, uid: "demo.mac", name: "MacBook Pro Speakers", transportType: kAudioDeviceTransportTypeBuiltIn),
               OutputDevice(id: 3, uid: "demo.buds", name: "AirPods Pro", transportType: kAudioDeviceTransportTypeBluetooth),
               OutputDevice(id: 4, uid: "demo.tv", name: "Living Room TV", transportType: kAudioDeviceTransportTypeHDMI)]
    formats = [44_100.0, 48_000, 96_000, 192_000].map { rate in
      DeviceFormat(streamID: 0, description: AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 6, mFramesPerPacket: 1, mBytesPerFrame: 6, mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0))
    }
    let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.play() }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  deinit { timer?.invalidate() }
  public func stop() { timer?.invalidate() }

  private func play() {
    var block = [CSFrame](repeating: .zero, count: 1600)
    for i in block.indices {
      phase += 1 / 48_000
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let noise = Double(Int64(bitPattern: seed)) / Double(Int64.max)
      low += (noise - low) * 0.05
      let chord = [55.0, 110, 220, 277.2, 329.6, 440, 880, 1760, 3520].enumerated().reduce(0) { $0 + sin(2 * .pi * $1.element * phase) / Double($1.offset + 2) }
      let v = 0.12 * chord + 0.5 * low + 0.03 * noise
      block[i] = CSFrame(v, v)
    }
    block.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: $0.count) }
  }

  var meters: CSMeters {
    CSMeters(inputPeak: 0.5, outputPeakLeft: 0.52, outputPeakRight: 0.44, reduction: 0, levelGain: 0, inputLoudness: -16, outputLoudness: -16)
  }
}

extension EQBarController {
  /// Shows the menu with stand-in data; no audio engine is started.
  public func startDemo() -> Demo {
    let demo = Demo()
    self.demo = demo
    outputDeviceUID = demo.devices[0].uid
    outputDeviceName = demo.devices[0].name
    outputDeviceID = demo.devices[0].id
    status = .running
    return demo
  }
}
