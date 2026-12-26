import AppKit
import ImageIO
import PrintroomCore
import SwiftUI
import UniformTypeIdentifiers

extension EditorModel {
  func clearHistogramProbe() {
    histogramProbePoint = nil
    if histogramProbe != nil { histogramProbe = nil }
  }

  func probeHistogram(displayX: Int, displayY: Int) {
    guard !isCropping, !sampling, !isPreviewPlaceholder, cropPreviewTransition == nil,
      previewImage != nil, histogram != nil, let request = histogramProbeSnapshot,
      request.context == previewContext, request.context.frameID == activeFrame?.id,
      let geometry = displayGeometry,
      displayX >= 0, displayY >= 0,
      displayX < geometry.outputWidth, displayY < geometry.outputHeight else {
      clearHistogramProbe(); return
    }
    let point = geometry.sourcePoint(outputX: Double(displayX) + 0.5, outputY: Double(displayY) + 0.5)
    let x = max(0, min(request.context.sourceWidth - 1, Int(floor(point.x))))
    let y = max(0, min(request.context.sourceHeight - 1, Int(floor(point.y))))
    let sourcePoint = CGPoint(x: x, y: y)
    guard histogramProbePoint != sourcePoint else { return }
    histogramProbePoint = sourcePoint
    let samples = ImageService.neutralSample(request.input,
      sourceWidth: request.context.sourceWidth, sourceHeight: request.context.sourceHeight,
      sourceX: x, sourceY: y)
    let value = try? HistogramProbe.median(samples, calibration: request.context.calibration,
      adjustments: request.adjustments,
      lut: request.assets.lut(for: request.adjustments.cineonLogLUT), stage: request.context.histogramStage,
      filmType: request.context.filmType,
      reversalCalibration: request.context.reversalCalibration,
      reversalAdjustments: request.reversalAdjustments)
    if value != histogramProbe { histogramProbe = value }
  }
  func loadActive(preservingCropMode: Bool = false, preservingSamplingMode: Bool = false) {
    guard !isImporting else { return }
    cancelPreviewWarmup()
    retainCropPreview()
    cancelGeometryPreparation()
    isCropping = preservingCropMode
    cropDraft = nil
    sampling = preservingSamplingMode
    cancelSampling()
    cancelNeutralPicker()
    cancelReversalAutoExposure()
    isRendering = false
    loadTask?.cancel()
    cancelPreviewWorker()
    previewContext = nil
    loadRevision += 1
    renderRevision += 1
    let revision = loadRevision
    histogramProbeSnapshot = nil
    clearHistogramProbe()
    isPreviewPlaceholder = previewImage != nil
    previewSourceStamp = nil
    previewInput = nil
    sourceWidth = 0
    sourceHeight = 0
    guard let frame = activeFrame, let folder else {
      histogram = nil
      previewImage = nil
      isPreviewPlaceholder = false
      isLoading = false
      isRendering = false
      return
    }
    isLoading = true
    let url = folder.appendingPathComponent(frame.filename)
    previewSourceStamp = try? SourceStamp(url: url)
    showCachedPreview()
    loadTask = Task {
      do {
        let result = try await imageService.preview(url)
        guard !Task.isCancelled, revision == loadRevision else { return }
        let stamp = try SourceStamp(url: url)
        guard stamp == previewSourceStamp else {
          throw PrintroomError.invalid("读取期间源图像已改变，请重新打开照片")
        }
        previewInput = result.0
        previewInputIdentity = UUID()
        sourceWidth = result.1
        sourceHeight = result.2
        if isCropping && cropDraft == nil {
          cropRatioLocked = true
          let initial = frame.crop ?? FrameCrop(aspect: .free, freeRatio: Double(sourceWidth) / Double(sourceHeight))
          cropDraft = try initial.sourceCoordinates(sourceWidth: sourceWidth,
            sourceHeight: sourceHeight, orientation: frame.orientation)
          cropViewportToken += 1
        }
        if SourceImageIO.isRAW(url), let index = project?.frames.firstIndex(where: { $0.id == frame.id }) {
          let identity = try SourceImageIO.processingIdentity(url: url)
          project?.frames[index].rawProcessing = identity
          dirty = true
          scheduleSave()
        }
        isLoading = false
        render()
      } catch {
        if !Task.isCancelled && revision == loadRevision {
          isLoading = false
          histogram = nil
          previewImage = nil
          isPreviewPlaceholder = false
          errorMessage = error.localizedDescription
        }
      }
    }
  }
  func cancelPreviewWorker() {
    renderTask?.cancel()
    renderTask = nil
    pendingPreview = nil
    renderGeneration = UUID()
  }
  func presentationKey(stage: PipelineStage? = nil) -> PreviewPresentationKey? {
    guard let source = previewSourceStamp, let frame = activeFrame, let project else { return nil }
    return PreviewPresentationKey(source: source, frameID: frame.id,
      filmType: project.filmType,
      calibration: project.calibration,
      reversalCalibration: project.reversalCalibration,
      adjustments: frame.adjustments,
      reversalAdjustments: frame.reversalAdjustments,
      orientation: frame.orientation, crop: displayedCrop, stage: stage ?? self.stage,
      sprocketWhitening: effectiveSprocketWhitening, protectedCrop: sampling ? nil : frame.crop)
  }
  var canWarmPreviews: Bool {
    previewWarmupEnabled && project != nil && folder != nil && hasImage && assets != nil
      && !isImporting && !isLoading && !isRendering && !isExporting && !isCropping
      && !sampling && !neutralPicking && !isNeutralSampling && !whitePointSampling && !isAnalyzingReversalAutoWhite && !isAnalyzingReversalAutoExposure && !isAutoCropping
      && !isAnalyzingRollTiming && !isPreparingGeometry && pendingMatrixCalibration == nil
      && pendingReversalMatrixCalibration == nil
      && gestureBefore == nil && !thumbnailCoordinator.isRunning
  }
  func cancelPreviewWarmup() {
    previewWarmupTask?.cancel()
    previewWarmupTask = nil
    previewWarmupGeneration = UUID()
  }
  func schedulePreviewWarmup() {
    cancelPreviewWarmup()
    guard canWarmPreviews else { return }
    let generation = previewWarmupGeneration
    previewWarmupTask = Task(priority: .utility) { [weak self] in
      do { try await Task.sleep(for: .seconds(1)) } catch { return }
      guard let self, !Task.isCancelled, generation == self.previewWarmupGeneration else { return }
      await self.warmPreviewCache(generation: generation)
      if generation == self.previewWarmupGeneration { self.previewWarmupTask = nil }
    }
  }
  func warmPreviewCache(generation: UUID) async {
    guard canWarmPreviews, let roll = project, let folder, let assets else { return }
    let frames = roll.frames.filter { !$0.isMissing }
    let activeIndex = frames.firstIndex { $0.id == selection.activeFrameID } ?? 0
    // At most forty nearby frames; one utility request at a time, with a pause between frames.
    let candidates = frames.enumerated().sorted {
      let lhs = abs($0.offset - activeIndex), rhs = abs($1.offset - activeIndex)
      return lhs == rhs ? $0.offset < $1.offset : lhs < rhs
    }.prefix(presentationCache.countLimit).map(\.element)
    let renderer = PreviewRenderService()
    let savedStage = stage, savedHistogramStage = histogramStage, savedCropPreview = cropPreviewEnabled
    for frame in candidates {
      guard !Task.isCancelled, generation == previewWarmupGeneration, canWarmPreviews else { return }
      do {
        let url = folder.appendingPathComponent(frame.filename)
        let source = try SourceStamp(url: url)
        let crop = savedCropPreview ? frame.crop : nil
        let isCalibrated = roll.filmType == .reversal
          ? roll.reversalCalibration.isCalibrated : roll.calibration.isCalibrated
        let key = PreviewPresentationKey(source: source, frameID: frame.id,
          filmType: roll.filmType,
          calibration: roll.calibration,
          reversalCalibration: roll.reversalCalibration,
          adjustments: frame.adjustments,
          reversalAdjustments: frame.reversalAdjustments,
          orientation: frame.orientation, crop: crop, stage: savedStage,
          sprocketWhitening: isCalibrated && roll.filmType == .negative ? roll.sprocketWhitening : .init(),
          protectedCrop: frame.crop)
        // Fill the shared input cache even when the rendered display is already cached.
        let input = try await imageService.preview(url)
        guard !Task.isCancelled, generation == previewWarmupGeneration, canWarmPreviews else { return }
        if !presentationCache.contains(key, histogramStage: isCalibrated ? savedHistogramStage : nil) {
          let result = try await renderer.render(input.0, calibration: roll.calibration,
            adjustments: frame.adjustments, assets: assets, stage: savedStage,
            original: !isCalibrated, orientation: frame.orientation,
            inputIdentity: UUID(), crop: crop, sourceWidth: input.1, sourceHeight: input.2,
            includeHistogram: true, histogramStage: savedHistogramStage, histogramCrop: frame.crop,
            sprocketWhitening: key.sprocketWhitening, protectedCrop: frame.crop,
            filmType: roll.filmType,
            reversalCalibration: roll.reversalCalibration,
            reversalAdjustments: frame.reversalAdjustments)
          guard !Task.isCancelled, generation == previewWarmupGeneration, canWarmPreviews,
            self.folder == folder, project?.id == roll.id, project?.filmType == roll.filmType,
            project?.calibration == roll.calibration,
            project?.reversalCalibration == roll.reversalCalibration,
            project?.sprocketWhitening == roll.sprocketWhitening,
            project?.frames.first(where: { $0.id == frame.id }) == frame,
            stage == savedStage, histogramStage == savedHistogramStage,
            cropPreviewEnabled == savedCropPreview, try SourceStamp(url: url) == source else { return }
          // Keep the visible frame most recently used while background work fills free slots.
          if let activeKey = presentationKey() { _ = presentationCache.image(for: activeKey) }
          presentationCache.store(.init(key: key, image: result.image, sourceWidth: input.1,
            sourceHeight: input.2, histogram: result.histogram))
        }
        try await Task.sleep(for: .milliseconds(120))
      } catch is CancellationError { return }
      catch {
        // Disposable preloading must not change selection, edits or show foreground errors.
        continue
      }
    }
  }
  func showCachedPreview() {
    guard isLoading || isRendering, previewImage == nil || isPreviewPlaceholder,
      let key = presentationKey() else { return }
    if let entry = presentationCache.image(for: key) {
      sourceWidth = entry.sourceWidth
      sourceHeight = entry.sourceHeight
      if isCropping {
        cropRatioLocked = true
        let initial = activeFrame?.crop ?? FrameCrop(aspect: .free,
          freeRatio: Double(sourceWidth) / Double(sourceHeight))
        cropDraft = try? initial.sourceCoordinates(sourceWidth: sourceWidth,
          sourceHeight: sourceHeight, orientation: orientation)
      }
      cropPreviewTransition = nil
      histogram = !isCropping && entry.histogram?.stage == histogramStage ? entry.histogram : nil
      histogramProbeSnapshot = nil
      clearHistogramProbe()
      previewImage = entry.image
      isPreviewPlaceholder = true
    }
  }
  func render(preservingHistogram: Bool = false) {
    cancelPreviewWarmup()
    cancelNeutralPicker()
    if histogram?.stage != histogramStage { histogram = nil }
    renderRevision += 1
    guard let input = previewInput, let project, let frame = activeFrame, let assets else { return }
    let context = PreviewContext(source: previewInputIdentity, frameID: frame.id,
      filmType: project.filmType,
      calibration: project.calibration,
      reversalCalibration: project.reversalCalibration,
      stage: stage, histogramStage: histogramStage, orientation: frame.orientation,
      crop: displayedCrop, histogramCrop: sampling ? nil : frame.crop,
      sprocketWhitening: effectiveSprocketWhitening,
      sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    // Geometry/source/stage changes invalidate in-flight work. Ordinary edits keep
    // the current job alive and replace the single pending snapshot instead.
    if context != previewContext {
      if !preservingHistogram && !isPreviewPlaceholder && cropPreviewTransition == nil { histogram = nil }
      clearHistogramProbe()
      cancelPreviewWorker()
      previewContext = context
    }
    pendingPreview = PreviewRequest(input: input, assets: assets, context: context,
      adjustments: frame.adjustments, reversalAdjustments: frame.reversalAdjustments, revision: renderRevision)
    isRendering = true
    guard renderTask == nil else { return }
    let generation = renderGeneration
    renderTask = Task {
      while !Task.isCancelled, generation == renderGeneration, let request = pendingPreview {
        pendingPreview = nil
        let isCalibrated = request.context.filmType == .reversal
          ? request.context.reversalCalibration.isCalibrated : request.context.calibration.isCalibrated
        do {
          let result = try await previewRenderer.render(request.input,
            calibration: request.context.calibration, adjustments: request.adjustments,
            assets: request.assets, stage: request.context.stage,
            original: !isCalibrated,
            orientation: request.context.orientation, inputIdentity: request.context.source,
            crop: request.context.crop, sourceWidth: request.context.sourceWidth,
            sourceHeight: request.context.sourceHeight, includeHistogram: !isCropping,
            histogramStage: request.context.histogramStage, histogramCrop: request.context.histogramCrop,
            sprocketWhitening: request.context.sprocketWhitening, protectedCrop: request.context.histogramCrop,
            filmType: request.context.filmType,
            reversalCalibration: request.context.reversalCalibration,
            reversalAdjustments: request.reversalAdjustments)
          guard !Task.isCancelled, generation == renderGeneration,
            previewContext == request.context, activeFrame?.id == request.context.frameID else { return }
          // One serial worker publishes snapshots in increasing order, including
          // while input continues faster than rendering. The next job reads only
          // the latest pending edit; an older result cannot overwrite a newer one.
          // Publish one matched snapshot in a single main-actor turn, without suspension.
          cropPreviewTransition = nil
          histogram = result.histogram
          histogramProbeSnapshot = result.histogram == nil ? nil : request
          clearHistogramProbe()
          previewImage = result.image
          isPreviewPlaceholder = false
          if let source = previewSourceStamp {
            let key = PreviewPresentationKey(source: source, frameID: request.context.frameID,
              filmType: request.context.filmType,
              calibration: request.context.calibration,
              reversalCalibration: request.context.reversalCalibration,
              adjustments: request.adjustments,
              reversalAdjustments: request.reversalAdjustments,
              orientation: request.context.orientation, crop: request.context.crop,
              stage: request.context.stage, sprocketWhitening: request.context.sprocketWhitening,
              protectedCrop: request.context.histogramCrop)
            presentationCache.store(.init(key: key, image: result.image,
              sourceWidth: request.context.sourceWidth, sourceHeight: request.context.sourceHeight,
              histogram: result.histogram))
          }
          if request.revision == renderRevision {
            isRendering = false
          }
        } catch {
          guard !Task.isCancelled, generation == renderGeneration else { return }
          if request.revision == renderRevision {
            isRendering = false
            errorMessage = error.localizedDescription
          }
        }
      }
      if generation == renderGeneration { renderTask = nil }
    }
  }
  func refreshThumbnails(changedFrom old: RollProject, to next: RollProject) {
    guard old.filmType == next.filmType,
      old.calibration == next.calibration,
      old.reversalCalibration == next.reversalCalibration,
      old.sprocketWhitening == next.sprocketWhitening else { refreshThumbnails(); return }
    let previous = Dictionary(uniqueKeysWithValues: old.frames.map { ($0.id, $0) })
    refreshThumbnails(affectedIDs: Set(next.frames.filter { previous[$0.id] != $0 }.map(\.id)))
  }
  func refreshThumbnails(affectedIDs: Set<UUID>? = nil) {
    guard let project, let folder, let assets else { return }
    cancelPreviewWarmup()
    let available = Set(project.frames.filter { !$0.isMissing }.map(\.id))
    if thumbnails.keys.contains(where: { !available.contains($0) }) {
      thumbnails = thumbnails.filter { available.contains($0.key) }
    }
    thumbnailCoordinator.refresh(project: project, folder: folder, assets: assets,
      activeFrameID: selection.activeFrameID, affectedIDs: affectedIDs,
      publish: { [weak self] image, key in
        guard let self, self.folder == folder, let current = self.project,
          current.id == project.id, current.filmType == key.filmType,
          current.calibration == key.calibration,
          current.reversalCalibration == key.reversalCalibration,
          current.sprocketWhitening == key.sprocketWhitening,
          let frame = current.frames.first(where: { $0.id == key.frameID }),
          !frame.isMissing,
          frame.filename == project.frames.first(where: { $0.id == key.frameID })?.filename,
          frame.adjustments == key.adjustments,
          frame.reversalAdjustments == key.reversalAdjustments,
          frame.orientation == key.orientation,
          frame.crop == key.crop else { return false }
        // loadActive may fill in saved RAW metadata while this image is being
        // rendered. Only pixel-affecting state invalidates publication; the
        // coordinator separately checks the live SourceStamp (including RAW identity).
        self.thumbnails[key.frameID] = image
        return true
      }, finished: { [weak self] in self?.schedulePreviewWarmup() })
  }
}
