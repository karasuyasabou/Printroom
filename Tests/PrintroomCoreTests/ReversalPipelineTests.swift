import Foundation
import XCTest
@testable import PrintroomCore

final class ReversalPipelineTests: XCTestCase {
  func testFadeRestorationRecoversTrueDensityAndIsIdempotent() throws {
    // Physical aging model: D0[c] = f[c] * D_true + S[c]
    let fade = SIMD3<Float>(0.85, 1.0, 0.70)
    let stain = SIMD3<Float>(0.08, 0.02, 0.15)

    func rawSample(trueDensity d: Float) -> [UInt16] {
      let d0 = fade * d + stain
      return [
        UInt16(max(0, min(65535, (pow(10.0, -d0.x) * 65535.0).rounded()))),
        UInt16(max(0, min(65535, (pow(10.0, -d0.y) * 65535.0).rounded()))),
        UInt16(max(0, min(65535, (pow(10.0, -d0.z) * 65535.0).rounded()))),
      ]
    }

    func linearPixel(trueDensity d: Float) -> SIMD4<Float> {
      let d0 = fade * d + stain
      return SIMD4(pow(10.0, -d0.x), pow(10.0, -d0.y), pow(10.0, -d0.z), 1)
    }

    // Calibrate from unexposed black border (true D = 3.05 -> deltaD = 2.0)
    let borderImage = LinearImage(
      width: 4, height: 4,
      samples: Array(repeating: rawSample(trueDensity: 3.05), count: 16).flatMap { $0 })
    let initialCal = try ReversalPipeline.calibrateBorder(
      image: borderImage, rect: PixelRect(x: 0, y: 0, width: 4, height: 4),
      sourceFrameID: UUID(), cmosMatrix: .identity)
    XCTAssertTrue(initialCal.hasBorder)
    XCTAssertFalse(initialCal.hasRollNeutral)
    XCTAssertFalse(initialCal.isCalibrated)
    XCTAssertEqual(initialCal.fadeGain, SIMD3(repeating: 1))
    XCTAssertEqual(initialCal.rollOffsetD, .zero)

    // Roll neutral eyedropper on bright neutral snow (true D = 0.25, NOT 1.05 mid gray)
    let snowPixels = Array(repeating: linearPixel(trueDensity: 0.25), count: 25)
    let snowBuf = PixelBuffer(width: 5, height: 5, pixels: snowPixels)
    let calibrated = try ReversalPipeline.solveRollNeutral(snowBuf, calibration: initialCal)
    XCTAssertTrue(calibrated.isCalibrated)

    // Reverse step order (neutral -> border) must yield identical rollOffsetD and fadeGain
    let neutralFirst = try ReversalPipeline.solveRollNeutral(snowBuf, calibration: ReversalCalibration())
    XCTAssertFalse(neutralFirst.hasBorder)
    XCTAssertTrue(neutralFirst.hasRollNeutral)
    XCTAssertFalse(neutralFirst.isCalibrated)
    XCTAssertEqual(neutralFirst.fadeGain, SIMD3(repeating: 1))
    XCTAssertEqual(neutralFirst.rollOffsetD, .zero)
    let completedReverse = try ReversalPipeline.calibrateBorder(
      image: borderImage, rect: PixelRect(x: 0, y: 0, width: 4, height: 4),
      sourceFrameID: UUID(), cmosMatrix: .identity, existing: neutralFirst)
    XCTAssertTrue(completedReverse.isCalibrated)
    XCTAssertEqual(completedReverse.rollOffsetD.x, calibrated.rollOffsetD.x, accuracy: 1e-5)
    XCTAssertEqual(completedReverse.rollOffsetD.y, calibrated.rollOffsetD.y, accuracy: 1e-5)
    XCTAssertEqual(completedReverse.rollOffsetD.z, calibrated.rollOffsetD.z, accuracy: 1e-5)
    XCTAssertEqual(completedReverse.fadeGain.x, calibrated.fadeGain.x, accuracy: 1e-5)
    XCTAssertEqual(completedReverse.fadeGain.y, calibrated.fadeGain.y, accuracy: 1e-5)
    XCTAssertEqual(completedReverse.fadeGain.z, calibrated.fadeGain.z, accuracy: 1e-5)

    // Fade gain must match 1/fade closely
    XCTAssertEqual(calibrated.fadeGain.x, 1.0 / fade.x, accuracy: 0.005)
    XCTAssertEqual(calibrated.fadeGain.y, 1.0 / fade.y, accuracy: 0.005)
    XCTAssertEqual(calibrated.fadeGain.z, 1.0 / fade.z, accuracy: 0.005)

    // Repeating eyedropper on the same snow patch must be idempotent
    let repeated = try ReversalPipeline.solveRollNeutral(snowBuf, calibration: calibrated)
    XCTAssertEqual(repeated.rollOffsetD.x, calibrated.rollOffsetD.x, accuracy: 1e-4)
    XCTAssertEqual(repeated.rollOffsetD.y, calibrated.rollOffsetD.y, accuracy: 1e-4)
    XCTAssertEqual(repeated.rollOffsetD.z, calibrated.rollOffsetD.z, accuracy: 1e-4)

    // All neutral steps from snow (0.25) to mid gray (1.05) to deep shadow (2.5) must be neutral,
    // and snow must stay bright (around true D=0.25, NOT crushed to 1.05!).
    for trueD: Float in [0.25, 0.65, 1.05, 1.80, 2.50] {
      let p = linearPixel(trueDensity: trueD)
      let d1 = try ReversalPipeline.process(SIMD3(p.x, p.y, p.z), calibration: calibrated, adjustments: .init(), stage: .d1)
      XCTAssertEqual(d1.x, d1.y, accuracy: 0.01, "R vs G neutrality at D=\(trueD)")
      XCTAssertEqual(d1.z, d1.y, accuracy: 0.01, "B vs G neutrality at D=\(trueD)")
    }
    let snowD1 = try ReversalPipeline.process(
      SIMD3(snowPixels[0].x, snowPixels[0].y, snowPixels[0].z),
      calibration: calibrated, adjustments: .init(), stage: .d1)
    XCTAssertLessThan(snowD1.y, 0.45, "Snow must stay bright, not crushed to 1.05 mid gray")

    // Black-point zeroing: recovered border maps exactly to Final 0.0 when frameExposure == 0
    let tBlack = ReversalPipeline.blackTransmittance(for: calibrated)
    XCTAssertGreaterThan(tBlack, 0)
    let borderFinal = try ReversalPipeline.process(
      calibrated.borderLinearRGB!, calibration: calibrated, adjustments: .init(), stage: .final)
    XCTAssertEqual(borderFinal.x, 0, accuracy: 1e-4)
    XCTAssertEqual(borderFinal.y, 0, accuracy: 1e-4)
    XCTAssertEqual(borderFinal.z, 0, accuracy: 1e-4)

    // Roll neutral eyedropper preserves average brightness when red stain is high
    let stainedBorder = LinearImage(
      width: 4, height: 4,
      samples: Array(repeating: [UInt16(100), 400, 500], count: 16).flatMap { $0 })
    let stainedCal = try ReversalPipeline.calibrateBorder(
      image: stainedBorder, rect: PixelRect(x: 0, y: 0, width: 4, height: 4), sourceFrameID: UUID())
    let brightSnow = PixelBuffer(
      width: 5, height: 5,
      pixels: Array(repeating: SIMD4<Float>(0.25, 0.50, 0.42, 1), count: 25))
    let stainedEvalGain = try ReversalPipeline.computeFadeGain(
      borderDensity: stainedCal.borderDensity!, rollOffsetD: .zero, strict: false)
    let pivot = SIMD3<Float>(repeating: ReversalPipeline.midGrayDensity)
    let beforeSnowD1 = pivot + stainedEvalGain * (ReversalPipeline.density(fromLinear: SIMD3(0.25, 0.50, 0.42)) - pivot)
    let beforeAvg = (beforeSnowD1.x + beforeSnowD1.y + beforeSnowD1.z) / 3
    let solvedStained = try ReversalPipeline.solveRollNeutral(brightSnow, calibration: stainedCal)
    let afterSnowD1 = try ReversalPipeline.process(
      SIMD3(0.25, 0.50, 0.42), calibration: solvedStained, adjustments: .init(), stage: .d1)
    XCTAssertEqual(afterSnowD1.x, beforeAvg, accuracy: 0.01)
    XCTAssertEqual(afterSnowD1.y, beforeAvg, accuracy: 0.01)
    XCTAssertEqual(afterSnowD1.z, beforeAvg, accuracy: 0.01)
    let repeatedStained = try ReversalPipeline.solveRollNeutral(brightSnow, calibration: solvedStained)
    XCTAssertEqual(repeatedStained.rollOffsetD.x, solvedStained.rollOffsetD.x, accuracy: 1e-4)
    XCTAssertEqual(repeatedStained.rollOffsetD.y, solvedStained.rollOffsetD.y, accuracy: 1e-4)
    XCTAssertEqual(repeatedStained.rollOffsetD.z, solvedStained.rollOffsetD.z, accuracy: 1e-4)
  }

