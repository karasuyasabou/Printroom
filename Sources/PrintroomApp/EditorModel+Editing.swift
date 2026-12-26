import AppKit
import ImageIO
import PrintroomCore
import SwiftUI
import UniformTypeIdentifiers

extension EditorModel {
  func requestRollTimingConfirmation() {
    guard canStartRollTiming else { return }
    showRollTimingConfirmation = true
  }
  func beginFilmBaseSelection(continueToRollTiming: Bool = false) {
    showMissingFilmBaseDialog = false
    guard hasImage, !isCropping else { return }
    stopTimingKey()
    endAdjustment()
    sampling = true
    continueRollTimingAfterFilmBase = continueToRollTiming
  }
  func cancelRollTiming() {
    rollTimingTask?.cancel(); rollTimingTask = nil
    rollTimingGeneration = UUID()
    showMissingFilmBaseDialog = false
    showRollTimingConfirmation = false
    showRollTimingDialog = false; isAnalyzingRollTiming = false
    rollTimingSnapshot = nil; rollTimingResult = nil; rollTimingError = nil
  }
  func startRollTiming(autoExposure: Bool = false) {
    guard canStartRollTiming, let folder, let assets else { return }
    stopTimingKey(); endAdjustment()
    guard let old = project else { return }
    cancelSampling()
    neutralPicking = false
    rollTimingAutoExposure = autoExposure
    rollTimingSnapshot = old; rollTimingResult = nil; rollTimingError = nil
    let generation = UUID()
    rollTimingGeneration = generation
    showRollTimingDialog = true; isAnalyzingRollTiming = true
    rollTimingProgress = "正在分析…"
    let runner = rollTimingRunner
    rollTimingTask = Task {
      do {
        let result = try await runner(old, folder, assets, autoExposure) { [weak model = self] text in
          await model?.updateRollTimingProgress(text, generation: generation)
        }
        guard !Task.isCancelled, rollTimingGeneration == generation else { return }
        rollTimingResult = result
      } catch {
        guard !Task.isCancelled, rollTimingGeneration == generation else { return }
        rollTimingError = error.localizedDescription
      }
      isAnalyzingRollTiming = false; rollTimingTask = nil
    }
  }
  func updateRollTimingProgress(_ text: String, generation: UUID) {
    if rollTimingGeneration == generation { rollTimingProgress = text }
  }
  func applyRollTiming(preserveEdited: Bool) {
    guard !isAnalyzingRollTiming, let result = rollTimingResult,
      let old = rollTimingSnapshot, let current = project,
      let lut = old.frames.first?.adjustments.cineonLogLUT else { return }
    do {
      guard current.id == old.id, current.calibration == old.calibration,
        current.frames == old.frames else {
        throw PrintroomError.invalid("照片或参数已改变，请重新分析。")
      }
      for stamp in result.sources where try SourceStamp(url: stamp.url) != stamp {
        throw PrintroomError.invalid("源照片已改变，请重新分析。")
      }
      var next = current
      var targets = Set<UUID>()
      for index in next.frames.indices where !next.frames[index].isMissing {
        let a = next.frames[index].adjustments
        if preserveEdited && (a.timing != TimingParameters() || a.contrast != ContrastParameters()) { continue }
        next.frames[index].adjustments.cineonLogLUT = lut
        var timing = result.timing
        if rollTimingAutoExposure && !next.frames[index].isExcluded {
          guard let master = result.masters[next.frames[index].id], TimingParameters.range.contains(master) else {
            throw PrintroomError.invalid("自动曝光结果不完整，请重新分析。")
          }
          timing.master = master
        }
        next.frames[index].adjustments.timing = timing
        next.frames[index].adjustments.contrast = ContrastParameters()
        targets.insert(next.frames[index].id)
      }
      if next.frames != current.frames {
        registerUndo(old: current, name: "整卷自动调色")
        project = next; dirty = true
        render(); refreshThumbnails(affectedIDs: targets); scheduleSave(immediate: true)
      }
      cancelRollTiming()
    } catch { rollTimingError = error.localizedDescription; rollTimingResult = nil }
  }
  func sampleDisplayedBase(_ rect: PixelRect) {
    guard hasImage else { return }
    do { sampleBase(try orientation.inverseRect(rect, sourceWidth: sourceWidth, sourceHeight: sourceHeight)) }
    catch { errorMessage = error.localizedDescription }
  }
  func toggleNeutralPicker() {
    if neutralPicking || isNeutralSampling { cancelNeutralPicker(); return }
    guard canPickNeutral else { return }
    stopTimingKey()
    if whitePointSampling { whitePointSampling = false }
    cancelReversalAutoWhite()
    cancelReversalAutoExposure()
    neutralPicking = true
  }
  func cancelNeutralPicker() {
    neutralTask?.cancel()
    neutralTask = nil
    neutralRevision += 1
    neutralPicking = false
    isNeutralSampling = false
  }
  func pickNeutralDisplayed(x: Int, y: Int) {
    guard neutralPicking, canPickNeutral, let geometry = displayGeometry,
      let frame = activeFrame, let project, let folder, let assets,
      x >= 0, y >= 0, x < geometry.outputWidth, y < geometry.outputHeight else { return }
    let point = geometry.sourcePoint(outputX: Double(x) + 0.5, outputY: Double(y) + 0.5)
    let sx = max(0, min(sourceWidth - 1, Int(floor(point.x))))
    let sy = max(0, min(sourceHeight - 1, Int(floor(point.y))))
    neutralPicking = false
    isNeutralSampling = true
    let token = neutralRevision, revision = renderRevision, loadID = loadRevision
    let stamp = previewSourceStamp
    let width = sourceWidth, height = sourceHeight, expectedStage = stage
    let url = folder.appendingPathComponent(frame.filename)
    let solve = neutralSolver
    let runReversal = project.filmType == .reversal
    func contextIsCurrent() -> Bool {
      token == neutralRevision && revision == renderRevision && loadID == loadRevision
        && self.folder == folder && activeFrame == frame && self.project?.id == project.id
        && self.project?.filmType == project.filmType
        && self.project?.calibration == project.calibration
        && self.project?.reversalCalibration == project.reversalCalibration
        && sourceWidth == width && sourceHeight == height && stage == expectedStage
        && !sampling && !isCropping && previewSourceStamp == stamp
        && self.assets?.profile == assets.profile && self.assets?.lut.size == assets.lut.size
        && self.assets?.lut.values == assets.lut.values
    }
    neutralTask = Task {
      defer {
        if token == neutralRevision { isNeutralSampling = false; neutralTask = nil }
      }
      do {
        try Task.checkCancellation()
        guard contextIsCurrent() else { return }
        guard try SourceStamp(url: url) == stamp else {
          throw PrintroomError.invalid("源图像已改变，请重新打开照片后取样")
        }
        let samples = try await imageService.neutralSample(url, sourceX: sx, sourceY: sy)
        try Task.checkCancellation()
        guard try SourceStamp(url: url) == stamp else {
          throw PrintroomError.invalid("取样期间源图像已改变，请重新打开照片")
        }
        guard contextIsCurrent() else { return }
        if runReversal {
          let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try ReversalPipeline.solveFrameNeutral(samples,
              calibration: project.reversalCalibration,
              adjustments: frame.reversalAdjustments, p3Profile: assets.profile)
          }
          let result: ReversalFrameAdjustments
          do {
            result = try await withTaskCancellationHandler {
              try await worker.value
            } onCancel: { worker.cancel() }
          } catch { return }
          try Task.checkCancellation()
          guard contextIsCurrent() else { return }
          guard try SourceStamp(url: url) == stamp else {
            throw PrintroomError.invalid("标定期间源图像已改变，请重新打开照片")
          }
          editReversal(actionName: "标定 Final 中性点") { $0 = result }
          return
        }
        let worker = Task.detached(priority: .userInitiated) {
          try Task.checkCancellation()
          return try solve(samples, project.calibration, frame.adjustments, assets.lut(for: frame.adjustments.cineonLogLUT), assets.profile)
        }
        let result: FrameAdjustments
        do {
          result = try await withTaskCancellationHandler {
            try await worker.value
          } onCancel: { worker.cancel() }
        } catch {
          // An unsuccessful neutral fit is a no-op, not a reload-photo alert.
          return
        }
        try Task.checkCancellation()
        guard contextIsCurrent() else { return }
        guard try SourceStamp(url: url) == stamp else {
          throw PrintroomError.invalid("标定期间源图像已改变，请重新打开照片")
        }
        // edit() is the same atomic frame transaction used by manual controls.
        edit(actionName: "标定 Final 中性点") { $0 = result }
      } catch {
        if !Task.isCancelled, contextIsCurrent() { errorMessage = error.localizedDescription }
      }
    }
  }
  var sprocketWhitening: SprocketWhiteningSettings { project?.sprocketWhitening ?? .init() }
  var canAdjustSprocketWhitening: Bool {
    guard let project, !isReversal else { return false }
    return project.calibration.isCalibrated
      && project.frames.contains { !$0.isMissing && $0.crop != nil }
      && !isLoading && !isCropping && !isAutoCropping && !isExporting && !sampling
  }
  var effectiveSprocketWhitening: SprocketWhiteningSettings {
    guard !isReversal, hasFilmBase, !sampling, !isCropping else { return .init() }
    return sprocketWhitening
  }
  func setSprocketWhitening(_ settings: SprocketWhiteningSettings) {
    guard var next = project, settings != next.sprocketWhitening else { return }
    guard !settings.enabled || canAdjustSprocketWhitening else { return }
    do { try settings.validate() } catch { errorMessage = error.localizedDescription; return }
    let old = next
    next.sprocketWhitening = settings
    if gestureBefore == nil { registerUndo(old: old, name: "齿孔置白") }
    project = next
    dirty = true
    render()
    scheduleSave(immediate: gestureBefore == nil)
    if gestureBefore == nil { refreshThumbnails() }
  }
  func beginAdjustment() {
    cancelPreviewWarmup()
    if gestureBefore == nil { gestureBefore = project }
  }
  func endAdjustment() {
    if let old = gestureBefore, let current = project,
      old.frames != current.frames || old.sprocketWhitening != current.sprocketWhitening {
      let name = old.sprocketWhitening != current.sprocketWhitening ? "齿孔置白" : "调整参数"
      registerUndo(old: old, name: name)
      refreshThumbnails(changedFrom: old, to: current)
    }
    gestureBefore = nil
    scheduleSave(immediate: true)
    schedulePreviewWarmup()
  }
  func editReversal(actionName: String = "调整参数", _ mutate: (inout ReversalFrameAdjustments) -> Void) {
    guard var next = project, next.filmType == .reversal,
      let index = next.frames.firstIndex(where: { $0.id == selection.activeFrameID })
    else { return }
    let old = next
    mutate(&next.frames[index].reversalAdjustments)
    do { try ReversalPipeline.validate(next.frames[index].reversalAdjustments) } catch {
      errorMessage = error.localizedDescription
      return
    }
    guard next.frames[index].reversalAdjustments != old.frames[index].reversalAdjustments else { return }
    if gestureBefore == nil { registerUndo(old: old, name: actionName) }
    project = next
    dirty = true
    render()
    scheduleSave()
    if gestureBefore == nil { refreshThumbnails(affectedIDs: [next.frames[index].id]) }
  }
  func edit(actionName: String = "调整参数", _ mutate: (inout FrameAdjustments) -> Void) {
    guard var next = project,
      let index = next.frames.firstIndex(where: { $0.id == selection.activeFrameID })
    else { return }
    let old = next
    mutate(&next.frames[index].adjustments)
    do { try Pipeline.validate(next.frames[index].adjustments) } catch {
      errorMessage = error.localizedDescription
      return
    }
    guard next.frames[index].adjustments != old.frames[index].adjustments else { return }
    if gestureBefore == nil { registerUndo(old: old, name: actionName) }
    project = next
    dirty = true
    render()
    scheduleSave()
    if gestureBefore == nil { refreshThumbnails(affectedIDs: [next.frames[index].id]) }
  }
  func registerUndo(old: RollProject, name: String) {
    let grouping = !undoManager.isUndoing && !undoManager.isRedoing
    if grouping { undoManager.beginUndoGrouping() }
    undoManager.registerUndo(withTarget: self) { target in target.restore(old, name: name) }
    undoManager.setActionName(name)
    if grouping { undoManager.endUndoGrouping() }
    undoRevision += 1
  }
  func restore(_ value: RollProject, name: String) {
    guard let old = project else { return }
    cancelRollTiming()
    cancelReversalAutoWhite()
    cancelReversalAutoExposure()
    cancelAutoCrop()
    resetAutoCropReview()
    registerUndo(old: old, name: name)
    cancelSampling()
    sampling = false
    isCropping = false
    cropDraft = nil
    let oldFrame = old.frames.first(where: { $0.id == selection.activeFrameID })
    let newFrame = value.frames.first(where: { $0.id == selection.activeFrameID })
    if oldFrame?.orientation != newFrame?.orientation || oldFrame?.crop != newFrame?.crop {
      previewImage = nil
      cropViewportToken += 1
    }
    var restored = value
    restored.name = old.name
    restored.exportSettings = old.exportSettings
    let filmTypeChanged = old.filmType != value.filmType
    project = restored
    if filmTypeChanged {
      snapshot = nil
      presentationCache.clear()
      stage = .final
    }
    let available = value.frames.filter { !$0.isMissing }.map(\.id)
    if let id = selection.activeFrameID, !available.contains(id) {
      selection = SelectionState()
      if let first = available.first { selection.click(first, ordered: available) }
    }
    selection.selectedFrameIDs.formIntersection(Set(available))
    self.project?.lastActiveFrameID = selection.activeFrameID
    dirty = true
    if old.frames.map({ $0.filename }) != value.frames.map({ $0.filename }) { loadActive() }
    else { render() }
    if filmTypeChanged { refreshThumbnails() }
    else { refreshThumbnails(changedFrom: old, to: value) }
    scheduleSave(immediate: true)
    undoRevision += 1
  }
  func undo() {
    stopTimingKey()
    if isCropping { cancelCrop(); return }
    undoManager.undo()
    undoRevision += 1
  }
  func redo() {
    stopTimingKey()
    if isCropping { cancelCrop(); return }
    undoManager.redo()
    undoRevision += 1
  }
  func resetAdjustments() {
    if isReversal { editReversal { $0 = .init() } }
    else { edit { $0 = .init() } }
  }
  func beginSync() {
    guard canSync else { return }
    stopTimingKey()
    syncTiming = false
    syncContrast = false
    syncLUT = false
    syncCrop = false
    showSync = true
  }
  @discardableResult
  func syncCurrentSettings() -> Bool {
    let syncTrace = PerformanceTrace.begin(); defer { PerformanceTrace.end("sync.command_inclusive", syncTrace) }
    guard canSync, hasSyncSelection, let source = activeFrame,
      let old = project, let folder else { return false }
    let targets = syncTargetIDs
    let urls = old.frames.filter { targets.contains($0.id) || $0.id == source.id }
      .map { folder.appendingPathComponent($0.filename) }
    if syncCrop, prepareGeometryIfNeeded(urls, then: { _ = self.syncCurrentSettings() }) { return false }
    do {
      let next = try BatchEditTransaction.synchronize(project: old, source: source,
        targets: targets, folder: folder,
        options: .init(timing: syncTiming, contrast: syncContrast, lut: syncLUT, crop: syncCrop),
        metadata: geometryMetadata)
      guard next.frames != old.frames else {
        showSync = false
        return true
      }
      registerUndo(old: old, name: "同步到其余 \(targets.count) 张")
      project = next
      dirty = true
      PerformanceTrace.end("sync.transaction", syncTrace)
      refreshThumbnails(affectedIDs: targets)
      scheduleSave(immediate: true)
      showSync = false
      return true
    } catch {
      errorMessage = error.localizedDescription
      showSync = false
      return false
    }
  }
  func copyParameters() {
    guard let activeFrame, let project else { return }
    snapshot = ParameterSnapshot(frame: activeFrame, filmType: project.filmType)
  }
  func applyParameters() {
    guard let snapshot, let project, !selection.selectedFrameIDs.isEmpty, let folder else { return }
    do {
      let targets = selection.selectedFrameIDs
      let next = try BatchEditTransaction.applying(snapshot, to: project,
        targets: targets, folder: folder)
      guard next.frames != project.frames else {
        return
      }
      registerUndo(old: project, name: "应用到 \(targets.count) 张")
      self.project = next
      dirty = true
      render()
      refreshThumbnails(affectedIDs: targets)
      scheduleSave(immediate: true)
    } catch { errorMessage = error.localizedDescription }
  }
  var cmosMatrix: MatrixPreset {
    isReversal ? reversalCalibration.cmosMatrix : (project?.calibration.cmosMatrix ?? .identity)
  }
  func matrixOptions(_ kind: MatrixKind) -> [MatrixPreset] {
    var result = kind.builtIns + matrixLibrary.filter { $0.kind == kind }.map(\.preset)
    let selected = kind == .cmos ? cmosMatrix : matrix
    if !result.contains(selected) { result.append(selected) }
    return result
  }
  func isMatrixSnapshot(_ value: MatrixPreset, kind: MatrixKind) -> Bool {
    !value.isBuiltIn && !matrixLibrary.contains { $0.kind == kind && $0.preset == value }
  }
  func reloadMatrixLibrary() {
    do { matrixLibrary = try matrixStore.load(); matrixLibraryError = nil }
    catch { matrixLibraryError = error.localizedDescription }
  }
  func saveMatrix(_ preset: MatrixPreset, kind: MatrixKind, apply: Bool) throws {
    guard matrixLibraryError == nil, !preset.isBuiltIn else {
      throw PrintroomError.invalid("内置矩阵不可编辑；矩阵库读取失败时请先重新载入。")
    }
    if let previous = matrixLibrary.first(where: { $0.preset.id == preset.id }), previous.kind != kind {
      throw PrintroomError.invalid("不能改变矩阵的类型。")
    }
    var next = matrixLibrary.filter { $0.preset.id != preset.id }
    next.append(MatrixLibraryEntry(kind: kind, preset: preset))
    try matrixStore.save(next, replacing: matrixLibrary)
    matrixLibrary = next
    if apply { setMatrixPreset(preset, kind: kind) }
  }
  func deleteMatrix(_ preset: MatrixPreset) throws {
    guard matrixLibraryError == nil, !preset.isBuiltIn else {
      throw PrintroomError.invalid("内置矩阵不可删除；矩阵库读取失败时请先重新载入。")
    }
    let next = matrixLibrary.filter { $0.preset.id != preset.id }
    try matrixStore.save(next, replacing: matrixLibrary)
    matrixLibrary = next
    // The current roll, other rolls and undo snapshots retain their coefficients.
  }
  func setMatrixPreset(_ preset: MatrixPreset, kind: MatrixKind) {
    guard let current = project, !preset.isBuiltIn || kind.builtIns.contains(preset) else { return }
    if current.filmType == .reversal {
      guard kind == .cmos else { return }
      var target = pendingReversalMatrixCalibration ?? current.reversalCalibration
      guard target.cmosMatrix != preset else { return }
      target.cmosMatrix = preset
      stopTimingKey()
      cancelSampling()
      do {
        guard target.hasBorder else {
          target.sampledCMOSMatrix = preset
          commitReversalCalibration(target, name: "切换CMOS 矩阵")
          return
        }
        guard let rect = target.selection, let sourceID = target.sourceFrameID else {
          throw PrintroomError.invalid("片基采样记录不完整。")
        }
        let sourceURL = try reversalCalibrationSource(current)
        let requested = target
        let revision = sampleRevision
        pendingReversalMatrixCalibration = requested
        sampleTask = Task {
          do {
            let resampled = try await imageService.sampleReversalBorder(
              sourceURL, rect: rect, frameID: sourceID, cmosMatrix: requested.cmosMatrix, existing: nil)
            guard !Task.isCancelled, revision == sampleRevision,
              let latest = self.project, latest.id == current.id,
              latest.reversalCalibration == current.reversalCalibration else { return }
            _ = try reversalCalibrationSource(latest)
            guard resampled.sourceWidth == requested.sourceWidth,
              resampled.sourceHeight == requested.sourceHeight else {
              throw PrintroomError.invalid("片基采样来源的尺寸与选区记录不匹配。")
            }
            let updated: ReversalCalibration
            if requested.hasRollNeutral {
              var combined = resampled
              combined.neutralDensity = requested.neutralDensity
              updated = try ReversalPipeline.recalibrate(
                combined, rollOffsetD: requested.rollOffsetD, gammaView: requested.gammaView)
            } else {
              var partial = resampled
              partial.gammaView = requested.gammaView
              updated = partial
            }
            pendingReversalMatrixCalibration = nil
            commitReversalCalibration(updated, name: "切换矩阵并对齐片基")
          } catch {
            guard !Task.isCancelled, revision == sampleRevision else { return }
            pendingReversalMatrixCalibration = nil
            errorMessage = error.localizedDescription
          }
        }
      } catch {
        errorMessage = error.localizedDescription
      }
      return
    }
    var target = pendingMatrixCalibration ?? current.calibration
    if kind == .cmos {
      guard target.cmosMatrix != preset else { return }
      target.cmosMatrix = preset
    } else {
      guard target.matrix != preset else { return }
      target.matrix = preset
    }
    stopTimingKey()
    cancelSampling()
    guard target != current.calibration else { return }
    do {
      guard target.isCalibrated else {
        commitMatrixCalibration(target, name: "切换\(kind.label)")
        return
      }
      // Older projects can retain a base sampled under a different CMOS matrix.
      // Re-read that selection as well before promising alignment under the current one.
      if target.cmosMatrix == target.sampledCMOSMatrix {
        target = try Pipeline.recalibrate(target, matrix: target.matrix)
        commitMatrixCalibration(target, name: "切换\(kind.label)并对齐片基")
        return
      }
      guard let rect = target.selection, let sourceID = target.sourceFrameID else {
        throw PrintroomError.invalid("片基采样记录不完整。")
      }
      let sourceURL = try calibrationSource(current)
      let requested = target
      let revision = sampleRevision
      pendingMatrixCalibration = requested
      sampleTask = Task {
        do {
          let result = try await imageService.sample(sourceURL, rect: rect,
            matrix: requested.matrix, frameID: sourceID, cmosMatrix: requested.cmosMatrix)
          guard !Task.isCancelled, revision == sampleRevision,
            let latest = self.project, latest.id == current.id,
            latest.calibration == current.calibration else { return }
          _ = try calibrationSource(latest)
          guard result.sourceWidth == requested.sourceWidth,
            result.sourceHeight == requested.sourceHeight else {
            throw PrintroomError.invalid("片基采样来源的尺寸与选区记录不匹配。")
          }
          pendingMatrixCalibration = nil
          commitMatrixCalibration(result, name: "切换矩阵并对齐片基")
        } catch {
          guard !Task.isCancelled, revision == sampleRevision else { return }
          pendingMatrixCalibration = nil
          errorMessage = error.localizedDescription
        }
      }
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func calibrationSource(_ roll: RollProject) throws -> URL {
    guard let folder,
      let source = roll.frames.first(where: { $0.id == roll.calibration.sourceFrameID }),
      !source.isMissing else {
      throw PrintroomError.invalid("无法读取片基采样来源。")
    }
    let url = folder.appendingPathComponent(source.filename)
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw PrintroomError.invalid("无法读取片基采样来源。")
    }
    return url
  }

  func commitMatrixCalibration(_ calibration: FilmCalibration, name: String) {
    guard let old = project, var next = project, old.calibration != calibration else { return }
    next.calibration = calibration
    registerUndo(old: old, name: name)
    project = next
    dirty = true
    render()
    refreshThumbnails()
    scheduleSave(immediate: true)
  }
  func cancelSampling() {
    continueRollTimingAfterFilmBase = false
    pendingMatrixCalibration = nil
    pendingReversalMatrixCalibration = nil
    whitePointSampling = false
    cancelNeutralPicker()
    cancelReversalAutoWhite()
    cancelReversalAutoExposure()
    sampleTask?.cancel()
    sampleRevision += 1
  }
  func sampleBase(_ rect: PixelRect) {
    guard let folder, let frame = activeFrame, let project else { return }
    if project.filmType == .reversal {
      let existing = project.reversalCalibration
      let continueToAutoWhite = continueRollTimingAfterFilmBase
      cancelSampling()
      let revision = sampleRevision
      let id = frame.id
      let cmos = existing.cmosMatrix
      let rollID = project.id
      sampling = false
      cancelPreviewWarmup()
      sampleTask = Task {
        do {
          let result = try await imageService.sampleReversalBorder(
            folder.appendingPathComponent(frame.filename), rect: rect, frameID: id,
            cmosMatrix: cmos, existing: existing)
          guard !Task.isCancelled, revision == sampleRevision, var next = self.project,
            next.id == rollID, next.filmType == .reversal else { return }
          guard next.reversalCalibration.cmosMatrix == cmos else { return }
          let completedCalibration = !next.reversalCalibration.isCalibrated && result.isCalibrated
          next.reversalCalibration = result
          if let old = self.project { registerUndo(old: old, name: "片基校准") }
          self.project = next
          if completedCalibration { stage = .final }
          dirty = true
          render()
          refreshThumbnails()
          scheduleSave(immediate: true)
          if continueToAutoWhite && errorMessage == nil { requestReversalAutoWhiteConfirmation() }
        } catch {
          if !Task.isCancelled && revision == sampleRevision {
            errorMessage = error.localizedDescription
          }
        }
      }
      return
    }
    let continueToRollTiming = continueRollTimingAfterFilmBase
    cancelSampling()
    let revision = sampleRevision
    let id = frame.id
    let matrix = project.calibration.matrix
    let cmos = project.calibration.cmosMatrix
    let rollID = project.id
    sampling = false
    cancelPreviewWarmup()
    sampleTask = Task {
      do {
        let result = try await imageService.sample(
          folder.appendingPathComponent(frame.filename), rect: rect, matrix: matrix, frameID: id, cmosMatrix: cmos)
        guard !Task.isCancelled, revision == sampleRevision, var next = self.project, next.id == rollID else { return }
        guard next.calibration.matrix == matrix, next.calibration.cmosMatrix == cmos else { return }
        let firstCalibration = !next.calibration.isCalibrated
        next.calibration = result
        next.calibrationNeedsReview = false
        if let old = self.project { registerUndo(old: old, name: "片基校准") }
        self.project = next
        if firstCalibration { stage = .final }
        dirty = true
        render()
        refreshThumbnails()
        scheduleSave(immediate: true)
        if continueToRollTiming && errorMessage == nil { requestRollTimingConfirmation() }
      } catch {
        if !Task.isCancelled && revision == sampleRevision {
          errorMessage = error.localizedDescription
        }
      }
    }
  }
}
