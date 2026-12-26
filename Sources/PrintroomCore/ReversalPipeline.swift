import Foundation
#if canImport(simd)
import simd
#endif

/// Alternate simple coordinates for reversal frame exposure/RGB density timing.
/// Net density shift: d_r = -exposure + red, d_g = -exposure + green, d_b = -exposure + blue.
public enum ReversalSimpleAxis: CaseIterable, Sendable {
  case exposure, temperature, tint

  public var range: ClosedRange<Double> {
    switch self {
    case .exposure: return -2.0...2.0
    case .temperature: return -1.0...1.0
    case .tint: return (-2.0 / 3.0)...(2.0 / 3.0)
    }
  }

  /// Direction in net density offset space (d_r, d_g, d_b) per +1 unit along the axis.
  private var direction: SIMD3<Double> {
    switch self {
    case .exposure: return SIMD3(-1, -1, -1)
    case .temperature: return SIMD3(-1, 0, 1)
    case .tint: return SIMD3(-1, 2, -1)
    }
  }

  public func value(in adjustments: ReversalFrameAdjustments) -> Double {
    let d = netDensity(adjustments)
    switch self {
    case .exposure: return -(d.x + d.y + d.z) / 3.0
    case .temperature: return (d.z - d.x) / 2.0
    case .tint: return (2.0 * d.y - d.x - d.z) / 6.0
    }
  }

  public func setting(_ targetValue: Double, in adjustments: ReversalFrameAdjustments) -> ReversalFrameAdjustments {
    guard targetValue.isFinite else { return adjustments }
    let clamped = min(range.upperBound, max(range.lowerBound, targetValue))
    return moving(clamped - value(in: adjustments), in: adjustments)
  }

  public func moving(_ deltaValue: Double, in adjustments: ReversalFrameAdjustments) -> ReversalFrameAdjustments {
    guard deltaValue.isFinite else { return adjustments }
    let d = netDensity(adjustments)
    let dir = direction
    let maxExp = Double(ReversalFrameAdjustments.exposureRange.upperBound)
    let minExp = Double(ReversalFrameAdjustments.exposureRange.lowerBound)
    let maxRGB = Double(ReversalFrameAdjustments.timingRange.upperBound)
    let minRGB = Double(ReversalFrameAdjustments.timingRange.lowerBound)

    // A legal exposure exists iff:
    //   max(minExp, max_i(minRGB - d_i)) <= min(maxExp, min_i(maxRGB - d_i))
    // Equivalently:
    //   d_i in [minRGB - maxExp, maxRGB - minExp] and d_i - d_j in [-(maxRGB-minRGB), maxRGB-minRGB].
    var lower = -10.0, upper = 10.0
    func constrain(_ base: Double, _ slope: Double, minBound: Double, maxBound: Double) {
      guard slope != 0 else { return }
      let a = (minBound - base) / slope
      let b = (maxBound - base) / slope
      lower = max(lower, min(a, b))
      upper = min(upper, max(a, b))
    }
    let spread = maxRGB - minRGB
    for i in 0..<3 {
      constrain(d[i], dir[i], minBound: minRGB - maxExp, maxBound: maxRGB - minExp)
      for j in 0..<i {
        constrain(d[i] - d[j], dir[i] - dir[j], minBound: -spread, maxBound: spread)
      }
    }
    guard lower <= upper else { return adjustments }
    let clampedDelta = min(upper, max(lower, deltaValue))
    if abs(clampedDelta) < 1e-9 { return adjustments }

    var nextD = d + dir * clampedDelta
    func clampExposureBounds(_ v: SIMD3<Double>) -> (Double, Double) {
      let lo = max(minExp, max(minRGB - v.x, max(minRGB - v.y, minRGB - v.z)))
      let hi = min(maxExp, min(maxRGB - v.x, min(maxRGB - v.y, maxRGB - v.z)))
      return (lo, hi)
    }
    let (lo, hi) = clampExposureBounds(nextD)
    let preferredExposure = Double(adjustments.exposure) + (self == .exposure ? clampedDelta : 0)
    let rawExposure = min(hi, max(lo, preferredExposure))
    // Quantize cleanly to 0.001 D while guaranteeing bounds.
    let exposure = max(minExp, min(maxExp, (rawExposure * 1000.0).rounded() / 1000.0))
    func roundChannel(_ value: Double) -> Float {
      Float(max(minRGB, min(maxRGB, (value * 1000.0).rounded() / 1000.0)))
    }
    var result = adjustments
    result.exposure = Float(exposure)
    nextD = nextD + SIMD3(repeating: exposure)
    result.red = roundChannel(nextD.x)
    result.green = roundChannel(nextD.y)
    result.blue = roundChannel(nextD.z)
    return result
  }

  private func netDensity(_ adjustments: ReversalFrameAdjustments) -> SIMD3<Double> {
    SIMD3(
      Double(adjustments.red) - Double(adjustments.exposure),
      Double(adjustments.green) - Double(adjustments.exposure),
      Double(adjustments.blue) - Double(adjustments.exposure))
  }
}

