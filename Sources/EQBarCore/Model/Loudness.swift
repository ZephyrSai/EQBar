import Foundation

/// Equal-loudness contours (ISO 226:2003): how loud each frequency has to be to sound as loud as 1 kHz.
/// Quiet music seems thin because the ear loses bass faster than midrange; this works out what to add back.
public enum EqualLoudness {
  static let frequencies: [Double] = [
    20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600,
    2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500]
  private static let alpha: [Double] = [
    0.532, 0.506, 0.480, 0.455, 0.432, 0.409, 0.387, 0.367, 0.349, 0.330, 0.315, 0.301, 0.288, 0.276, 0.267,
    0.259, 0.253, 0.250, 0.246, 0.244, 0.243, 0.243, 0.243, 0.242, 0.242, 0.245, 0.254, 0.271, 0.301]
  private static let transfer: [Double] = [
    -31.6, -27.2, -23.0, -19.1, -15.9, -13.0, -10.3, -8.1, -6.2, -4.5, -3.1, -2.0, -1.1, -0.4, 0.0,
    0.3, 0.5, 0.0, -2.7, -4.1, -1.0, 1.7, 2.5, 1.2, -2.1, -7.1, -11.2, -10.7, -3.1]
  private static let threshold: [Double] = [
    78.5, 68.7, 59.5, 51.1, 44.0, 37.5, 31.5, 26.5, 22.1, 17.9, 14.4, 11.4, 8.6, 6.2, 4.4,
    3.0, 2.2, 2.4, 3.5, 1.7, -1.3, -4.2, -6.0, -5.4, -1.5, 6.0, 12.6, 13.9, 12.3]

  /// Sound pressure level (dB) each frequency needs to sound `phon` loud. Valid for 20–90 phon.
  static func contour(phon: Double) -> [Double] {
    frequencies.indices.map { i in
      let a = 4.47e-3 * (pow(10, 0.025 * phon) - 1.15) + pow(0.4 * pow(10, (threshold[i] + transfer[i]) / 10 - 9), alpha[i])
      return 10 / alpha[i] * log10(a) - transfer[i] + 94
    }
  }

  /// Extra level each frequency needs at `phon` compared with listening at 80 phon; 0 at 1 kHz.
  static func correction(phon: Double) -> [Double] {
    let quiet = contour(phon: phon), full = contour(phon: 80), oneK = 17
    return frequencies.indices.map { (quiet[$0] - quiet[oneK]) - (full[$0] - full[oneK]) }
  }

  /// Three shelves fitted to the correction curve. `volumeDB` is the playback volume (0 = maximum).
  static func bands(volumeDB: Double, strength: Double) -> [EQBand] {
    let phon = min(80, max(30, 80 + volumeDB * strength))
    guard phon < 79.5 else { return [] }
    let shapes = [EQBand(type: .lowShelf, frequency: 45, gain: 1, q: 0.6), EQBand(type: .lowShelf, frequency: 190, gain: 1, q: 0.5),
                  EQBand(type: .highShelf, frequency: 9000, gain: 1, q: 0.6)]
    // Shelf gains add up nearly linearly in dB, so a least-squares fit finds all three at once.
    let used = frequencies.indices.filter { frequencies[$0] >= 25 && frequencies[$0] <= 10_000 }
    let wanted = correction(phon: phon)
    let basis = shapes.map { shape in
      let filter = shape.biquad(sampleRate: 96_000)
      return used.map { filter.magnitudeDB(at: frequencies[$0], sampleRate: 96_000) }
    }
    var matrix = (0..<3).map { r in (0..<3).map { c in zip(basis[r], basis[c]).reduce(0) { $0 + $1.0 * $1.1 } } }
    var values = (0..<3).map { r in zip(basis[r], used).reduce(0) { $0 + $1.0 * wanted[$1.1] } }
    for i in 0..<3 {
      for r in 0..<3 where r != i {
        let factor = matrix[r][i] / matrix[i][i]
        for c in 0..<3 { matrix[r][c] -= factor * matrix[i][c] }
        values[r] -= factor * values[i]
      }
    }
    return shapes.indices.map { i in
      var band = shapes[i]
      band.gain = min(18, max(-6, values[i] / matrix[i][i]))
      return band
    }
  }
}