  func testWhitePointRectSelectionAndAutoEstimator() throws {
    // 1. Rectangular white-point selection works in both orders (border -> whitePoint and whitePoint -> border)
    let borderImage = LinearImage(
      width: 4, height: 4,
      samples: Array(repeating: [UInt16(120), 180, 220], count: 16).flatMap { $0 })
    let whiteImage = LinearImage(
      width: 8, height: 8,
      samples: Array(repeating: [UInt16(18000), 26000, 24000], count: 64).flatMap { $0 })

    let borderFirst = try ReversalPipeline.calibrateBorder(
      image: borderImage, rect: PixelRect(x: 0, y: 0, width: 4, height: 4), sourceFrameID: UUID())
    let rectAB = try ReversalPipeline.calibrateWhitePoint(
      image: whiteImage, rect: PixelRect(x: 0, y: 0, width: 8, height: 8), calibration: borderFirst)
    XCTAssertTrue(rectAB.isCalibrated)

    let whiteFirst = try ReversalPipeline.calibrateWhitePoint(
      image: whiteImage, rect: PixelRect(x: 0, y: 0, width: 8, height: 8), calibration: ReversalCalibration())
    XCTAssertFalse(whiteFirst.isCalibrated)
    XCTAssertTrue(whiteFirst.hasRollNeutral)
    XCTAssertFalse(whiteFirst.hasBorder)
    let rectBA = try ReversalPipeline.calibrateBorder(
      image: borderImage, rect: PixelRect(x: 0, y: 0, width: 4, height: 4),
      sourceFrameID: UUID(), existing: whiteFirst)
    XCTAssertTrue(rectBA.isCalibrated)
    XCTAssertEqual(rectBA.rollOffsetD.x, rectAB.rollOffsetD.x, accuracy: 1e-5)
    XCTAssertEqual(rectBA.rollOffsetD.y, rectAB.rollOffsetD.y, accuracy: 1e-5)
    XCTAssertEqual(rectBA.rollOffsetD.z, rectAB.rollOffsetD.z, accuracy: 1e-5)
    XCTAssertEqual(rectBA.fadeGain.x, rectAB.fadeGain.x, accuracy: 1e-5)
    XCTAssertEqual(rectBA.fadeGain.y, rectAB.fadeGain.y, accuracy: 1e-5)
    XCTAssertEqual(rectBA.fadeGain.z, rectAB.fadeGain.z, accuracy: 1e-5)

    // Mostly clipped white-point selection must fail
    let clippedImage = LinearImage(width: 4, height: 4, samples: Array(repeating: UInt16(65535), count: 48))
    XCTAssertThrowsError(try ReversalPipeline.calibrateWhitePoint(
      image: clippedImage, rect: PixelRect(x: 0, y: 0, width: 4, height: 4), calibration: borderFirst))

    // 2. Auto white-point estimator rejects pinholes/clipped glitches and recovers true minimum density
    let w = 100, h = 100
    var darkFrame = Array(repeating: SIMD4<Float>(0.10, 0.12, 0.11, 1), count: w * h)
    // Inject isolated bright pinhole & clipped pixels across dark frame
    darkFrame[10 * w + 10] = SIMD4(0.999, 0.999, 0.999, 1)
    darkFrame[20 * w + 30] = SIMD4(0.98, 0.98, 0.98, 1)
    darkFrame[50 * w + 50] = SIMD4(1.0, 1.0, 1.0, 1)
    var brightFrame = Array(repeating: SIMD4<Float>(0.18, 0.20, 0.19, 1), count: w * h)
    // Put a real bright snow patch (15x15 = 9 full 5x5 blocks -> ~1.1% of 800 total blocks across 2 frames)
    let trueSnow = SIMD3<Float>(0.55, 0.65, 0.60)
    for y in 10..<25 {
      for x in 10..<25 {
        brightFrame[y * w + x] = SIMD4(trueSnow, 1)
      }
    }
    // Also inject a clipped specular patch (should be excluded by < 0.995 filter)
    for y in 60..<70 {
      for x in 60..<70 {
        brightFrame[y * w + x] = SIMD4(0.999, 0.999, 0.999, 1)
      }
    }
    let estimatedDMin = try ReversalPipeline.estimateAutoWhitePoint([
      PixelBuffer(width: w, height: h, pixels: darkFrame),
      PixelBuffer(width: w, height: h, pixels: brightFrame),
    ])
    let expectedDMin = ReversalPipeline.density(fromLinear: trueSnow)
    XCTAssertEqual(estimatedDMin.x, expectedDMin.x, accuracy: 0.01)
    XCTAssertEqual(estimatedDMin.y, expectedDMin.y, accuracy: 0.01)
    XCTAssertEqual(estimatedDMin.z, expectedDMin.z, accuracy: 0.01)
  }