/// Float32 reference implementation of printroom-reversal-density-v1.
/// Independent from the negative Pipeline; operates directly in physical density D.
public enum ReversalPipeline {
  public static let epsilon: Float = 1e-6
  public static let midGrayDensity: Float = reversalMidGrayDensity
  public static let defaultGammaView: Float = reversalDefaultGammaView
  public static let minDeltaD: Float = reversalMinDeltaD
  public static let viewExponentFloor: Float = -38.0
  public static let viewExponentCeiling: Float = 8.0
  public static let highlightKnee: Float = 0.80
  public static let highlightDesatTau: Float = 2.5
  private static let invDisplayGamma: Float = 1.0 / 2.6

  /// Highlight roll-off with path-to-white desaturation in linear view light.
  /// Exact identity when max(R, G, B) <= highlightKnee (0.80).
  public static func applyHighlightRolloff(_ linear: SIMD3<Float>) -> SIMD3<Float> {
    let l = SIMD3<Float>(max(0, linear.x), max(0, linear.y), max(0, linear.z))
    let peak = max(l.x, max(l.y, l.z))
    guard peak > highlightKnee else { return l }
    let headroom: Float = 1.0 - highlightKnee
    let u = min((peak - highlightKnee) / headroom, 10000.0)
    let u2 = u * u
    let mOut = highlightKnee + headroom * (u / sqrt(1.0 + u2))
    let tau2 = highlightDesatTau * highlightDesatTau
    let alpha = u2 / (u2 + tau2)
    let scaled = l * (mOut / peak)
    let rolled = scaled + SIMD3<Float>(repeating: alpha) * (SIMD3<Float>(repeating: mOut) - scaled)
    return SIMD3<Float>(
      min(1, max(0, rolled.x)),
      min(1, max(0, rolled.y)),
      min(1, max(0, rolled.z)))
  }

  private static func inverseHighlightRolloff(_ viewLinear: Double) -> Double {
    let knee = Double(highlightKnee)
    guard viewLinear > knee else { return max(0, viewLinear) }
    let headroom = 1.0 - knee
    let s = min(0.999999, (viewLinear - knee) / headroom)
    let u = s / sqrt(max(1e-12, 1.0 - s * s))
    return knee + headroom * u
  }

  public static func density(fromLinear linear: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3(
      -log10(max(linear.x, epsilon)),
      -log10(max(linear.y, epsilon)),
      -log10(max(linear.z, epsilon)))
  }

  /// Roll-level theoretical transmittance of the recovered unexposed black border.
  /// Remains invariant to per-frame exposure shifts so exposure translates density cleanly.
  public static func blackTransmittance(for calibration: ReversalCalibration) -> Float {
    guard calibration.isCalibrated, let borderD = calibration.borderDensity else { return 0 }
    let adjusted = borderD + calibration.rollOffsetD
    let deltaD = adjusted - SIMD3(repeating: midGrayDensity)
    let deltaDMax = max(max(deltaD.x, max(deltaD.y, deltaD.z)), minDeltaD)
    let recoveredBorderD = midGrayDensity + deltaDMax
    let tBlack = pow(10.0, max(viewExponentFloor, -calibration.gammaView * recoveredBorderD))
    return min(max(tBlack, 0), 0.25)
  }

  public static func computeFadeGain(
    borderDensity: SIMD3<Float>, rollOffsetD: SIMD3<Float>, strict: Bool = false
  ) throws -> SIMD3<Float> {
    guard isFinite(borderDensity), isFinite(rollOffsetD) else {
      throw PrintroomError.invalid("片基密度与卷级偏移必须为有限数值。")
    }
    let adjusted = borderDensity + rollOffsetD
    let deltaD = adjusted - SIMD3(repeating: midGrayDensity)
    if strict {
      guard deltaD.x > minDeltaD, deltaD.y > minDeltaD, deltaD.z > minDeltaD else {
        throw PrintroomError.invalid("所选区域过亮或衰减过重，密度跨度必须大于 \(midGrayDensity + minDeltaD) D，请框选未曝光片基。")
      }
    }
    let safe = SIMD3(
      max(deltaD.x, minDeltaD),
      max(deltaD.y, minDeltaD),
      max(deltaD.z, minDeltaD))
    let deltaDMax = max(safe.x, max(safe.y, safe.z))
    let gain = SIMD3(repeating: deltaDMax) / safe
    guard isFinite(gain) else {
      throw PrintroomError.invalid("衰减增益计算产生非有限数值。")
    }
    return gain
  }

