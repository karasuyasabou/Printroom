import AppKit
import ImageIO
import PrintroomCore
import SwiftUI
import UniformTypeIdentifiers

extension EditorModel {
  func changeOrientation(_ operation: OrientationOperation) {
    guard !isCropping else { return }
    guard var next = project, let index = next.frames.firstIndex(where: { $0.id == selection.activeFrameID }) else { return }
    let old = next
    next.frames[index].orientation = next.frames[index].orientation.applying(operation)
    do {
      if next.frames[index].crop?.geometryVersion == 1 {
        next.frames[index].crop = try next.frames[index].crop?.sourceCoordinates(
          sourceWidth: sourceWidth, sourceHeight: sourceHeight,
          orientation: old.frames[index].orientation)
      }
    } catch { errorMessage = error.localizedDescription; return }
    guard next.frames != old.frames else { return }
    registerUndo(old: old, name: "调整方向")
    cancelSampling()
    previewImage = nil
    project = next
    dirty = true
    render()
    refreshThumbnails(affectedIDs: [next.frames[index].id])
    scheduleSave(immediate: true)
  }
  var canToggleExclusion: Bool {
    project != nil && !isLoading && !isExporting && !isCropping
      && !isAutoCropping && !showRollTimingDialog && !showRollTimingConfirmation
  }

  func exclusionTargets(for frameID: UUID? = nil) -> Set<UUID> {
    if let frameID, !selection.selectedFrameIDs.contains(frameID) { return [frameID] }
    return selection.selectedFrameIDs
  }

  func exclusionActionTitle(for frameID: UUID? = nil) -> String {
    let targets = exclusionTargets(for: frameID)
    let frames = project?.frames.filter { targets.contains($0.id) } ?? []
    return !frames.isEmpty && frames.allSatisfy(\.isExcluded) ? "取消排除" : "排除照片"
  }

  func toggleExclusion(for frameID: UUID? = nil) {
    guard canToggleExclusion else { return }
    stopTimingKey()
    endAdjustment()
    guard let old = project else { return }
    let targets = exclusionTargets(for: frameID)
    let frames = old.frames.filter { targets.contains($0.id) }
    guard !frames.isEmpty else { return }
    let excluded = !frames.allSatisfy(\.isExcluded)
    var next = old
    for index in next.frames.indices where targets.contains(next.frames[index].id) {
      next.frames[index].isExcluded = excluded
    }
    registerUndo(old: old, name: excluded ? "排除照片" : "取消排除")
    project = next
    dirty = true
    scheduleSave(immediate: true)
  }

  var canChangeSelectedOrientations: Bool {
    project != nil && !selection.selectedFrameIDs.isEmpty && !isCropping && !isLoading
  }

  func changeSelectedOrientations(_ operation: OrientationOperation) {
    guard canChangeSelectedOrientations, let old = project, let folder else { return }
    stopTimingKey()
    let targets = selection.selectedFrameIDs
    let legacyURLs = old.frames.filter { targets.contains($0.id) && $0.crop?.geometryVersion == 1 }
      .map { folder.appendingPathComponent($0.filename) }
    if prepareGeometryIfNeeded(legacyURLs, then: { self.changeSelectedOrientations(operation) }) { return }
    do {
      guard targets.isSubset(of: Set(old.frames.filter { !$0.isMissing }.map(\.id))) else {
        throw PrintroomError.invalid("所选底片包含不可用照片")
      }
      var next = old
      for index in next.frames.indices where targets.contains(next.frames[index].id) {
        let frame = next.frames[index]
        let url = folder.appendingPathComponent(frame.filename)
        guard FileManager.default.fileExists(atPath: url.path) else {
          throw PrintroomError.invalid("目标文件已丢失：\(frame.filename)")
        }
        if frame.crop?.geometryVersion == 1 {
          let metadata = try geometryMetadata(url)
          next.frames[index].crop = try frame.crop?.sourceCoordinates(
            sourceWidth: metadata.width, sourceHeight: metadata.height, orientation: frame.orientation)
        }
        next.frames[index].orientation = frame.orientation.applying(operation)
      }
      guard next.frames != old.frames else { return }
      registerUndo(old: old, name: "调整\(targets.count)张底片方向")
      cancelSampling()
      previewImage = nil
      project = next
      dirty = true
      render()
      refreshThumbnails(affectedIDs: targets)
      scheduleSave(immediate: true)
    } catch { errorMessage = error.localizedDescription }
  }

