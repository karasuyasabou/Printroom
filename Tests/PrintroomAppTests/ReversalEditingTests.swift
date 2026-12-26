import Foundation
import PrintroomCore
import Testing
@testable import PrintroomApp

@Suite(.serialized) @MainActor
struct ReversalEditingTests {
  private func makeRoll() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("printroom-rev-ui-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try TIFFCodec.write(url: dir.appendingPathComponent("01.tiff"), width: 32, height: 24, profile: nil) { rows in
      Array(repeating: UInt16(12000), count: rows.count * 32 * 3)
    }
    try TIFFCodec.write(url: dir.appendingPathComponent("02.tiff"), width: 32, height: 24, profile: nil) { rows in
      Array(repeating: UInt16(15000), count: rows.count * 32 * 3)
    }
    return dir
  }

  @Test func filmTypeSwitchAndUndoRestore() async throws {
    let dir = try makeRoll()
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = EditorModel(previewWarmupEnabled: false)
    model.open(dir)
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while model.isImporting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(model.project != nil)
    #expect(model.filmType == .negative)
    #expect(!model.isReversal)
    #expect(model.canAdjustSprocketWhitening == false)

    model.commitSwitchFilmType(to: .reversal)
    #expect(model.isReversal)
    #expect(model.project?.algorithmVersion == reversalAlgorithmVersion)
    #expect(!model.canOpenRollTiming)
    #expect(!model.canAdjustSprocketWhitening)

    model.editReversal { $0.exposure = 0.5; $0.red = -0.1; $0.contrast = 1.25 }
    #expect(model.reversalAdjustments.exposure == 0.5)
    #expect(model.reversalAdjustments.contrast == 1.25)

    // Undo adjustment
    model.undo()
    #expect(model.reversalAdjustments == .init())

    // Undo film type switch
    model.undo()
    #expect(model.filmType == .negative)
    #expect(model.project?.algorithmVersion == algorithmVersion)

    // Redo film type switch
    model.redo()
    #expect(model.isReversal)

    // Copy & paste reversal adjustments across frames
    model.editReversal { $0.exposure = 0.35; $0.green = 0.04; $0.contrast = 1.15 }
    model.copyParameters()
    #expect(model.snapshot?.filmType == .reversal)
    model.selectAll()
    model.applyParameters()
    #expect(model.project?.frames[1].reversalAdjustments.exposure == 0.35)
    #expect(model.project?.frames[1].reversalAdjustments.green == 0.04)
    #expect(model.project?.frames[1].reversalAdjustments.contrast == 1.15)
    model.returnHome()
  }

  @Test func reversalHistogramProbeAndPhysicalDensityDomain() throws {
    let buffer = PixelBuffer(width: 4, height: 4, pixels: Array(repeating: SIMD4<Float>(0.1, 0.1, 0.1, 1), count: 16))
    let stats = try HistogramStatistics.compute(buffer, stage: .d3, domainMax: reversalHistogramMaxDensity)
    #expect(stats.domainMax == 4.0)
    #expect(stats.unit.contains("4.0 D"))
    let med = try HistogramProbe.median(buffer, calibration: FilmCalibration(),
      adjustments: FrameAdjustments(), lut: try CubeLUT(size: 2, values: Array(repeating: SIMD4<Float>(0, 0, 0, 1), count: 8)),
      stage: .d3, filmType: .reversal,
      reversalCalibration: ReversalCalibration(), reversalAdjustments: ReversalFrameAdjustments())
    #expect(abs(med.x - 1.0) < 0.01)
  }

  @Test func reversalKeyboardRouting() async throws {
    let dir = try makeRoll()
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = EditorModel(previewWarmupEnabled: false)
    model.open(dir)
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while model.isImporting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    model.commitSwitchFilmType(to: .reversal)
    model.timingMode = .rgb
    model.handleTimingKey("w", step: 10)
    #expect(abs(model.reversalAdjustments.exposure - 0.10) < 0.001)
    model.handleTimingKey("e", step: 5)
    #expect(abs(model.reversalAdjustments.red - 0.05) < 0.001)
    model.handleContrastKey("w", steps: 10)
    #expect(abs(model.reversalAdjustments.contrast - 1.10) < 0.001)
    model.timingMode = .simple
    let beforeTemp = ReversalSimpleAxis.temperature.value(in: model.reversalAdjustments)
    model.handleTimingKey("e", step: 5)
    let afterTemp = ReversalSimpleAxis.temperature.value(in: model.reversalAdjustments)
    #expect(abs((afterTemp - beforeTemp) - 0.05) < 0.005)
    model.returnHome()
  }

  @Test func reversalTwoStepCalibrationGating() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("printroom-rev-gate-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try TIFFCodec.write(url: dir.appendingPathComponent("01.tiff"), width: 40, height: 32, profile: nil) { rows in
      rows.flatMap { _ in
        (0..<40).flatMap { x in
          // Dark unexposed border on left (x < 10), underexposed neutral interior on right
          x < 10 ? [UInt16(150), 120, 180] : [UInt16(3500), 4200, 3800]
        }
      }
    }
    try TIFFCodec.write(url: dir.appendingPathComponent("02.tiff"), width: 40, height: 32, profile: nil) { rows in
      rows.flatMap { _ in
        (0..<40).flatMap { x in
          x < 10 ? [UInt16(150), 120, 180] : [UInt16(30000), 34000, 32000]
        }
      }
    }
    let model = EditorModel(previewWarmupEnabled: false)
    model.open(dir)
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while (model.isImporting || !model.hasImage), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(model.project != nil)
    try #require(model.hasImage)

    model.commitSwitchFilmType(to: .reversal)
    let switchDeadline = ContinuousClock.now.advanced(by: .seconds(5))
    while model.isRendering, ContinuousClock.now < switchDeadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!model.hasFilmBase)
    #expect(!model.canAdjustColors)
    #expect(!model.hasCalibrationOrEdits)
    #expect(model.canSampleWhitePoint)
    #expect(model.canOpenReversalAutoWhite)
    #expect(!model.canStartReversalAutoWhite)

    // Clicking 白色对齐 or 自动曝光 before cropping must open the missing-crop prompt
    model.requestReversalAutoWhite()
    #expect(model.showMissingReversalCropDialog)
    #expect(model.uncroppedReversalFrameCount == 2)
    model.showMissingReversalCropDialog = false
    model.requestReversalAutoExposure()
    #expect(model.showMissingReversalCropDialog)
    model.showMissingReversalCropDialog = false

    // Step 1 only: frame film base border -> still gated, no intermediate rendering
    model.sampleBase(PixelRect(x: 0, y: 0, width: 10, height: 10))
    let step1Deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while (!model.hasReversalBorder || model.isRendering), ContinuousClock.now < step1Deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.hasReversalBorder)
    #expect(!model.hasReversalRollNeutral)
    #expect(!model.hasFilmBase)
    #expect(!model.canAdjustColors)
    #expect(model.hasCalibrationOrEdits)
    #expect(model.canSampleWhitePoint)

    // Crop both frames to the bright interior (x >= 12), excluding the dark border
    let interiorCrop = FrameCrop(aspect: .free, centerX: 0.65, centerY: 0.5, width: 0.7, freeRatio: 28.0 / 32.0)
    for id in [model.project!.frames[0].id, model.project!.frames[1].id] {
      model.select(id)
      let selDeadline = ContinuousClock.now.advanced(by: .seconds(5))
      while (!model.hasImage || model.isLoading), ContinuousClock.now < selDeadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      model.beginCrop()
      model.cropDraft = interiorCrop
      model.commitCrop()
    }
    model.select(model.project!.frames[0].id)
    let backDeadline = ContinuousClock.now.advanced(by: .seconds(5))
    while (!model.hasImage || model.isLoading || model.isRendering), ContinuousClock.now < backDeadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.hasAllReversalFramesCropped)
    #expect(model.canStartReversalAutoWhite)
    #expect(!model.canStartReversalAutoExposure)

    // Calling 自动曝光 before white calibration opens missing-calibration dialog
    model.requestReversalAutoExposure()
    #expect(model.showMissingReversalCalibrationDialog)
    model.showMissingReversalCalibrationDialog = false

    // Roll 白色对齐 updates only roll calibration and unlocks editing without touching per-frame exposures
    let framesBeforeWhite = model.project!.frames
    model.requestReversalAutoWhite()
    #expect(model.showReversalAutoWhiteConfirmation)
    model.showReversalAutoWhiteConfirmation = false
    model.startReversalAutoWhite()
    let whiteDeadline = ContinuousClock.now.advanced(by: .seconds(10))
    while model.isAnalyzingReversalAutoWhite, ContinuousClock.now < whiteDeadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.reversalAutoWhiteError == nil)
    model.applyReversalAutoWhite()
    #expect(model.hasReversalRollNeutral)
    #expect(model.hasFilmBase)
    #expect(model.canAdjustColors)
    #expect(model.stage == .final)
    #expect(model.project!.frames == framesBeforeWhite)
    let autoD = try #require(model.reversalCalibration.neutralDensity)
    // Roll frame 02 has brighter interior (30000,34000,32000)/65535 -> lower density than frame 01
    let expectedL1 = model.reversalCalibration.cmosMatrix.coefficients.apply(SIMD3(30000, 34000, 32000) / 65535)
    let expected = ReversalPipeline.density(fromLinear: expectedL1)
    #expect(abs(autoD.x - expected.x) < 0.02)
    #expect(abs(autoD.y - expected.y) < 0.02)
    #expect(abs(autoD.z - expected.z) < 0.02)

    // Separate roll 自动曝光 adjusts all frames independently (darker frame 01 > brighter frame 02)
    let waitFinalDeadline = ContinuousClock.now.advanced(by: .seconds(5))
    while (!model.hasImage || model.isRendering), ContinuousClock.now < waitFinalDeadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.canStartReversalAutoExposure)
    model.requestReversalAutoExposure()
    #expect(model.showReversalAutoExposureConfirmation)
    model.showReversalAutoExposureConfirmation = false
    model.startReversalAutoExposure()
    let expDeadline = ContinuousClock.now.advanced(by: .seconds(10))
    while model.isAnalyzingReversalAutoExposure, ContinuousClock.now < expDeadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.reversalAutoExposureError == nil)
    model.applyReversalAutoExposure(preserveEdited: false)
    let exp0 = model.project!.frames[0].reversalAdjustments.exposure
    let exp1 = model.project!.frames[1].reversalAdjustments.exposure
    #expect(exp0 > exp1)

    // Single undo restores all frame exposures
    model.undo()
    #expect(model.project!.frames == framesBeforeWhite)

    // Re-running with preserveEdited keeps manually edited frame intact
    model.editReversal { $0.exposure = 0.25 }
    let manualFrame0 = model.project!.frames[0].reversalAdjustments
    let waitDeadline2 = ContinuousClock.now.advanced(by: .seconds(5))
    while (!model.hasImage || model.isRendering), ContinuousClock.now < waitDeadline2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    model.startReversalAutoExposure()
    let expDeadline2 = ContinuousClock.now.advanced(by: .seconds(10))
    while model.isAnalyzingReversalAutoExposure, ContinuousClock.now < expDeadline2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.reversalAutoExposureError == nil)
    model.applyReversalAutoExposure(preserveEdited: true)
    #expect(model.project!.frames[0].reversalAdjustments == manualFrame0)
    #expect(model.project!.frames[1].reversalAdjustments.exposure == exp1)

    // Undo white alignment after verifying rectangular white selection works cleanly
    model.returnHome()
  }
}