  public static func calibrateBorder(
    image: LinearImage, rect: PixelRect, sourceFrameID: UUID?,
    cmosMatrix: MatrixPreset = .identity, existing: ReversalCalibration? = nil
  ) throws -> ReversalCalibration {
    let count = try checkedSelectionPixelCount(image: image, rect: rect)
    guard count >= 16 else { throw PrintroomError.invalid("片基选区至少需要 16 个有效 RGB 像素。") }
    var red: [Float] = [], green: [Float] = [], blue: [Float] = []
    red.reserveCapacity(count); green.reserveCapacity(count); blue.reserveCapacity(count)
    for y in rect.y..<(rect.y + rect.height) {
      for x in rect.x..<(rect.x + rect.width) {
        let rgb = try checked(cmosMatrix.coefficients.apply(image.pixel(x: x, y: y)), stage: .l1)
        red.append(rgb.x); green.append(rgb.y); blue.append(rgb.z)
      }
    }
    let medianLinear = SIMD3(median(&red), median(&green), median(&blue))
    guard isFinite(medianLinear) else {
      throw PrintroomError.invalid("片基采样中位数包含非有限值。")
    }
    let borderD = density(fromLinear: medianLinear)
    guard isFinite(borderD) else {
      throw PrintroomError.invalid("片基密度计算产生非有限值。")
    }
    // Validate strict border density margin on fresh selection.
    _ = try computeFadeGain(borderDensity: borderD, rollOffsetD: .zero, strict: true)
    var calibration = ReversalCalibration()
    calibration.cmosMatrix = cmosMatrix
    calibration.sampledCMOSMatrix = cmosMatrix
    calibration.borderLinearRGB = medianLinear
    calibration.borderDensity = borderD
    calibration.gammaView = existing?.gammaView ?? defaultGammaView
    calibration.rollOffsetD = .zero
    calibration.fadeGain = SIMD3(repeating: 1)
    calibration.sourceFrameID = sourceFrameID
    calibration.selection = rect
    calibration.sourceWidth = image.width
    calibration.sourceHeight = image.height
    if let neutralD = existing?.neutralDensity {
      // Leave neutralDensity nil on input so initial solve evaluates gain at rollOffsetD == .zero,
      // producing identical results for both step orders (border -> neutral and neutral -> border).
      return try solveRollNeutral(sampleDensity: neutralD, calibration: calibration)
    }
    return calibration
  }

  public static func recalibrate(
    _ calibration: ReversalCalibration, rollOffsetD: SIMD3<Float>? = nil, gammaView: Float? = nil
  ) throws -> ReversalCalibration {
    var result = calibration
    if let rollOffsetD { result.rollOffsetD = rollOffsetD }
    if let gammaView { result.gammaView = gammaView }
    guard isFinite(result.rollOffsetD),
      (0..<3).allSatisfy({ ReversalCalibration.rollOffsetRange.contains(result.rollOffsetD[$0]) })
    else {
      throw PrintroomError.invalid("卷级白平衡偏移必须为 -1.5…1.5 D 的有限数值。")
    }
    guard result.gammaView.isFinite, ReversalCalibration.gammaViewRange.contains(result.gammaView) else {
      throw PrintroomError.invalid("观看反差系数 gammaView 必须为 0.2…2.0 的有限数值。")
    }
    guard result.isCalibrated, let borderD = result.borderDensity else {
      result.fadeGain = SIMD3(repeating: 1)
      return result
    }
    result.fadeGain = try computeFadeGain(borderDensity: borderD, rollOffsetD: result.rollOffsetD, strict: false)
    return result
  }

  private static func solveRollNeutral(
    sampleDensity sampleD: SIMD3<Float>, calibration: ReversalCalibration
  ) throws -> ReversalCalibration {
    guard isFinite(sampleD) else {
      throw PrintroomError.invalid("中性点密度必须为有限数值。")
    }
    var result = calibration
    result.neutralDensity = sampleD
    guard let borderD = result.borderDensity else {
      result.rollOffsetD = .zero
      result.fadeGain = SIMD3(repeating: 1)
      return result
    }
    let span = borderD - sampleD
    guard span.x > minDeltaD, span.y > minDeltaD, span.z > minDeltaD else {
      throw PrintroomError.invalid("所选区域与片基过于接近，请选择更亮的中性灰/白区域。")
    }
    var cMax = 0
    if span.y > span[cMax] { cMax = 1 }
    if span.z > span[cMax] { cMax = 2 }
    let spanMax = span[cMax]
    let minSpan = min(span.x, min(span.y, span.z))
    let minRatio = minSpan / spanMax
    let pivot = SIMD3<Float>(repeating: midGrayDensity)
    let evalGain = calibration.hasRollNeutral
      ? calibration.fadeGain
      : try computeFadeGain(borderDensity: borderD, rollOffsetD: calibration.rollOffsetD, strict: false)
    let d1Cur = pivot + evalGain * (sampleD + calibration.rollOffsetD - pivot)
    let targetD1 = (d1Cur.x + d1Cur.y + d1Cur.z) / 3.0
    let deltaDMax = max(targetD1 - midGrayDensity + spanMax, (minDeltaD + 0.01) / minRatio)
    let targetDeltaD = deltaDMax * (span / spanMax)
    let newOffset = pivot + targetDeltaD - borderD
    guard isFinite(newOffset),
      (0..<3).allSatisfy({ ReversalCalibration.rollOffsetRange.contains(newOffset[$0]) })
    else {
      throw PrintroomError.invalid("所需卷级白平衡偏移超出 ±1.5 D 范围，请重新框选片基或选择其他中性区域。")
    }
    return try recalibrate(result, rollOffsetD: newOffset)
  }