  func testGammaViewAndExposureTranslation() throws {
    var cal = ReversalCalibration()
    cal.gammaView = 0.70

    // D = 1.05 -> L_view = 10^(-0.70 * 1.05) ≈ 0.184077 -> Final = L_view^(1/2.6)
    let midRGB = SIMD3<Float>(repeating: pow(10.0, -1.05))
    let midFinal = try ReversalPipeline.process(midRGB, calibration: cal, adjustments: .init(), stage: .final)
    let expectedMidLView: Float = pow(10.0, -0.70 * 1.05)
    XCTAssertEqual(expectedMidLView, 0.1841, accuracy: 0.001)
    XCTAssertEqual(midFinal.x, pow(expectedMidLView, 1.0 / 2.6), accuracy: 1e-4)

    // D = 0.15 -> L_view = 10^(-0.70 * 0.15) ≈ 0.785236
    let hiRGB = SIMD3<Float>(repeating: pow(10.0, -0.15))
    let hiFinal = try ReversalPipeline.process(hiRGB, calibration: cal, adjustments: .init(), stage: .final)
    let expectedHiLView: Float = pow(10.0, -0.70 * 0.15)
    XCTAssertEqual(expectedHiLView, 0.7852, accuracy: 0.001)
    XCTAssertEqual(hiFinal.x, pow(expectedHiLView, 1.0 / 2.6), accuracy: 1e-4)

    // Frame exposure shift translates D2 uniformly without changing slope/contrast
    let darkRGB = SIMD3<Float>(repeating: pow(10.0, -2.05))
    let adj = ReversalFrameAdjustments(exposure: 0.5)
    let midD2 = try ReversalPipeline.process(midRGB, calibration: cal, adjustments: adj, stage: .d2)
    let darkD2 = try ReversalPipeline.process(darkRGB, calibration: cal, adjustments: adj, stage: .d2)
    XCTAssertEqual(midD2.x, 0.55, accuracy: 1e-4)
    XCTAssertEqual(darkD2.x - midD2.x, 1.0, accuracy: 1e-4)
  }

