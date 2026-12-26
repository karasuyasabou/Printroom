import AppKit
import ImageIO
import PrintroomCore
import SwiftUI
import UniformTypeIdentifiers

extension EditorModel {
  func requestReversalAutoWhite() {
    guard canOpenReversalAutoWhite else { return }
    stopTimingKey()
    endAdjustment()
    cancelNeutralPicker()
    if !hasAllReversalFramesCropped {
      showMissingReversalCropDialog = true
      return
    }
    if !hasReversalBorder {
      showMissingFilmBaseDialog = true
      return
    }
    showReversalAutoWhiteConfirmation = true
  }
  func requestReversalAutoWhiteConfirmation() {
    guard canStartReversalAutoWhite else { return }
    showReversalAutoWhiteConfirmation = true
  }
  func cancelReversalAutoWhite() {
    reversalAutoWhiteTask?.cancel()
    reversalAutoWhiteTask = nil
    reversalAutoWhiteGeneration = UUID()
    showMissingReversalCropDialog = false
    showMissingFilmBaseDialog = false
    showReversalAutoWhiteConfirmation = false
    showReversalAutoWhiteDialog = false
    isAnalyzingReversalAutoWhite = false
    reversalAutoWhiteProgress = ""
    reversalAutoWhiteSnapshot = nil
    reversalAutoWhiteResult = nil
    reversalAutoWhiteError = nil
  }
  func startReversalAutoWhite() {
    guard canStartReversalAutoWhite, let folder, let old = project else { return }
    stopTimingKey()
    endAdjustment()
    cancelSampling()
    cancelNeutralPicker()
    reversalAutoWhiteSnapshot = old
    reversalAutoWhiteResult = nil
    reversalAutoWhiteError = nil
    let generation = UUID()
    reversalAutoWhiteGeneration = generation
    showReversalAutoWhiteDialog = true
    isAnalyzingReversalAutoWhite = true
    reversalAutoWhiteProgress = "正在分析…"
    let runner = reversalAutoWhiteRunner
    reversalAutoWhiteTask = Task {
      do {
        let result = try await runner(old, folder) { [weak model = self] text in
          await model?.updateReversalAutoWhiteProgress(text, generation: generation)
        }
        guard !Task.isCancelled, reversalAutoWhiteGeneration == generation else { return }
        reversalAutoWhiteResult = result
      } catch {
        guard !Task.isCancelled, reversalAutoWhiteGeneration == generation else { return }
        reversalAutoWhiteError = error.localizedDescription
      }
      if reversalAutoWhiteGeneration == generation {
        isAnalyzingReversalAutoWhite = false
        reversalAutoWhiteTask = nil
      }
    }
  }
  func updateReversalAutoWhiteProgress(_ text: String, generation: UUID) {
    if reversalAutoWhiteGeneration == generation { reversalAutoWhiteProgress = text }
  }
  func applyReversalAutoWhite() {
    guard !isAnalyzingReversalAutoWhite, let result = reversalAutoWhiteResult,
      let old = reversalAutoWhiteSnapshot, let current = project else { return }
    do {
      guard current.id == old.id, current.filmType == .reversal,
        current.reversalCalibration == old.reversalCalibration else {
        throw PrintroomError.invalid("照片或参数已改变，请重新分析。")
      }
      for stamp in result.sources where try SourceStamp(url: stamp.url) != stamp {
        throw PrintroomError.invalid("源照片已改变，请重新分析。")
      }
      var next = current
      let completedCalibration = !current.reversalCalibration.isCalibrated && result.calibration.isCalibrated
      next.reversalCalibration = result.calibration
      if next.reversalCalibration != current.reversalCalibration {
        registerUndo(old: current, name: "白色对齐")
        project = next
        if completedCalibration { stage = .final }
        dirty = true
        render()
        refreshThumbnails()
        scheduleSave(immediate: true)
      }
      cancelReversalAutoWhite()
    } catch {
      reversalAutoWhiteError = error.localizedDescription
      reversalAutoWhiteResult = nil
    }
  }
  func requestReversalAutoExposure() {
    guard canOpenReversalAutoExposure else { return }
    stopTimingKey()
    endAdjustment()
    cancelNeutralPicker()
    if !hasAllReversalFramesCropped {
      showMissingReversalCropDialog = true
      return
    }
    if !hasFilmBase {
      showMissingReversalCalibrationDialog = true
      return
    }
    showReversalAutoExposureConfirmation = true
  }
  func cancelReversalAutoExposure() {
    reversalAutoExposureTask?.cancel()
    reversalAutoExposureTask = nil
    reversalAutoExposureGeneration = UUID()
    showMissingReversalCalibrationDialog = false
    showReversalAutoExposureConfirmation = false
    showReversalAutoExposureDialog = false
    isAnalyzingReversalAutoExposure = false
    reversalAutoExposureProgress = ""
    reversalAutoExposureSnapshot = nil
    reversalAutoExposureResult = nil
    reversalAutoExposureError = nil
  }
  func startReversalAutoExposure() {
    guard canStartReversalAutoExposure, let folder, let old = project else { return }
    stopTimingKey()
    endAdjustment()
    cancelSampling()
    cancelNeutralPicker()
    reversalAutoExposureSnapshot = old
    reversalAutoExposureResult = nil
    reversalAutoExposureError = nil
    let generation = UUID()
    reversalAutoExposureGeneration = generation
    showReversalAutoExposureDialog = true
    isAnalyzingReversalAutoExposure = true
    reversalAutoExposureProgress = "正在分析…"
    let runner = reversalAutoExposureRunner
    reversalAutoExposureTask = Task {
      do {
        let result = try await runner(old, folder) { [weak model = self] text in
          await model?.updateReversalAutoExposureProgress(text, generation: generation)
        }
        guard !Task.isCancelled, reversalAutoExposureGeneration == generation else { return }
        reversalAutoExposureResult = result
      } catch {
        guard !Task.isCancelled, reversalAutoExposureGeneration == generation else { return }
        reversalAutoExposureError = error.localizedDescription
      }
      if reversalAutoExposureGeneration == generation {
        isAnalyzingReversalAutoExposure = false
        reversalAutoExposureTask = nil
      }
    }
  }
  func updateReversalAutoExposureProgress(_ text: String, generation: UUID) {
    if reversalAutoExposureGeneration == generation { reversalAutoExposureProgress = text }
  }
  func applyReversalAutoExposure(preserveEdited: Bool) {
    guard !isAnalyzingReversalAutoExposure, let result = reversalAutoExposureResult,
      let old = reversalAutoExposureSnapshot, let current = project else { return }
    do {
      guard current.id == old.id, current.filmType == .reversal,
        current.reversalCalibration == old.reversalCalibration,
        current.frames == old.frames else {
        throw PrintroomError.invalid("照片或参数已改变，请重新分析。")
      }
      for stamp in result.sources where try SourceStamp(url: stamp.url) != stamp {
        throw PrintroomError.invalid("源照片已改变，请重新分析。")
      }
      var next = current
      var targets = Set<UUID>()
      for index in next.frames.indices where !next.frames[index].isMissing && !next.frames[index].isExcluded {
        if preserveEdited && next.frames[index].reversalAdjustments != ReversalFrameAdjustments() {
          continue
        }
        guard let exposure = result.exposures[next.frames[index].id],
          ReversalFrameAdjustments.exposureRange.contains(exposure) else {
          throw PrintroomError.invalid("自动曝光结果不完整，请重新分析。")
        }
        next.frames[index].reversalAdjustments.exposure = exposure
        targets.insert(next.frames[index].id)
      }
      if next.frames != current.frames {
        registerUndo(old: current, name: "整卷自动曝光")
        project = next
        dirty = true
        render()
        refreshThumbnails(affectedIDs: targets)
        scheduleSave(immediate: true)
      }
      cancelReversalAutoExposure()
    } catch {
      reversalAutoExposureError = error.localizedDescription
      reversalAutoExposureResult = nil
    }
  }
  func sampleDisplayedWhitePoint(_ rect: PixelRect) {
    guard hasImage, let geometry = displayGeometry else { return }
    whitePointSampling = false
    let corners = [
      geometry.sourcePoint(outputX: Double(rect.x), outputY: Double(rect.y)),
      geometry.sourcePoint(outputX: Double(rect.x + rect.width), outputY: Double(rect.y)),
      geometry.sourcePoint(outputX: Double(rect.x), outputY: Double(rect.y + rect.height)),
      geometry.sourcePoint(outputX: Double(rect.x + rect.width), outputY: Double(rect.y + rect.height)),
    ]
    let minX = max(0, min(sourceWidth - 1, Int(floor(corners.map(\.x).min()!))))
    let minY = max(0, min(sourceHeight - 1, Int(floor(corners.map(\.y).min()!))))
    let maxX = max(0, min(sourceWidth, Int(ceil(corners.map(\.x).max()!))))
    let maxY = max(0, min(sourceHeight, Int(ceil(corners.map(\.y).max()!))))
    guard maxX > minX, maxY > minY else { return }
    sampleWhitePoint(PixelRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
  }
  func sampleWhitePoint(_ rect: PixelRect) {
    guard let folder, let frame = activeFrame, let project, project.filmType == .reversal else { return }
    let existing = project.reversalCalibration
    cancelSampling()
    let revision = sampleRevision
    let cmos = existing.cmosMatrix
    let rollID = project.id
    whitePointSampling = false
    cancelPreviewWarmup()
    sampleTask = Task {
      do {
        let result = try await imageService.sampleReversalWhitePoint(
          folder.appendingPathComponent(frame.filename), rect: rect, existing: existing)
        guard !Task.isCancelled, revision == sampleRevision, let current = self.project,
          current.id == rollID, current.filmType == .reversal else { return }
        guard current.reversalCalibration.cmosMatrix == cmos else { return }
        commitReversalCalibration(result, name: "白色校准")
      } catch {
        if !Task.isCancelled && revision == sampleRevision {
          errorMessage = error.localizedDescription
        }
      }
    }
  }
  func reversalCalibrationSource(_ roll: RollProject) throws -> URL {
    guard let folder,
      let source = roll.frames.first(where: { $0.id == roll.reversalCalibration.sourceFrameID }),
      !source.isMissing else {
      throw PrintroomError.invalid("无法读取片基采样来源。")
    }
    let url = folder.appendingPathComponent(source.filename)
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw PrintroomError.invalid("无法读取片基采样来源。")
    }
    return url
  }

  func commitReversalCalibration(_ calibration: ReversalCalibration, name: String) {
    guard let old = project, var next = project, old.reversalCalibration != calibration else { return }
    let completedCalibration = !old.reversalCalibration.isCalibrated && calibration.isCalibrated
    next.reversalCalibration = calibration
    registerUndo(old: old, name: name)
    project = next
    if completedCalibration { stage = .final }
    dirty = true
    render()
    refreshThumbnails()
    scheduleSave(immediate: true)
  }
}
