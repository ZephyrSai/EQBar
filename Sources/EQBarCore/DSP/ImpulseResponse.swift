import AVFAudio
import CSound
import Foundation

public enum ImpulseError: Error, CustomStringConvertible {
  case unreadable(String)
  case channels(Int)
  case silent
  case damaged

  public var description: String {
    switch self {
    case .unreadable(let name): return "Couldn't read “\(name)”. Use a WAV, AIFF, FLAC or CAF file."
    case .channels(let n): return "Impulse responses need 1, 2 or 4 channels; this one has \(n)."
    case .silent: return "This impulse response is silent."
    case .damaged: return "This impulse response is damaged: some of its samples aren't usable numbers."
    }
  }
}

/// An impulse response prepared for one sample rate.
public final class ImpulseResponse {
  public static let maximumSeconds = 6.0

  let convolver: OpaquePointer
  public let seconds: Double
  let sampleRate: Double

  /// Reads, resamples and levels the file. Takes a moment; call it off the main thread.
  public convenience init(url: URL, sampleRate: Double) throws {
    guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { throw ImpulseError.unreadable(url.lastPathComponent) }
    let source = file.processingFormat, channels = Int(source.channelCount)
    guard [1, 2, 4].contains(channels) else { throw ImpulseError.channels(channels) }
    let frames = AVAudioFrameCount(min(Double(file.length), Self.maximumSeconds * source.sampleRate))
    guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames),
          (try? file.read(into: input, frameCount: frames)) != nil, input.frameLength > 0 else {
      throw ImpulseError.unreadable(url.lastPathComponent)
    }
    var responses = (0..<channels).map { Array(UnsafeBufferPointer(start: input.floatChannelData![$0], count: Int(input.frameLength))) }
    if source.sampleRate != sampleRate {
      responses = try responses.map { try Self.resample($0, from: source.sampleRate, to: sampleRate) }
    }
    try self.init(responses: responses, sampleRate: sampleRate)
  }

  init(responses: [[Float]], sampleRate: Double) throws {
    var responses = responses
    let length = responses.map(\.count).min() ?? 0
    // One bad sample in any path would stay in the convolver and silence everything. 1e6 is +120 dB.
    guard responses.allSatisfy({ $0.allSatisfy { abs($0) <= 1e6 } }) else { throw ImpulseError.damaged }
    let gain = Self.levelGain(responses, sampleRate: sampleRate)
    guard length > 0, gain.isFinite else { throw ImpulseError.silent }
    for i in responses.indices { responses[i] = responses[i].prefix(length).map { $0 * Float(gain) } }
    var pointers: [UnsafePointer<Float>?] = []
    for response in responses {
      let p = UnsafeMutablePointer<Float>.allocate(capacity: length)
      p.initialize(from: response, count: length)
      pointers.append(UnsafePointer(p))
    }
    defer { pointers.forEach { $0?.deallocate() } }
    guard let convolver = cs_convolver_create(pointers, Int32(responses.count), Int32(length), sampleRate) else {
      throw ImpulseError.channels(responses.count)
    }
    self.convolver = convolver
    self.sampleRate = sampleRate
    seconds = Double(length) / sampleRate
  }

  deinit { cs_convolver_free(convolver) }

  /// Matches the average level between 200 Hz and 5 kHz to the unprocessed sound, so switching the
  /// file on changes the character and not the volume.
  private static func levelGain(_ responses: [[Float]], sampleRate: Double) -> Double {
    var power = 0.0, count = 0.0
    // Direct paths only: L→L and R→R.
    for index in responses.count == 4 ? [0, 3] : Array(responses.indices) {
      for f in EQMath.logFrequencies(count: 48, from: 200, to: 5000) {
        // Goertzel: the response's strength at one frequency.
        let c = 2 * cos(2 * Double.pi * f / sampleRate)
        var s1 = 0.0, s2 = 0.0
        for x in responses[index] { (s1, s2) = (Double(x) + c * s1 - s2, s1) }
        power += s1 * s1 + s2 * s2 - c * s1 * s2
        count += 1
      }
    }
    return power > 1e-12 ? 1 / sqrt(power / count) : .infinity
  }

  static func resample(_ samples: [Float], from: Double, to: Double) throws -> [Float] {
    guard let inFormat = AVAudioFormat(standardFormatWithSampleRate: from, channels: 1),
          let outFormat = AVAudioFormat(standardFormatWithSampleRate: to, channels: 1),
          let converter = AVAudioConverter(from: inFormat, to: outFormat),
          let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)),
          let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(Double(samples.count) * to / from) + 64)
    else { throw ImpulseError.unreadable("impulse response") }
    converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
    converter.primeMethod = .none                          // keep the first sample at time zero
    input.frameLength = AVAudioFrameCount(samples.count)
    input.floatChannelData![0].update(from: samples, count: samples.count)
    var sent = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
      if sent { status.pointee = .endOfStream; return nil }
      sent = true
      status.pointee = .haveData
      return input
    }
    if let error { throw error }
    return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
  }
}