  func testBoundaryProtections() throws {
    // Border too bright (deltaD <= 0.05) must throw on strict calibration
    let brightBorder = LinearImage(width: 4, height: 4, samples: Array(repeating: UInt16(10000), count: 48))
    XCTAssertThrowsError(try ReversalPipeline.calibrateBorder(
      image: brightBorder, rect: PixelRect(x: 0, y: 0, width: 4, height: 4), sourceFrameID: nil))

    // Non-strict computeFadeGain clamps deltaD to 0.05 without division by zero or negative flip
    let clampedGain = try ReversalPipeline.computeFadeGain(
      borderDensity: SIMD3(1.0, 2.0, 0.5), rollOffsetD: .zero, strict: false)
    XCTAssertEqual(clampedGain.x, 19.0, accuracy: 1e-4)
    XCTAssertEqual(clampedGain.y, 1.0, accuracy: 1e-4)
    XCTAssertEqual(clampedGain.z, 19.0, accuracy: 1e-4)

    // Zero / negative border linear samples are protected by epsilon 1e-6
    let blackBorder = LinearImage(width: 4, height: 4, samples: Array(repeating: UInt16(0), count: 48))
    let cal = try ReversalPipeline.calibrateBorder(
      image: blackBorder, rect: PixelRect(x: 0, y: 0, width: 4, height: 4), sourceFrameID: UUID())
    XCTAssertEqual(cal.borderDensity!.x, 6.0, accuracy: 1e-3)

    // Extreme D3 does not produce NaN/Inf in Final
    let out = try ReversalPipeline.process(
      SIMD3(-1, 0, 100), calibration: cal, adjustments: .init(exposure: 2.0, contrast: 4.0), stage: .final)
    XCTAssertTrue(out.x.isFinite && out.y.isFinite && out.z.isFinite)
    XCTAssertTrue((0...1).contains(out.x) && (0...1).contains(out.y) && (0...1).contains(out.z))
  }