  func resetAutoCropReview() {
    reviewOnlyPendingCrops = false
    cropReviewSession = false
  }
  func cancelAutoCrop() {
    autoCropTask?.cancel()
    autoCropTask = nil
    autoCropGeneration = UUID()
    isAutoCropping = false
    autoCropProgressText = ""
  }
  func startAutoCrop(preserveExisting: Bool = true, inwardPercent: Double = 0, aspectRatio: Double = 1.5) {
    guard canStartAutoCrop, let old = project, let folder else { return }
    guard inwardPercent.isFinite, (0...5).contains(inwardPercent) else {
      errorMessage = "向内裁剪百分比必须在 0% 到 5% 之间。"
      return
    }
    if !aspectRatio.isFinite || !(0.1...10).contains(aspectRatio) {
      errorMessage = "画幅比例必须在 1:10 到 10:1 之间。"
      return
    }
    stopTimingKey()
    endAdjustment()
    let frames = old.frames.filter { !$0.isMissing && !$0.isExcluded }
    let targets = Set(frames.filter {
      !preserveExisting || ($0.crop == nil && $0.cropOrigin == nil)
    }.map(\.id))
    guard !targets.isEmpty else {
      autoCropCompletedRun += 1
      return
    }
    let inputs = frames.map { AutoCropInput(id: $0.id, url: folder.appendingPathComponent($0.filename)) }
    let generation = UUID()
    autoCropGeneration = generation
    isAutoCropping = true
    autoCropProgressText = "准备自动裁剪…"
    let customRunner = autoCropRunner
    let runFilmType = old.filmType
    autoCropTask = Task {
      do {
        let results: [AutoCropOutput]
        if let customRunner {
          results = try await customRunner(inputs, targets, aspectRatio) { [weak model = self] text in
            await model?.updateAutoCropProgress(text, generation: generation)
          }
        } else {
          results = try await AutoCropService.run(inputs: inputs, targets: targets, aspectRatio: aspectRatio, filmType: runFilmType) { [weak model = self] text in
            await model?.updateAutoCropProgress(text, generation: generation)
          }
        }
        guard !Task.isCancelled, autoCropGeneration == generation,
          var next = project, next.id == old.id, self.folder == folder else { return }
        guard Set(results.map(\.id)) == targets, results.count == targets.count else {
          throw PrintroomError.invalid("自动裁剪未得到完整结果，原裁剪已保留。")
        }
        // Do not overwrite crop edits made while analysis was running. Unrelated
        // timing, orientation and calibration edits are retained from current state.
        for result in results {
          guard let before = old.frames.first(where: { $0.id == result.id }),
            let index = next.frames.firstIndex(where: { $0.id == result.id }),
            next.frames[index].filename == before.filename,
            next.frames[index].crop == before.crop,
            next.frames[index].cropOrigin == before.cropOrigin,
            next.frames[index].cropNeedsReview == before.cropNeedsReview,
            !next.frames[index].isMissing,
            try SourceStamp(url: result.source.url) == result.source else {
            throw PrintroomError.invalid("照片或裁剪已改变，请重新运行自动裁剪。")
          }
          var crop = result.crop
          crop.width *= 1 - inwardPercent * 0.02
          try crop.validate()
          next.frames[index].crop = crop
          next.frames[index].cropOrigin = .automatic
          next.frames[index].cropNeedsReview = result.needsReview
        }
        guard let current = project else { return }
        if current.frames != next.frames {
          registerUndo(old: current, name: "自动裁剪 \(results.count) 张")
          retainCropPreview()
          project = next
          dirty = true
          cropViewportToken += 1
          render()
          refreshThumbnails(affectedIDs: targets)
          scheduleSave(immediate: true)
        }
        isAutoCropping = false
        autoCropProgressText = ""
        autoCropTask = nil
        autoCropCompletedRun += 1
      } catch {
        guard !Task.isCancelled, autoCropGeneration == generation else { return }
        isAutoCropping = false
        autoCropProgressText = ""
        autoCropTask = nil
        if !(error is CancellationError) { errorMessage = error.localizedDescription }
      }
    }
  }
  func updateAutoCropProgress(_ text: String, generation: UUID) {
    guard autoCropGeneration == generation else { return }
    autoCropProgressText = text
  }
  func reviewAutoCrops() {
    guard !isAutoCropping, let frames = project?.frames.filter({ !$0.isMissing && !$0.isExcluded }), !frames.isEmpty else { return }
    let target = frames.first(where: { $0.cropNeedsReview })
      ?? frames.first(where: { $0.cropOrigin == .automatic }) ?? frames.first!
    guard saveCropBeforeSwitching() else { return }
    cropReviewSession = true
    reviewOnlyPendingCrops = !pendingAutoCropFrameIDs.isEmpty
    // Loading in crop mode creates the correct draft for this frame and keeps the
    // review controls usable when the currently displayed frame is still loading.
    retainCropPreview()
    selection.click(target.id, ordered: frames.map(\.id))
    project?.lastActiveFrameID = target.id
    dirty = true
    scheduleSave()
    loadActive(preservingCropMode: true)
  }
  func performCropPrimaryAction() {
    if activeFrame?.isExcluded != true && cropReviewAvailable && !pendingAutoCropFrameIDs.isEmpty {
      confirmCropAndAdvance()
    } else {
      commitCrop()
    }
  }