  /// Roll-level neutral eyedropper: aligns three-channel relative color cast
  /// while preserving the sample's real density span relative to the film base.
  public static func solveRollNeutral(
    _ samples: PixelBuffer, calibration: ReversalCalibration
  ) throws -> ReversalCalibration {
    try Task.checkCancellation()
    let (count, overflow) = samples.width.multipliedReportingOverflow(by: samples.height)
    guard samples.width > 0, samples.height > 0, !overflow, count <= 169,
      count == samples.pixels.count
    else { throw PrintroomError.invalid("中性点取样尺寸无效。") }

    var usable: [SIMD3<Float>] = []
    for pixel in samples.pixels {
      let rgb = [pixel.x, pixel.y, pixel.z]
      guard rgb.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
        throw PrintroomError.invalid("取样包含非有限或越界原始 RGB 数值。")
      }
      if rgb.allSatisfy({ $0 > 0 && $0 < 1 }) {
        let l1 = try checked(calibration.cmosMatrix.coefficients.apply(SIMD3(pixel.x, pixel.y, pixel.z)), stage: .l1)
        usable.append(l1)
      }
    }
    guard usable.count > count / 2 else {
      throw PrintroomError.invalid("取样区域多数像素已剪切，请选择其他中性灰/白区域。")
    }
    var red = usable.map(\.x), green = usable.map(\.y), blue = usable.map(\.z)
    let sampleLinear = SIMD3(median(&red), median(&green), median(&blue))
    let sampleD = density(fromLinear: sampleLinear)
    return try solveRollNeutral(sampleDensity: sampleD, calibration: calibration)
  }

  public static func applyWhitePointDensity(
    _ sampleDensity: SIMD3<Float>, calibration: ReversalCalibration
  ) throws -> ReversalCalibration {
    try solveRollNeutral(sampleDensity: sampleDensity, calibration: calibration)
  }

  /// Rectangular white-point selection: uses unclipped median L1 density inside rect
  /// to calibrate roll Dmin / relative white balance while preserving real span to border.
  public static func calibrateWhitePoint(
    image: LinearImage, rect: PixelRect, calibration: ReversalCalibration
  ) throws -> ReversalCalibration {
    try Task.checkCancellation()
    let count = try checkedSelectionPixelCount(image: image, rect: rect)
    guard count >= 16 else { throw PrintroomError.invalid("白色选区至少需要 16 个有效 RGB 像素。") }
    var usable: [SIMD3<Float>] = []
    usable.reserveCapacity(count)
    for y in rect.y..<(rect.y + rect.height) {
      for x in rect.x..<(rect.x + rect.width) {
        let raw = image.pixel(x: x, y: y)
        let rgb = [raw.x, raw.y, raw.z]
        guard rgb.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
          throw PrintroomError.invalid("白色选区包含非有限或越界原始 RGB 数值。")
        }
        if rgb.allSatisfy({ $0 > 0 && $0 < 1 }) {
          let l1 = try checked(calibration.cmosMatrix.coefficients.apply(raw), stage: .l1)
          usable.append(l1)
        }
      }
    }
    guard usable.count > count / 2 else {
      throw PrintroomError.invalid("白色选区多数像素已剪切，请选择其他高亮中性区域。")
    }
    var red = usable.map(\.x), green = usable.map(\.y), blue = usable.map(\.z)
    let sampleLinear = SIMD3(median(&red), median(&green), median(&blue))
    let sampleD = density(fromLinear: sampleLinear)
    return try solveRollNeutral(sampleDensity: sampleD, calibration: calibration)
  }

  /// Interference-rejected roll-wide minimum density estimator across valid picture areas.
  public static func estimateAutoWhitePoint(
    _ frames: [PixelBuffer], cmosMatrix: MatrixPreset = .identity
  ) throws -> SIMD3<Float> {
    try Task.checkCancellation()
    guard !frames.isEmpty else {
      throw PrintroomError.invalid("没有可分析的照片，无法自动对齐白色。")
    }
    var rD: [Float] = [], gD: [Float] = [], bD: [Float] = []
    for frame in frames {
      try Task.checkCancellation()
      let count = try checkedPixelCount(width: frame.width, height: frame.height)
      guard frame.pixels.count == count else {
        throw PrintroomError.invalid("像素缓冲区尺寸与像素数量不匹配。")
      }
      let block = min(5, max(1, min(frame.width, frame.height) / 4))
      let tileArea = block * block
      var validR: [Float] = [], validG: [Float] = [], validB: [Float] = []
      validR.reserveCapacity(tileArea)
      validG.reserveCapacity(tileArea)
      validB.reserveCapacity(tileArea)
      for ty in stride(from: 0, through: frame.height - block, by: block) {
        for tx in stride(from: 0, through: frame.width - block, by: block) {
          validR.removeAll(keepingCapacity: true)
          validG.removeAll(keepingCapacity: true)
          validB.removeAll(keepingCapacity: true)
          for dy in 0..<block {
            let row = (ty + dy) * frame.width
            for dx in 0..<block {
              let p = frame.pixels[row + tx + dx]
              if p.x.isFinite && p.y.isFinite && p.z.isFinite
                && p.x > 0 && p.x < 0.995
                && p.y > 0 && p.y < 0.995
                && p.z > 0 && p.z < 0.995
              {
                let l1 = try checked(cmosMatrix.coefficients.apply(SIMD3(p.x, p.y, p.z)), stage: .l1)
                validR.append(l1.x); validG.append(l1.y); validB.append(l1.z)
              }
            }
          }
          guard validR.count * 2 >= tileArea else { continue }
          let medL1 = SIMD3(median(&validR), median(&validG), median(&validB))
          let d = density(fromLinear: medL1)
          rD.append(d.x); gD.append(d.y); bD.append(d.z)
        }
      }
    }
    guard rD.count >= 4 else {
      throw PrintroomError.invalid("整卷有效画面样本不足，无法自动对齐白色。")
    }
    func robustMin(_ values: inout [Float]) -> Float {
      values.sort()
      let n = values.count
      let lo = n >= 20 ? min(n - 1, max(1, Int(Double(n) * 0.002))) : 0
      let hi = min(n - 1, max(lo, Int(Double(n) * 0.005)))
      var sum: Double = 0
      for i in lo...hi { sum += Double(values[i]) }
      return Float(sum / Double(hi - lo + 1))
    }
    return SIMD3(robustMin(&rD), robustMin(&gD), robustMin(&bD))
  }

  /// Independent per-frame automatic exposure estimator for reversal film.
  /// Anchors P98 luminance toward linear 0.60 (Final ≈ 0.82) while capping
  /// P98 peak channel at linear 0.78 (safely below the 0.80 highlight knee)
  /// so sky-heavy and flat frames lift naturally without overexposure.
  public static func automaticExposure(
    _ image: PixelBuffer, calibration: ReversalCalibration,
    adjustments: ReversalFrameAdjustments = .init()
  ) throws -> Float {
    try Task.checkCancellation()
    try validate(calibration)
    try validate(adjustments)
    guard calibration.isCalibrated else {
      throw PrintroomError.invalid("请先完成片基与白色校准后再使用自动曝光。")
    }
    let count = try checkedPixelCount(width: image.width, height: image.height)
    guard image.pixels.count == count else {
      throw PrintroomError.invalid("自动曝光图像尺寸无效。")
    }
    var valid: [SIMD4<Float>] = []
    valid.reserveCapacity(4096)
    for y in 0..<64 {
      for x in 0..<64 {
        let px = min(image.width - 1, (2 * x + 1) * image.width / 128)
        let py = min(image.height - 1, (2 * y + 1) * image.height / 128)
        let p = image.pixels[py * image.width + px]
        if p.x.isFinite && p.y.isFinite && p.z.isFinite
          && p.x > 0 && p.x < 1 && p.y > 0 && p.y < 1 && p.z > 0 && p.z < 1
        {
          valid.append(p)
        }
      }
    }
    guard valid.count >= 64 else {
      throw PrintroomError.invalid("照片有效样本不足，无法计算自动曝光。")
    }
    let points = (0..<1024).map { valid[min(valid.count - 1, (2 * $0 + 1) * valid.count / 2048)] }
    var zeroExposure = adjustments
    zeroExposure.exposure = 0
    let rendered = try render(
      PixelBuffer(width: points.count, height: 1, pixels: points),
      calibration: calibration, adjustments: zeroExposure, stage: .d3)

    let gamma = Double(calibration.gammaView)
    let expFloor = Double(viewExponentFloor)
    let expCeil = Double(viewExponentCeiling)
    var dLum: [Double] = []
    var dPeak: [Double] = []
    dLum.reserveCapacity(points.count)
    dPeak.reserveCapacity(points.count)
    for p in rendered.pixels {
      let lx = pow(10.0, min(expCeil, max(expFloor, -gamma * Double(p.x))))
      let ly = pow(10.0, min(expCeil, max(expFloor, -gamma * Double(p.y))))
      let lz = pow(10.0, min(expCeil, max(expFloor, -gamma * Double(p.z))))
      let lum = 0.22897 * lx + 0.69174 * ly + 0.07929 * lz
      dLum.append(-log10(max(lum, 1e-12)) / gamma)
      dPeak.append(Double(min(p.x, min(p.y, p.z))))
    }
    dLum.sort()
    dPeak.sort()
    let dLumP02 = dLum[Int(floor(Double(dLum.count - 1) * 0.02))]
    let dPeakP02 = dPeak[Int(floor(Double(dPeak.count - 1) * 0.02))]
    let tBlack = Double(blackTransmittance(for: calibration))
    let denom = max(1e-6, 1.0 - tBlack)
    let dHighlightTarget = -log10(max(1e-6, tBlack + denom * 0.60)) / gamma
    let dPeakFloor = -log10(max(1e-6, tBlack + denom * 0.78)) / gamma
    let rawExposure = min(dLumP02 - dHighlightTarget, dPeakP02 - dPeakFloor) / Double(adjustments.contrast)
    guard rawExposure.isFinite else {
      throw PrintroomError.invalid("自动曝光计算产生非有限数值。")
    }
    let lo = Double(ReversalFrameAdjustments.exposureRange.lowerBound)
    let hi = Double(ReversalFrameAdjustments.exposureRange.upperBound)
    let clamped = min(hi, max(lo, rawExposure))
    return Float((clamped * 100.0).rounded() / 100.0)
  }

  /// Frame-level neutral eyedropper: keeps Final luminance while aligning RGB density timing.
  public static func solveFrameNeutral(
    _ samples: PixelBuffer, calibration: ReversalCalibration,
    adjustments: ReversalFrameAdjustments, p3Profile: Data
  ) throws -> ReversalFrameAdjustments {
    try Task.checkCancellation()
    try validate(calibration)
    try validate(adjustments)
    let (count, overflow) = samples.width.multipliedReportingOverflow(by: samples.height)
    guard samples.width > 0, samples.height > 0, !overflow, count <= 169,
      count == samples.pixels.count
    else { throw PrintroomError.invalid("中性点取样尺寸无效。") }

    var usable: [SIMD4<Float>] = []
    for pixel in samples.pixels {
      let rgb = [pixel.x, pixel.y, pixel.z]
      guard rgb.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
        throw PrintroomError.invalid("中性点取样必须是 0…1 之间的有限原始 RGB 数值。")
      }
      if rgb.allSatisfy({ $0 > 0 && $0 < 1 }) { usable.append(pixel) }
    }
    guard usable.count > count / 2 else {
      throw PrintroomError.invalid("中性点附近多数像素已剪切，请选择其他灰白区域。")
    }
    let color = try FinalColorimetry(p3Profile: p3Profile)
    let input = PixelBuffer(width: usable.count, height: 1, pixels: usable)
    let d1Buffer = try render(input, calibration: calibration, adjustments: adjustments, stage: .d1)
    let initialFinal = try render(input, calibration: calibration, adjustments: adjustments, stage: .final)
    let initialRGB = channelMedians(initialFinal.pixels)
    let initialLab = color.lab(initialRGB)
    if hypot(initialLab.y, initialLab.z) <= 1.0 { return adjustments }

    let targetRGB = color.neutralMatchingLuminance(initialRGB)
    let targetLab = color.lab(targetRGB)
    let t = max(1e-6, targetRGB.x)
    let tBlack = Double(blackTransmittance(for: calibration))
    let denom = max(1e-6, 1.0 - tBlack)
    let lTarget = inverseHighlightRolloff(pow(t, 2.6))
    let lRawTarget = max(1e-6, tBlack + denom * lTarget)
    let d3Target = -log10(lRawTarget) / Double(calibration.gammaView)
    let d2Target = Double(midGrayDensity) + (d3Target - Double(midGrayDensity)) / Double(adjustments.contrast)
    let d1Median = channelMedians(d1Buffer.pixels)

    var candidate = SIMD3(
      d2Target - d1Median.x + Double(adjustments.exposure),
      d2Target - d1Median.y + Double(adjustments.exposure),
      d2Target - d1Median.z + Double(adjustments.exposure))

    let lo = Double(ReversalFrameAdjustments.timingRange.lowerBound)
    let hi = Double(ReversalFrameAdjustments.timingRange.upperBound)

    func makeAdjustments(_ v: SIMD3<Double>) -> ReversalFrameAdjustments? {
      let q = SIMD3(
        (v.x * 1000.0).rounded() / 1000.0,
        (v.y * 1000.0).rounded() / 1000.0,
        (v.z * 1000.0).rounded() / 1000.0)
      guard (0..<3).allSatisfy({ q[$0] >= lo && q[$0] <= hi }) else { return nil }
      var next = adjustments
      next.red = Float(q.x)
      next.green = Float(q.y)
      next.blue = Float(q.z)
      return next
    }

    func evaluate(_ adj: ReversalFrameAdjustments) throws -> (rgb: SIMD3<Double>, lab: SIMD3<Double>) {
      let out = try render(input, calibration: calibration, adjustments: adj, stage: .final)
      let rgb = channelMedians(out.pixels)
      return (rgb, color.lab(rgb))
    }

    // Up to 5 damped iterations to remove residual bias from nonlinear median / clipping.
    for _ in 0..<5 {
      try Task.checkCancellation()
      guard let adj = makeAdjustments(candidate) else { break }
      let eval = try evaluate(adj)
      if hypot(eval.lab.y, eval.lab.z) <= 1.0 && abs(eval.lab.x - initialLab.x) <= 0.5 {
        return adj
      }
      let curT = SIMD3(max(1e-6, eval.rgb.x), max(1e-6, eval.rgb.y), max(1e-6, eval.rgb.z))
      let curRaw = SIMD3(
        max(1e-6, tBlack + denom * inverseHighlightRolloff(pow(curT.x, 2.6))),
        max(1e-6, tBlack + denom * inverseHighlightRolloff(pow(curT.y, 2.6))),
        max(1e-6, tBlack + denom * inverseHighlightRolloff(pow(curT.z, 2.6))))
      let curD3 = SIMD3(
        -log10(curRaw.x) / Double(calibration.gammaView),
        -log10(curRaw.y) / Double(calibration.gammaView),
        -log10(curRaw.z) / Double(calibration.gammaView))
      let deltaD3 = SIMD3(repeating: d3Target) - curD3
      let deltaRGB = deltaD3 / Double(adjustments.contrast)
      candidate += deltaRGB * 0.85
      candidate = simd_clamp(candidate, SIMD3(repeating: lo), SIMD3(repeating: hi))
    }

    if let adj = makeAdjustments(candidate) {
      let eval = try evaluate(adj)
      if hypot(eval.lab.y, eval.lab.z) <= 1.0 && abs(eval.lab.x - initialLab.x) <= 0.5 {
        return adj
      }
      _ = targetLab
    }
    throw PrintroomError.invalid("此位置无法在保持亮度的同时达到 Final 中性，请选择其他灰白区域。")
  }

  public static func process(
    _ rgb: SIMD3<Float>, calibration: ReversalCalibration,
    adjustments: ReversalFrameAdjustments, stage: PipelineStage = .final
  ) throws -> SIMD3<Float> {
    try Prepared(calibration: calibration, adjustments: adjustments).process(rgb, stage: stage)
  }

  public static func render(
    _ input: PixelBuffer, calibration: ReversalCalibration,
    adjustments: ReversalFrameAdjustments, stage: PipelineStage = .final
  ) throws -> PixelBuffer {
    let count = try checkedPixelCount(width: input.width, height: input.height)
    guard input.pixels.count == count else {
      throw PrintroomError.invalid("像素缓冲区尺寸与像素数量不匹配。")
    }
    let prepared = try Prepared(calibration: calibration, adjustments: adjustments)
    var pixels: [SIMD4<Float>] = []
    pixels.reserveCapacity(count)
    for pixel in input.pixels {
      let rgb = try prepared.process(SIMD3(pixel.x, pixel.y, pixel.z), stage: stage)
      pixels.append(SIMD4(rgb, 1))
    }
    return PixelBuffer(width: input.width, height: input.height, pixels: pixels)
  }

  public static func validate(_ adjustments: ReversalFrameAdjustments) throws {
    guard adjustments.exposure.isFinite,
      ReversalFrameAdjustments.exposureRange.contains(adjustments.exposure)
    else {
      throw PrintroomError.invalid("逐帧曝光必须为 -2.0…2.0 D 的有限数值。")
    }
    guard [adjustments.red, adjustments.green, adjustments.blue].allSatisfy({
      $0.isFinite && ReversalFrameAdjustments.timingRange.contains($0)
    }) else {
      throw PrintroomError.invalid("逐帧 RGB 调色必须为 -1.0…1.0 D 的有限数值。")
    }
    guard adjustments.contrast.isFinite,
      ReversalFrameAdjustments.contrastRange.contains(adjustments.contrast)
    else {
      throw PrintroomError.invalid("逐帧反差必须为 0.25…4.0 的有限数值。")
    }
  }

  public static func validate(_ calibration: ReversalCalibration) throws {
    guard isFinite(calibration.rollOffsetD),
      (0..<3).allSatisfy({ ReversalCalibration.rollOffsetRange.contains(calibration.rollOffsetD[$0]) })
    else {
      throw PrintroomError.invalid("卷级白平衡偏移必须为 -1.5…1.5 D 的有限数值。")
    }
    guard isFinite(calibration.fadeGain),
      calibration.fadeGain.x >= 1 - 1e-5, calibration.fadeGain.y >= 1 - 1e-5, calibration.fadeGain.z >= 1 - 1e-5
    else {
      throw PrintroomError.invalid("衰减增益必须为大于等于 1 的有限数值。")
    }
    guard calibration.gammaView.isFinite, ReversalCalibration.gammaViewRange.contains(calibration.gammaView) else {
      throw PrintroomError.invalid("观看反差系数必须为 0.2…2.0 的有限数值。")
    }
  }

  private struct Prepared {
    let cmosMatrix: RGBMatrix
    let rollOffsetD: SIMD3<Float>
    let fadeGain: SIMD3<Float>
    let frameOffsetD: SIMD3<Float>
    let contrast: Float
    let gammaView: Float
    let tBlack: Float

    init(calibration: ReversalCalibration, adjustments: ReversalFrameAdjustments) throws {
      try validate(calibration)
      try validate(adjustments)
      cmosMatrix = calibration.cmosMatrix.coefficients
      rollOffsetD = calibration.rollOffsetD
      fadeGain = calibration.fadeGain
      frameOffsetD = adjustments.timingOffsetD
      contrast = adjustments.contrast
      gammaView = calibration.gammaView
      tBlack = blackTransmittance(for: calibration)
    }

    func process(_ rgb: SIMD3<Float>, stage: PipelineStage) throws -> SIMD3<Float> {
      let l0 = try checked(rgb, stage: .l0)
      if stage == .l0 { return l0 }
      let l1 = try checked(cmosMatrix.apply(l0), stage: .l1)
      if stage == .l1 || stage == .l2 { return l1 }
      let d0 = try checked(density(fromLinear: l1), stage: .d0)
      if stage == .d0 { return d0 }
      let pivot = SIMD3<Float>(repeating: midGrayDensity)
      let d1 = try checked(pivot + fadeGain * (d0 + rollOffsetD - pivot), stage: .d1)
      if stage == .d1 { return d1 }
      let d2 = try checked(d1 + frameOffsetD, stage: .d2)
      if stage == .d2 { return d2 }
      let d3 = try checked(pivot + contrast * (d2 - pivot), stage: .d3)
      if stage == .d3 { return d3 }
      let expArg = SIMD3(
        min(viewExponentCeiling, max(viewExponentFloor, -gammaView * d3.x)),
        min(viewExponentCeiling, max(viewExponentFloor, -gammaView * d3.y)),
        min(viewExponentCeiling, max(viewExponentFloor, -gammaView * d3.z)))
      let lRaw = SIMD3(
        pow(10.0, expArg.x),
        pow(10.0, expArg.y),
        pow(10.0, expArg.z))
      let denom = max(1e-6, 1.0 - tBlack)
      let lUnclamped = SIMD3(
        max(0, (lRaw.x - tBlack) / denom),
        max(0, (lRaw.y - tBlack) / denom),
        max(0, (lRaw.z - tBlack) / denom))
      let lView = applyHighlightRolloff(lUnclamped)
      let final = SIMD3(
        lView.x > 0 ? pow(lView.x, invDisplayGamma) : 0,
        lView.y > 0 ? pow(lView.y, invDisplayGamma) : 0,
        lView.z > 0 ? pow(lView.z, invDisplayGamma) : 0)
      return try checked(final, stage: .final)
    }
  }

  private static func median(_ values: inout [Float]) -> Float {
    values.sort()
    let middle = values.count / 2
    return values.count.isMultiple(of: 2)
      ? (values[middle - 1] + values[middle]) / 2 : values[middle]
  }

  private static func channelMedians(_ pixels: [SIMD4<Float>]) -> SIMD3<Double> {
    var result = SIMD3<Double>(repeating: 0)
    for c in 0..<3 {
      let values = pixels.map { Double($0[c]) }.sorted()
      let middle = values.count / 2
      result[c] = values.count.isMultiple(of: 2)
        ? (values[middle - 1] + values[middle]) / 2 : values[middle]
    }
    return result
  }

  private static func checkedPixelCount(width: Int, height: Int) throws -> Int {
    let (count, overflow) = width.multipliedReportingOverflow(by: height)
    guard width > 0, height > 0, !overflow else {
      throw PrintroomError.invalid("图像尺寸必须为正整数且不能溢出。")
    }
    return count
  }

  private static func checkedSelectionPixelCount(image: LinearImage, rect: PixelRect) throws -> Int {
    let pixelCount = try checkedPixelCount(width: image.width, height: image.height)
    let (sampleCount, overflow) = pixelCount.multipliedReportingOverflow(by: 3)
    guard !overflow, image.samples.count == sampleCount else {
      throw PrintroomError.invalid("原始 RGB 图像尺寸与样本数量不匹配。")
    }
    guard rect.x >= 0, rect.y >= 0, rect.width > 0, rect.height > 0,
      rect.x < image.width, rect.y < image.height,
      rect.width <= image.width - rect.x, rect.height <= image.height - rect.y
    else {
      throw PrintroomError.invalid("片基选区必须完全位于原始图像内。")
    }
    return rect.width * rect.height
  }

  private static func isFinite(_ rgb: SIMD3<Float>) -> Bool {
    rgb.x.isFinite && rgb.y.isFinite && rgb.z.isFinite
  }

  private static func checked(_ rgb: SIMD3<Float>, stage: PipelineStage) throws -> SIMD3<Float> {
    guard isFinite(rgb) else { throw PrintroomError.invalid("\(stage.label) 阶段包含非有限 RGB 数值。") }
    return rgb
  }
}