  func testHighlightRolloffPreventsFluorescentClipping() throws {
    // 1. Exact identity below knee (0.80)
    let belowSamples: [SIMD3<Float>] = [
      SIMD3(0, 0, 0),
      SIMD3(0.1841, 0.1841, 0.1841),
      SIMD3(0.7852, 0.42, 0.15),
      SIMD3(0.80, 0.80, 0.80),
      SIMD3(0.20, 0.80, 0.65),
    ]
    for sample in belowSamples {
      XCTAssertEqual(ReversalPipeline.applyHighlightRolloff(sample), sample)
    }

    // 2. Smooth compression, hue-order preservation, and path-to-white desaturation
    var cal = ReversalCalibration()
    cal.gammaView = 0.70
    let exposures: [Float] = [0.0, 0.3, 0.6, 1.0, 1.5]
    let testCases: [(name: String, d: SIMD3<Float>, order: (Int, Int, Int))] = [
      ("warm", SIMD3(0.15, 0.30, 0.70), (0, 1, 2)),
      ("sky", SIMD3(0.70, 0.35, 0.15), (2, 1, 0)),
      ("red", SIMD3(0.10, 0.85, 0.85), (0, 1, 2)),
    ]
    for test in testCases {
      let linear = SIMD3<Float>(
        pow(10.0, -test.d.x),
        pow(10.0, -test.d.y),
        pow(10.0, -test.d.z))
      var prev: SIMD3<Float>?
      var spreads: [Float] = []
      for exp in exposures {
        let final = try ReversalPipeline.process(
          linear, calibration: cal, adjustments: .init(exposure: exp), stage: .final)
        XCTAssertTrue(final.x.isFinite && final.y.isFinite && final.z.isFinite)
        XCTAssertTrue((0..<1).contains(final.x) || final.x == 1.0)
        // Channel ordering preserved (no Notorious Six skew)
        XCTAssertGreaterThanOrEqual(final[test.order.0], final[test.order.1] - 1e-6, "\(test.name) exp=\(exp)")
        XCTAssertGreaterThanOrEqual(final[test.order.1], final[test.order.2] - 1e-6, "\(test.name) exp=\(exp)")
        if let prev {
          // Monotonic per-channel increase with exposure
          for c in 0..<3 {
            XCTAssertGreaterThanOrEqual(final[c], prev[c] - 1e-6, "\(test.name) ch=\(c) exp=\(exp)")
          }
        }
        prev = final
        let spread = max(final.x, max(final.y, final.z)) - min(final.x, min(final.y, final.z))
        spreads.append(spread)
      }
      // At strong overexposure (1.5 D), chroma spread decreases cleanly toward white
      XCTAssertLessThan(spreads.last!, spreads[1], "\(test.name) should desaturate toward white under strong overexposure")
      XCTAssertLessThan(spreads.last!, 0.08, "\(test.name) should approach white at +1.5 D overexposure")
      // At +0.3 D, should not hard-brick at 1.0 (linear < 0.995, gamma-encoded < 0.999)
      let exp03 = try ReversalPipeline.process(
        linear, calibration: cal, adjustments: .init(exposure: 0.3), stage: .final)
      let exp03Peak = max(exp03.x, max(exp03.y, exp03.z))
      XCTAssertLessThan(exp03Peak, 0.999, "\(test.name) should roll off smoothly instead of hard-clipping")
      XCTAssertLessThan(pow(exp03Peak, 2.6), 0.995, "\(test.name) linear peak should remain below 0.995 at +0.3 D")
    }

    // 3. solveFrameNeutral converges cleanly on a bright colored highlight above the knee (lView > 0.80)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let p3Profile = try Data(contentsOf: root.appendingPathComponent("ICC/DCIP3_D65.icc"))
    let highlightLinear = SIMD3<Float>(
      pow(10.0, -0.05),
      pow(10.0, -0.10),
      pow(10.0, -0.16))
    let samples = PixelBuffer(
      width: 5, height: 5,
      pixels: Array(repeating: SIMD4(highlightLinear, 1), count: 25))
    let borderImage = LinearImage(
      width: 4, height: 4,
      samples: Array(repeating: [UInt16(100), 100, 100], count: 16).flatMap { $0 })
    var neutralCal = try ReversalPipeline.calibrateBorder(
      image: borderImage, rect: PixelRect(x: 0, y: 0, width: 4, height: 4), sourceFrameID: UUID())
    neutralCal.neutralDensity = SIMD3(0.15, 0.15, 0.15)
    neutralCal = try ReversalPipeline.recalibrate(neutralCal, rollOffsetD: .zero, gammaView: 0.70)
    let before = try ReversalPipeline.process(highlightLinear, calibration: neutralCal, adjustments: .init(), stage: .final)
    XCTAssertGreaterThan(pow(max(before.x, max(before.y, before.z)), 2.6), ReversalPipeline.highlightKnee)
    let solved = try ReversalPipeline.solveFrameNeutral(
      samples, calibration: neutralCal, adjustments: .init(), p3Profile: p3Profile)
    let after = try ReversalPipeline.process(highlightLinear, calibration: neutralCal, adjustments: solved, stage: .final)
    XCTAssertEqual(after.x, after.y, accuracy: 0.01)
    XCTAssertEqual(after.z, after.y, accuracy: 0.01)
  }

  func testSimpleAxisRoundTripAndConstraints() {
    let base = ReversalFrameAdjustments(exposure: 0.3, red: -0.1, green: 0.05, blue: 0.15, contrast: 1.2)
    for axis in ReversalSimpleAxis.allCases {
      let moved = axis.moving(0.25, in: base)
      XCTAssertEqual(axis.value(in: moved), axis.value(in: base) + 0.25, accuracy: 0.002)
      XCTAssertTrue(ReversalFrameAdjustments.exposureRange.contains(moved.exposure))
      XCTAssertTrue(ReversalFrameAdjustments.timingRange.contains(moved.red))
      XCTAssertTrue(ReversalFrameAdjustments.timingRange.contains(moved.green))
      XCTAssertTrue(ReversalFrameAdjustments.timingRange.contains(moved.blue))
      XCTAssertEqual(moved.contrast, 1.2)
    }
    let extreme = ReversalSimpleAxis.exposure.setting(2.0, in: .init())
    XCTAssertEqual(extreme.exposure, 2.0, accuracy: 0.001)
    let warm = ReversalSimpleAxis.temperature.setting(0.5, in: .init())
    XCTAssertLessThan(warm.red, 0)
    XCTAssertGreaterThan(warm.blue, 0)
  }