  func confirmCropAndAdvance() {
    guard canEditCrop, let id = selection.activeFrameID,
      let frames = project?.frames.filter({ !$0.isMissing && !$0.isExcluded }),
      let index = frames.firstIndex(where: { $0.id == id }),
      saveCropBeforeSwitching(confirm: true) else { return }
    let remaining = project?.frames.filter { !$0.isMissing && !$0.isExcluded && (!reviewOnlyPendingCrops || $0.cropNeedsReview) } ?? []
    let after = Set(frames.dropFirst(index + 1).map(\.id))
    if let next = remaining.first(where: { after.contains($0.id) }) {
      select(next.id)
    } else if reviewOnlyPendingCrops, let next = remaining.first {
      select(next.id)
    } else {
      reviewOnlyPendingCrops = false
      commitCrop()
      cropReviewSession = false
    }
  }

  func beginCrop() {
    guard !isAutoCropping, !isCropping, !isLoading, !isPreviewPlaceholder, activeFrame != nil,
      sourceWidth > 0, sourceHeight > 0 else { return }
    stopTimingKey()
    cancelSampling()
    sampling = false
    let initial = activeFrame?.crop ?? FrameCrop(aspect: .free, freeRatio: Double(sourceWidth) / Double(sourceHeight))
    do {
      let draft = try initial.sourceCoordinates(sourceWidth: sourceWidth,
        sourceHeight: sourceHeight, orientation: orientation)
      retainCropPreview()
      cropDraft = draft
      cropRatioLocked = true
      isCropping = true
      cropViewportToken += 1
      render()
    } catch { errorMessage = error.localizedDescription }
  }
  func updateCropDraft(_ value: FrameCrop) {
    guard canEditCrop else { return }
    do {
      cropDraft = try value.sourceCoordinates(sourceWidth: sourceWidth,
        sourceHeight: sourceHeight, orientation: orientation)
    } catch { errorMessage = error.localizedDescription }
  }
  func updateDisplayedCropDraft(_ value: FrameCrop) {
    updateCropDraft(value)
  }
  var currentDisplayedCrop: FrameCrop {
    displayedCropDraft ?? FrameCrop(aspect: .free, geometryVersion: 1,
      freeRatio: Double(max(1, displayWidth)) / Double(max(1, displayHeight)))
  }
  func setCropRatioLocked(_ locked: Bool) {
    guard canEditCrop else { return }
    if !locked, cropDraft != nil {
      var draft = currentDisplayedCrop
      let ratio = draft.ratio
      draft.aspect = .free
      draft.portrait = false
      draft.freeRatio = ratio
      updateDisplayedCropDraft(draft)
    }
    cropRatioLocked = locked
  }
  func selectCropRatio(_ ratio: Double, aspect: CropAspectRatio = .free) {
    guard canEditCrop, ratio.isFinite, ratio > 0 else { return }
    var draft = currentDisplayedCrop
    draft.aspect = aspect
    draft.portrait = false
    draft.freeRatio = aspect == .free ? ratio : nil
    updateDisplayedCropDraft(draft)
    cropRatioLocked = true
  }
  func swapCropRatio() {
    var draft = currentDisplayedCrop
    draft.portrait.toggle()
    updateDisplayedCropDraft(draft)
  }
  func nudgeCropDraft(horizontal: Double = 0, vertical: Double = 0) {
    guard isCropping, let displayed = displayedCropDraft else { return }
    var next = displayed
    next.centerX += horizontal
    next.centerY += vertical
    updateDisplayedCropDraft(next)
  }
  func nudgeCropAngle(_ delta: Double) {
    guard isCropping, delta.isFinite else { return }
    var draft = displayedCropDraft
      ?? FrameCrop(aspect: .free, geometryVersion: 1, freeRatio: Double(displayWidth) / Double(max(1, displayHeight)))
    draft.angleDegrees = (min(10, max(-10, draft.angleDegrees + delta)) * 100).rounded() / 100
    updateDisplayedCropDraft(draft)
  }
  func resetCropDraft() {
    guard canEditCrop else { return }
    cropRatioLocked = true
    cropDraft = nil
  }
  func cancelCrop() {
    guard isCropping else { return }
    retainCropPreview()
    isCropping = false
    cropDraft = nil
    cropViewportToken += 1
    render()
  }
  func commitCrop() {
    guard canEditCrop,
      let old = project, let folder, let frame = activeFrame else { return }
    let url = folder.appendingPathComponent(frame.filename)
    if prepareGeometryIfNeeded([url], then: { self.commitCrop() }) { return }
    do {
      let metadata = try geometryMetadata(url)
      let crop = try cropDraft?.sourceCoordinates(sourceWidth: sourceWidth,
        sourceHeight: sourceHeight, orientation: orientation)
      var next = old
      guard let index = next.frames.firstIndex(where: { $0.id == frame.id }), !frame.isMissing else {
        throw PrintroomError.invalid("裁剪照片不可用")
      }
      try next.frames[index].applyManualCrop(crop, sourceWidth: metadata.width, sourceHeight: metadata.height)
      retainCropPreview()
      let changed = next.frames != old.frames
      if changed { registerUndo(old: old, name: "裁剪照片"); project = next; dirty = true }
      isCropping = false
      cropDraft = nil
      cropViewportToken += 1
      render()
      if changed { refreshThumbnails(affectedIDs: [frame.id]); scheduleSave(immediate: true) }
    } catch { errorMessage = error.localizedDescription }
  }
  // Prepared dimensions live only for the synchronous commit following this background job.
  func cancelGeometryPreparation() {
    geometryPreparationToken = UUID()
    geometryPreparationTask?.cancel()
    geometryPreparationTask = nil
    isPreparingGeometry = false
  }
  func geometryProjectSnapshot(_ value: RollProject) -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try? encoder.encode(value)
  }
  func geometrySourceRevisions(_ urls: [URL]) -> [URL: String] {
    Dictionary(uniqueKeysWithValues: Set(urls).map { url in
      let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
      let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
      let inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
      let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
      return (url, "\(size):\(inode):\(date)")
    })
  }
  func geometryMetadata(_ url: URL) throws -> TIFFMetadata {
    if let value = preparedGeometryMetadata[url] { return value }
    guard !SourceImageIO.isRAW(url) else { throw PrintroomError.invalid("RAW 尺寸尚未准备") }
    return try TIFFCodec.metadata(url: url)
  }
  @discardableResult
  func prepareGeometryIfNeeded(_ urls: [URL], then commit: @escaping @MainActor () -> Void) -> Bool {
    let rawURLs = Array(Set(urls.filter { SourceImageIO.isRAW($0) && preparedGeometryMetadata[$0] == nil }))
    guard !rawURLs.isEmpty, let previous = project else { return false }
    let encoded = geometryProjectSnapshot(previous)
    let revisions = geometrySourceRevisions(urls)
    let capturedFolder = folder, active = selection.activeFrameID, selected = selection.selectedFrameIDs
    let draft = cropDraft, cropping = isCropping, timing = syncTiming, contrast = syncContrast, lut = syncLUT, crop = syncCrop
    cancelGeometryPreparation()
    let token = UUID()
    geometryPreparationToken = token
    isPreparingGeometry = true
    let loader = rawGeometryMetadataLoader
    geometryPreparationTask = Task {
      defer {
        if geometryPreparationToken == token {
          isPreparingGeometry = false
          geometryPreparationTask = nil
        }
      }
      do {
        let worker = Task.detached(priority: .userInitiated) {
          var result: [URL: TIFFMetadata] = [:]
          for url in rawURLs {
            try Task.checkCancellation()
            result[url] = try loader(url)
            try Task.checkCancellation()
          }
          return result
        }
        let metadata = try await withTaskCancellationHandler {
          try await worker.value
        } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard geometryPreparationToken == token, folder == capturedFolder,
          project.flatMap({ geometryProjectSnapshot($0) }) == encoded,
          selection.activeFrameID == active, selection.selectedFrameIDs == selected,
          cropDraft == draft, isCropping == cropping, syncTiming == timing, syncContrast == contrast, syncLUT == lut, syncCrop == crop,
          geometrySourceRevisions(urls) == revisions
        else { return }
        preparedGeometryMetadata = metadata
        defer { preparedGeometryMetadata.removeAll() }
        commit()
      } catch {
        guard !Task.isCancelled, geometryPreparationToken == token, folder == capturedFolder else { return }
        errorMessage = error.localizedDescription
      }
    }
    return true
  }
}
