import AudioToolbox
import CSound
import Foundation

/// Writes what you hear to a file. The audio thread only copies into a ring; encoding and disk happen here.
public final class Recorder {
  public let url: URL
  public let started = Date()
  public let sampleRate: Double
  let ring: OpaquePointer

  private var file: ExtAudioFileRef?
  private let queue = DispatchQueue(label: "eqbar.recorder", qos: .utility)
  private var timer: DispatchSourceTimer?
  private let chunk = 8192
  private let scratch: UnsafeMutablePointer<Float>
  private var error: OSStatus = noErr
  /// Called on the main queue if writing fails (disk full, drive removed).
  public var onFailure: ((String) -> Void)?

  public init(url: URL, format: RecordingFormat, sampleRate: Double) throws {
    self.url = url
    self.sampleRate = sampleRate
    // AAC stops at 48 kHz and Apple Lossless at 384; ExtAudioFile converts from the output's rate.
    let limit = format == .aac ? 48_000.0 : (format == .alac ? 384_000 : sampleRate)
    var fileRate = sampleRate
    while fileRate > limit { fileRate /= 2 }
    var description = AudioStreamBasicDescription()
    description.mSampleRate = fileRate
    description.mChannelsPerFrame = 2
    let type: AudioFileTypeID
    switch format {
    case .aac:
      type = kAudioFileM4AType
      description.mFormatID = kAudioFormatMPEG4AAC
    case .alac:
      type = kAudioFileM4AType
      description.mFormatID = kAudioFormatAppleLossless
      description.mFormatFlags = kAppleLosslessFormatFlag_24BitSourceData
    case .wav:
      type = kAudioFileWAVEType
      description.mFormatID = kAudioFormatLinearPCM
      description.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
      description.mBitsPerChannel = 24
      description.mBytesPerFrame = 6
      description.mFramesPerPacket = 1
      description.mBytesPerPacket = 6
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var file: ExtAudioFileRef?
    try check(ExtAudioFileCreateWithURL(url as CFURL, type, &description, nil, 0, &file), "Creating the recording")
    var client = AudioStreamBasicDescription(
      mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
      mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    do {
      try check(ExtAudioFileSetProperty(file!, kExtAudioFileProperty_ClientDataFormat,
                                        UInt32(MemoryLayout.size(ofValue: client)), &client), "Preparing the recording")
      if format == .aac {
        var converter: AudioConverterRef?, size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        if ExtAudioFileGetProperty(file!, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr, let converter {
          var rate: UInt32 = 256_000
          AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, 4, &rate)
          var none: UnsafeRawPointer?   // a nil configuration makes the file pick up the new bit rate
          ExtAudioFileSetProperty(file!, kExtAudioFileProperty_ConverterConfig, UInt32(MemoryLayout<UnsafeRawPointer?>.size), &none)
        }
      }
    } catch {
      ExtAudioFileDispose(file!)
      try? FileManager.default.removeItem(at: url)
      throw error
    }
    self.file = file
    ring = cs_ring_create(Int32(sampleRate * 2))
    scratch = .allocate(capacity: chunk * 2)

    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 0.2, repeating: 0.2, leeway: .milliseconds(50))
    timer.setEventHandler { [weak self] in self?.drain() }
    timer.resume()
    self.timer = timer
  }

  deinit {
    finish()
    cs_ring_free(ring)
    scratch.deallocate()
  }

  public var seconds: TimeInterval { Date().timeIntervalSince(started) }

  private func drain() {
    guard let file, error == noErr else { return }
    while true {
      let n = cs_ring_read(ring, scratch, Int32(chunk))
      guard n > 0 else { return }
      var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(n) * 8,
                                                                         mData: UnsafeMutableRawPointer(scratch)))
      error = ExtAudioFileWrite(file, UInt32(n), &list)
      if error != noErr {
        let message = "The recording stopped: writing failed (\(fourCC(error)))."
        DispatchQueue.main.async { [onFailure] in onFailure?(message) }
        return
      }
    }
  }

  /// Writes what's left and closes the file. Safe to call twice.
  public func finish() {
    timer?.cancel()
    timer = nil
    queue.sync {
      drain()
      if let file { ExtAudioFileDispose(file) }
      file = nil
    }
  }
}