  func testCPUAndMetalAgreementAndD1CacheReuse() throws {
    #if !canImport(Metal) && !os(Windows)
    throw XCTSkip("GPU pipeline unavailable on this platform.")
    #else
    let gpu = try MetalPipeline()
    let session = gpu.makeSession()
    var seed: UInt64 = 991231
    func random() -> Float {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1
      return Float((seed >> 32) & 0xffff) / 65535
    }
    var pixels = (0..<4096).map { _ in SIMD4<Float>(random(), random(), random(), 1) }
    pixels += [
      SIMD4(0, 0, 0, 1), SIMD4(1, 1, 1, 1), SIMD4(-0.05, 1.5, 1e-6, 1),
      SIMD4(0.95, 0.55, 0.15, 1), SIMD4(0.20, 0.65, 0.98, 1), SIMD4(0.99, 0.25, 0.25, 1),
    ]
    let input = PixelBuffer(width: pixels.count, height: 1, pixels: pixels)
    let borderImage = LinearImage(
      width: 4, height: 4,
      samples: Array(repeating: [UInt16(100), 50, 200], count: 16).flatMap { $0 })
    var cal = try ReversalPipeline.calibrateBorder(
      image: borderImage, rect: PixelRect(x: 0, y: 0, width: 4, height: 4),
      sourceFrameID: UUID(), cmosMatrix: .sonyA7CII)
    cal.neutralDensity = SIMD3(0.3, 0.35, 0.4)
    cal = try ReversalPipeline.recalibrate(cal, rollOffsetD: SIMD3(-0.05, 0.02, 0.12), gammaView: 0.70)
    XCTAssertTrue(cal.isCalibrated)
    let inputID = UUID()

    let adjustmentsList = [
      ReversalFrameAdjustments(),
      ReversalFrameAdjustments(exposure: 0.45, red: -0.08, green: 0.03, blue: 0.11, contrast: 1.15),
      ReversalFrameAdjustments(exposure: 1.2, red: -0.1, green: 0.0, blue: 0.15, contrast: 1.1),
      ReversalFrameAdjustments(exposure: -1.5, red: 0.9, green: -0.8, blue: 0.7, contrast: 2.5),
    ]
    for adj in adjustmentsList {
      for stage in PipelineStage.allCases {
        let cpu = try ReversalPipeline.render(input, calibration: cal, adjustments: adj, stage: stage)
        let actual = try session.renderReversal(input, calibration: cal, adjustments: adj, stage: stage, inputIdentity: inputID)
        for i in pixels.indices {
          for c in 0..<3 {
            let diff = abs(cpu.pixels[i][c] - actual.pixels[i][c])
            let bound: Float = stage == .final ? 2e-4 : 2e-5 + 2e-5 * abs(cpu.pixels[i][c])
            XCTAssertLessThanOrEqual(diff, bound, "\(stage) sample \(i) channel \(c)")
          }
        }
      }
    }
    XCTAssertGreaterThan(session.statistics.densityCacheHits, 0, "Expected D1 cache hits across frame adjustments")
    #endif
  }

  func testPersistenceMigrationAndSnapshotIsolation() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("printroom-rev-proj-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data([0x49, 0x49, 0x2a, 0]).write(to: dir.appendingPathComponent("A.tiff"))

    // 1. Negative roll round-trip without filmType field behaves as negative
    let neg = try ProjectStore.open(folder: dir)
    XCTAssertEqual(neg.filmType, .negative)
    XCTAssertEqual(neg.algorithmVersion, algorithmVersion)
    try ProjectStore.save(neg, folder: dir)
    let negBytes = try Data(contentsOf: dir.appendingPathComponent(ProjectStore.filename))
    var negJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: negBytes) as? [String: Any])
    negJSON.removeValue(forKey: "filmType")
    negJSON.removeValue(forKey: "reversalCalibration")
    let legacyBytes = try JSONSerialization.data(withJSONObject: negJSON, options: [.sortedKeys])
    try legacyBytes.write(to: dir.appendingPathComponent(ProjectStore.filename))
    let reopenedLegacy = try ProjectStore.open(folder: dir)
    XCTAssertEqual(reopenedLegacy.filmType, .negative)
    XCTAssertEqual(reopenedLegacy.algorithmVersion, algorithmVersion)

    // 2. Switching to reversal and saving backs up original negative bytes
    //    Also verify partial (border-only, neutral-only) and full calibration round-trip.
    var rev = reopenedLegacy
    rev.filmType = .reversal
    rev.frames[0].reversalAdjustments = ReversalFrameAdjustments(exposure: 0.4, red: -0.05, green: 0.02, blue: 0.08, contrast: 1.1)
    let border = LinearImage(width: 4, height: 4, samples: Array(repeating: [UInt16(120), 80, 200], count: 16).flatMap { $0 })
    var borderOnly = try ReversalPipeline.calibrateBorder(image: border, rect: PixelRect(x: 0, y: 0, width: 4, height: 4), sourceFrameID: rev.frames[0].id)
    borderOnly.sourceWidth = 100
    borderOnly.sourceHeight = 100
    rev.reversalCalibration = borderOnly
    try ProjectStore.save(rev, folder: dir)

    let loadedBorderOnly = try ProjectStore.open(folder: dir)
    XCTAssertTrue(loadedBorderOnly.reversalCalibration.hasBorder)
    XCTAssertFalse(loadedBorderOnly.reversalCalibration.hasRollNeutral)
    XCTAssertFalse(loadedBorderOnly.reversalCalibration.isCalibrated)
    XCTAssertEqual(loadedBorderOnly.reversalCalibration, borderOnly)

    let neutralPixels = PixelBuffer(width: 5, height: 5, pixels: Array(repeating: SIMD4<Float>(0.25, 0.35, 0.30, 1), count: 25))
    let neutralOnly = try ReversalPipeline.solveRollNeutral(neutralPixels, calibration: ReversalCalibration())
    rev.reversalCalibration = neutralOnly
    try ProjectStore.save(rev, folder: dir)
    let loadedNeutralOnly = try ProjectStore.open(folder: dir)
    XCTAssertFalse(loadedNeutralOnly.reversalCalibration.hasBorder)
    XCTAssertTrue(loadedNeutralOnly.reversalCalibration.hasRollNeutral)
    XCTAssertFalse(loadedNeutralOnly.reversalCalibration.isCalibrated)
    XCTAssertEqual(loadedNeutralOnly.reversalCalibration, neutralOnly)

    var fullCal = try ReversalPipeline.solveRollNeutral(neutralPixels, calibration: borderOnly)
    fullCal.sourceWidth = 100
    fullCal.sourceHeight = 100
    rev.reversalCalibration = fullCal
    try ProjectStore.save(rev, folder: dir)

    let loadedRev = try ProjectStore.open(folder: dir)
    XCTAssertEqual(loadedRev.filmType, .reversal)
    XCTAssertEqual(loadedRev.algorithmVersion, reversalAlgorithmVersion)
    XCTAssertTrue(loadedRev.reversalCalibration.isCalibrated)
    XCTAssertEqual(loadedRev.reversalCalibration, rev.reversalCalibration)
    XCTAssertEqual(loadedRev.frames[0].reversalAdjustments, rev.frames[0].reversalAdjustments)

    // 3. Cross-mode ParameterSnapshot must throw
    let negSnap = ParameterSnapshot(frame: neg.frames[0], filmType: .negative)
    XCTAssertThrowsError(try negSnap.applying(to: loadedRev, targets: [loadedRev.frames[0].id]))
    let revSnap = ParameterSnapshot(frame: loadedRev.frames[0], filmType: .reversal)
    XCTAssertNoThrow(try revSnap.applying(to: loadedRev, targets: [loadedRev.frames[0].id]))
  }

  func testReversalAutoCropPolarityAndExport() async throws {
    // Reversal synthetic frame: dark border (low transmittance = 4000), bright interior (40000)
    let w = 800, h = 533, angle = 1.2 * Double.pi / 180
    var samples = [UInt16](repeating: 4000, count: w * h * 3)
    for y in 0..<h { for x in 0..<w {
      let dx = Double(x) - 400, dy = Double(y) - 266.5
      let u = cos(angle) * dx + sin(angle) * dy
      let v = -sin(angle) * dx + cos(angle) * dy
      if abs(u - 4) < 350 && abs(v + 3) < 233 {
        for c in 0..<3 { samples[(y * w + x) * 3 + c] = 40000 }
      }
    } }
    let image = LinearImage(width: w, height: h, samples: samples)
    let analysis = try AutoCropAnalyzer.prepare(image, sourceWidth: w, sourceHeight: h, filmType: .reversal)
    let template = try AutoCropAnalyzer.template(fromSeeds: [analysis.seed], aspectRatio: 1.5)
    let fit = try AutoCropAnalyzer.fit(analysis, template: template, sourceWidth: w, sourceHeight: h, requiresAllEdges: true)
    XCTAssertFalse(fit.needsReview)
    XCTAssertEqual(fit.crop.centerX * 800, 404, accuracy: 2)
    XCTAssertEqual(fit.crop.centerY * 533, 263.5, accuracy: 2)
    XCTAssertEqual(fit.crop.angleDegrees, -1.2, accuracy: 0.2)

    // Export reversal TIFF and JPEG using OutputColorConverter
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("printroom-rev-exp-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let p3 = try Data(contentsOf: root.appendingPathComponent("ICC/DCIP3_D65.icc"))
    let lut = try CubeLUT(url: root.appendingPathComponent(CineonLogLUT.kodak2383.path))
    let src = dir.appendingPathComponent("src.tiff")
    try TIFFCodec.write(url: src, width: 16, height: 12, profile: nil) { rows in
      Array(repeating: UInt16(18000), count: rows.count * 16 * 3)
    }
    let engine = ExportEngine()
    for format in ExportFormat.allCases {
      let dst = dir.appendingPathComponent("out.\(format.fileExtension)")
      var settings = ProjectExportSettings(profile: .displayP3, compression: .deflate)
      settings.format = format
      let request = try ExportRequest(
        source: src, destination: dst, calibration: FilmCalibration(),
        adjustments: FrameAdjustments(), settings: settings,
        filmType: .reversal, reversalCalibration: ReversalCalibration(),
        reversalAdjustments: ReversalFrameAdjustments(exposure: 0.2))
      let summary = try await engine.run(request, lut: lut, p3Profile: p3)
      XCTAssertEqual(summary.completedCount, 1)
      XCTAssertTrue(FileManager.default.fileExists(atPath: dst.path))
    }
  }

  func testAutomaticExposure() throws {
    let borderImage = LinearImage(
      width: 4, height: 4,
      samples: Array(repeating: [UInt16(120), 120, 120], count: 16).flatMap { $0 })
    var cal = try ReversalPipeline.calibrateBorder(
      image: borderImage, rect: PixelRect(x: 0, y: 0, width: 4, height: 4), sourceFrameID: UUID())
    cal.neutralDensity = SIMD3(0.20, 0.20, 0.20)
    cal = try ReversalPipeline.recalibrate(cal, rollOffsetD: .zero, gammaView: 0.70)

    func makeFrame(_ pixels: [SIMD4<Float>]) -> PixelBuffer {
      PixelBuffer(width: 64, height: 64, pixels: pixels)
    }

    // 1. Underexposed dark frame (0.05 linear) lifts cleanly so P98 luminance reaches ~0.60 linear (Final ~0.82)
    let underPixels = Array(repeating: SIMD4<Float>(0.05, 0.05, 0.05, 1), count: 64 * 64)
    let underBuf = makeFrame(underPixels)
    let underExp = try ReversalPipeline.automaticExposure(underBuf, calibration: cal)
    XCTAssertGreaterThan(underExp, 0.5)
    let underOut = try ReversalPipeline.process(
      SIMD3(0.05, 0.05, 0.05), calibration: cal, adjustments: .init(exposure: underExp), stage: .final)
    XCTAssertEqual(pow(underOut.y, 2.6), 0.60, accuracy: 0.03)

    // 2. Sky-heavy flat frame (like DSC07367: 60% sky at 0.18, 40% highlights at 0.26) lifts cleanly instead of stalling at 0
    var flatPixels = Array(repeating: SIMD4<Float>(0.18, 0.18, 0.18, 1), count: 64 * 64)
    for i in 0..<(64 * 26) { flatPixels[i] = SIMD4(0.26, 0.26, 0.26, 1) }
    let flatExp = try ReversalPipeline.automaticExposure(makeFrame(flatPixels), calibration: cal)
    XCTAssertGreaterThan(flatExp, 0.15)
    let flatOut = try ReversalPipeline.process(
      SIMD3(0.26, 0.26, 0.26), calibration: cal, adjustments: .init(exposure: flatExp), stage: .final)
    XCTAssertEqual(pow(flatOut.y, 2.6), 0.60, accuracy: 0.03)

    // 3. Overexposed frame (0.95 linear) pulls back negatively so P98 luminance lands near 0.60 linear
    let overPixels = Array(repeating: SIMD4<Float>(0.95, 0.95, 0.95, 1), count: 64 * 64)
    let overBuf = makeFrame(overPixels)
    let overExp = try ReversalPipeline.automaticExposure(overBuf, calibration: cal)
    XCTAssertLessThan(overExp, 0)
    let overOut = try ReversalPipeline.process(
      SIMD3(0.95, 0.95, 0.95), calibration: cal, adjustments: .init(exposure: overExp), stage: .final)
    XCTAssertEqual(pow(overOut.y, 2.6), 0.60, accuracy: 0.03)

    // 4. Vivid bright sky frame respects 0.78 peak-channel protection bound (safely below highlight knee)
    let skyColor = SIMD3<Float>(0.15, 0.40, 0.92)
    let skyBuf = makeFrame(Array(repeating: SIMD4(skyColor, 1), count: 64 * 64))
    let skyExp = try ReversalPipeline.automaticExposure(skyBuf, calibration: cal)
    let skyD3 = try ReversalPipeline.process(
      skyColor, calibration: cal, adjustments: .init(exposure: skyExp), stage: .d3)
    let tBlack = Double(ReversalPipeline.blackTransmittance(for: cal))
    let denom = max(1e-6, 1.0 - tBlack)
    let skyPeakUnclamped = (pow(10.0, -Double(cal.gammaView) * Double(min(skyD3.x, min(skyD3.y, skyD3.z)))) - tBlack) / denom
    XCTAssertLessThanOrEqual(skyPeakUnclamped, 0.80)

    // 5. Idempotency: re-running with the resulting exposure yields the exact same value
    let repeatedExp = try ReversalPipeline.automaticExposure(
      underBuf, calibration: cal, adjustments: .init(exposure: underExp))
    XCTAssertEqual(repeatedExp, underExp, accuracy: 1e-5)

    // 6. Non-unit contrast (1.3) scales the required density offset consistently
    let contrastAdj = ReversalFrameAdjustments(contrast: 1.3)
    let contrastExp = try ReversalPipeline.automaticExposure(underBuf, calibration: cal, adjustments: contrastAdj)
    let contrastOut = try ReversalPipeline.process(
      SIMD3(0.05, 0.05, 0.05), calibration: cal,
      adjustments: .init(exposure: contrastExp, contrast: 1.3), stage: .final)
    XCTAssertEqual(pow(contrastOut.y, 2.6), 0.60, accuracy: 0.03)
  }
}
