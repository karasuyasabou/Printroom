import AppKit
import ImageIO
import PrintroomCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class EditorModel: ObservableObject {
  let timingDefaults: UserDefaults
  @Published var timingMode: TimingMode {
    didSet {
      guard timingMode != oldValue else { return }
      stopTimingKey()
      timingDefaults.set(timingMode.rawValue, forKey: TimingMode.preferenceKey)
    }
  }
  @Published var matrixLibrary: [MatrixLibraryEntry] = []
  @Published var matrixLibraryError: String?
  @Published var matrixManager: MatrixKind?
  @Published var showMatrixMenu = false
  let matrixStore: MatrixLibraryStore
  @Published var project: RollProject?
  @Published var folder: URL?
  @Published var newRollNamingID: UUID?
  @Published var selection = SelectionState()
  @Published var snapshot: ParameterSnapshot?
  @Published var previewImage: CGImage? {
    didSet { if previewImage == nil { cropPreviewTransition = nil } }
  }
  // Retain the geometry belonging to the visible image until its replacement arrives.
  // This is display-only state, never a crop or sampling source.
  struct CropPreviewTransition {
    let size: CGSize
    let isCropping: Bool
    let geometry: CropGeometry?
  }
  var cropPreviewTransition: CropPreviewTransition?
  func retainCropPreview() {
    guard cropPreviewTransition == nil, previewImage != nil else { return }
    cropPreviewTransition = CropPreviewTransition(
      size: CGSize(width: displayWidth, height: displayHeight), isCropping: isCropping,
      geometry: cropDraftGeometry)
  }
  @Published var isPreviewPlaceholder = false
  @Published var histogram: HistogramStatistics? {
    didSet {
      if histogram == nil { histogramProbeSnapshot = nil; clearHistogramProbe() }
    }
  }
  @Published var histogramProbe: SIMD3<Float>?
  var histogramProbeSnapshot: PreviewRequest?
  var histogramProbePoint: CGPoint?

  @Published var histogramStage: PipelineStage = .final {
    didSet {
      guard histogramStage != oldValue else { return }
      render()
    }
  }
  @Published var thumbnails: [UUID: CGImage] = [:]
  @Published var stage: PipelineStage = .final {
    didSet {
      guard stage != oldValue else { return }
      previewImage = nil
      isPreviewPlaceholder = false
      render()
      showCachedPreview()
    }
  }
  @Published var sampling = false {
    didSet {
      guard sampling != oldValue else { return }
      if !sampling { continueRollTimingAfterFilmBase = false }
      schedulePreviewWarmup()
      if sampling {
        cancelNeutralPicker()
        cancelReversalAutoWhite()
        cancelReversalAutoExposure()
        if whitePointSampling { whitePointSampling = false }
      }
      let changesGeometry = activeFrame?.crop != nil || isCropping
      if sampling { isCropping = false; cropDraft = nil }
      guard changesGeometry else { return }
      previewImage = nil
      cropViewportToken += 1
      render()
    }
  }
  @Published var cropPreviewEnabled = true {
    willSet { if newValue != cropPreviewEnabled { retainCropPreview() } }
    didSet {
      guard cropPreviewEnabled != oldValue else { return }
      cropViewportToken += 1
      render(preservingHistogram: true)
    }
  }
  @Published var isCropping = false { didSet { schedulePreviewWarmup() } }
  @Published var cropRatioLocked = true
  @Published var cropDraft: FrameCrop?
  @Published var cropViewportToken = 0
  @Published var showMissingFilmBaseDialog = false
  @Published var showRollTimingConfirmation = false
  var continueRollTimingAfterFilmBase = false
  @Published var showRollTimingDialog = false
  @Published var isAnalyzingRollTiming = false { didSet { schedulePreviewWarmup() } }
  @Published var rollTimingProgress = ""
  @Published var rollTimingError: String?
  var rollTimingTask: Task<Void, Never>?
  var rollTimingGeneration = UUID()
  var rollTimingSnapshot: RollProject?
  var rollTimingResult: RollTimingResult?
  var rollTimingAutoExposure = false
  typealias RollTimingRunner = @Sendable (RollProject, URL, AppAssets, Bool, @escaping @Sendable (String) async -> Void) async throws -> RollTimingResult
  var rollTimingRunner: RollTimingRunner = { project, folder, assets, autoExposure, progress in
    try await RollTimingService.run(project: project, folder: folder, assets: assets, autoExposure: autoExposure, progress: progress)
  }
  @Published var showMissingReversalCropDialog = false
  @Published var showMissingReversalCalibrationDialog = false
  @Published var showReversalAutoWhiteConfirmation = false
  @Published var showReversalAutoWhiteDialog = false
  @Published var isAnalyzingReversalAutoWhite = false { didSet { schedulePreviewWarmup() } }
  @Published var reversalAutoWhiteProgress = ""
  @Published var reversalAutoWhiteError: String?
  @Published var showReversalAutoExposureConfirmation = false
  @Published var showReversalAutoExposureDialog = false
  @Published var isAnalyzingReversalAutoExposure = false { didSet { schedulePreviewWarmup() } }
  @Published var reversalAutoExposureProgress = ""
  @Published var reversalAutoExposureError: String?
  var reversalAutoWhiteTask: Task<Void, Never>?
  var reversalAutoWhiteGeneration = UUID()
  var reversalAutoWhiteSnapshot: RollProject?
  var reversalAutoWhiteResult: ReversalAutoWhiteResult?
  var reversalAutoExposureTask: Task<Void, Never>?
  var reversalAutoExposureGeneration = UUID()
  var reversalAutoExposureSnapshot: RollProject?
  var reversalAutoExposureResult: ReversalAutoExposureResult?
  typealias ReversalAutoWhiteRunner = @Sendable (RollProject, URL, @escaping @Sendable (String) async -> Void) async throws -> ReversalAutoWhiteResult
  var reversalAutoWhiteRunner: ReversalAutoWhiteRunner = { project, folder, progress in
    try await ReversalWhitePointService.run(project: project, folder: folder, progress: progress)
  }
  typealias ReversalAutoExposureRunner = @Sendable (RollProject, URL, @escaping @Sendable (String) async -> Void) async throws -> ReversalAutoExposureResult
  var reversalAutoExposureRunner: ReversalAutoExposureRunner = { project, folder, progress in
    try await ReversalAutoExposureService.run(project: project, folder: folder, progress: progress)
  }
  var filmType: FilmType { project?.filmType ?? .negative }
  var isReversal: Bool { filmType == .reversal }
  var reversalCalibration: ReversalCalibration { project?.reversalCalibration ?? .init() }
  var reversalAdjustments: ReversalFrameAdjustments { activeFrame?.reversalAdjustments ?? .init() }
  var hasReversalBorder: Bool { reversalCalibration.hasBorder }
  var hasReversalRollNeutral: Bool { reversalCalibration.hasRollNeutral }
  var hasFilmBase: Bool {
    isReversal ? (project?.reversalCalibration.isCalibrated == true) : (project?.calibration.isCalibrated == true)
  }
  var hasCalibrationOrEdits: Bool {
    guard let p = project else { return false }
    if p.calibration.isCalibrated || p.reversalCalibration.hasBorder || p.reversalCalibration.hasRollNeutral {
      return true
    }
    return p.frames.contains { $0.adjustments != .init() || $0.reversalAdjustments != .init() }
  }
  var canAdjustColors: Bool { hasFilmBase && activeFrame != nil }
  var canOpenRollTiming: Bool {
    guard let p = project, !isReversal else { return false }
    return p.frames.contains { !$0.isMissing }
      && !isCropping && !isLoading && !isAutoCropping && !isExporting
      && !showRollTimingDialog && !showMissingFilmBaseDialog && !showRollTimingConfirmation
      && !isNeutralSampling && !sampling && pendingMatrixCalibration == nil
  }
  var canStartRollTiming: Bool {
    guard let p = project else { return false }
    return canOpenRollTiming && p.calibration.isCalibrated
      && p.calibration.cmosMatrix == p.calibration.sampledCMOSMatrix
      && p.calibration.matrix == p.calibration.sampledDensityMatrix
  }
  @Published var isAutoCropping = false { didSet { schedulePreviewWarmup() } }
  @Published var autoCropProgressText = ""
  @Published var autoCropCompletedRun = 0
  @Published var reviewOnlyPendingCrops = false
  @Published var cropReviewSession = false
  var autoCropTask: Task<Void, Never>?
  var autoCropGeneration = UUID()
  typealias AutoCropRunner = @Sendable ([AutoCropInput], Set<UUID>, Double, @escaping @Sendable (String) async -> Void) async throws -> [AutoCropOutput]
  var autoCropRunner: AutoCropRunner? = nil
  var pendingAutoCropFrameIDs: Set<UUID> {
    Set(project?.frames.filter { !$0.isMissing && !$0.isExcluded && $0.cropNeedsReview }.map(\.id) ?? [])
  }
  var cropReviewAvailable: Bool { cropReviewSession || !pendingAutoCropFrameIDs.isEmpty }
  var canStartAutoCrop: Bool {
    project != nil && !isAutoCropping && !isCropping && !isLoading && !isExporting
      && project?.frames.contains(where: { !$0.isMissing && !$0.isExcluded }) == true
  }
  @Published var errorMessage: String?
  @Published var isLoading = false { didSet { schedulePreviewWarmup() } }
  @Published var isRendering = false { didSet { schedulePreviewWarmup() } }
  @Published var isExporting = false { didSet { schedulePreviewWarmup() } }
  @Published var exportProgress = 0.0
  @Published var exportDetail = ""
  @Published var exportSummary: ExportSummary?
  @Published var showExportDialog = false
  var exportDialog: ExportDialogController?
  let exportEngine = ExportEngine()
  var exportGeneration = UUID()
  @Published var dirty = false
  @Published var saveFailure = false
  @Published var sourceWidth = 0
  @Published var sourceHeight = 0
  @Published var neutralPicking = false { didSet { schedulePreviewWarmup() } }
  @Published var isNeutralSampling = false { didSet { schedulePreviewWarmup() } }
  @Published var undoRevision = 0
  let undoManager = UndoManager()
  let imageService = ImageService()
  let previewRenderer = PreviewRenderService()
  let thumbnailCoordinator = ThumbnailCoordinator()
  var assets: AppAssets?
  var previewInput: PixelBuffer?
  var previewInputIdentity = UUID()
  struct PreviewContext: Equatable {
    let source: UUID
    let frameID: UUID
    let filmType: FilmType
    let calibration: FilmCalibration
    let reversalCalibration: ReversalCalibration
    let stage: PipelineStage
    let histogramStage: PipelineStage
    let orientation: FrameOrientation
    let crop: FrameCrop?
    let histogramCrop: FrameCrop?
    let sprocketWhitening: SprocketWhiteningSettings
    let sourceWidth: Int
    let sourceHeight: Int
  }
  struct PreviewRequest {
    let input: PixelBuffer
    let assets: AppAssets
    let context: PreviewContext
    let adjustments: FrameAdjustments
    let reversalAdjustments: ReversalFrameAdjustments
    let revision: Int
  }
  var previewContext: PreviewContext?
  var pendingPreview: PreviewRequest?
  var renderGeneration = UUID()
  var sampleTask: Task<Void, Never>?
  var sampleRevision = 0
  var neutralTask: Task<Void, Never>?
  var neutralRevision = 0
  @Published var whitePointSampling = false {
    didSet {
      guard whitePointSampling != oldValue else { return }
      if whitePointSampling {
        cancelNeutralPicker()
        cancelReversalAutoWhite()
        cancelReversalAutoExposure()
        if sampling { sampling = false }
        isCropping = false
        cropDraft = nil
      }
      schedulePreviewWarmup()
    }
  }
  typealias NeutralSolver = @Sendable (
    PixelBuffer, FilmCalibration, FrameAdjustments, CubeLUT, Data
  ) throws -> FrameAdjustments
  let neutralSolver: NeutralSolver
  var previewSourceStamp: SourceStamp?
  var presentationCache = PreviewPresentationCache()
  let previewWarmupEnabled: Bool
  var previewWarmupTask: Task<Void, Never>?
  var previewWarmupGeneration = UUID()
  var loadTask: Task<Void, Never>?
  var renderTask: Task<Void, Never>?
  var exportTask: Task<Void, Never>?
  let persistence = ProjectPersistence()
  var loadRevision = 0
  var renderRevision = 0
  var gestureBefore: RollProject?
  var activeFrame: FrameRecord? { project?.frames.first { $0.id == selection.activeFrameID } }
  var adjustments: FrameAdjustments { activeFrame?.adjustments ?? .init() }
  var canApply: Bool { hasFilmBase && snapshot != nil && snapshot?.filmType == filmType && !selection.selectedFrameIDs.isEmpty }
  var canUndo: Bool { undoManager.canUndo }
  var canRedo: Bool { undoManager.canRedo }
  var hasImage: Bool { previewImage != nil && activeFrame != nil && !isPreviewPlaceholder && !isLoading && cropPreviewTransition == nil }
  var canEditCrop: Bool { isCropping && !isLoading && !isPreviewPlaceholder && sourceWidth > 0 && sourceHeight > 0 }
  var uncroppedReversalFrameCount: Int {
    project?.frames.filter { !$0.isMissing && !$0.isExcluded && $0.crop == nil }.count ?? 0
  }
  var hasAllReversalFramesCropped: Bool {
    guard let p = project else { return false }
    let available = p.frames.filter { !$0.isMissing && !$0.isExcluded }
    return !available.isEmpty && available.allSatisfy { $0.crop != nil }
  }
  var canOpenReversalAutoWhite: Bool {
    guard let p = project, isReversal else { return false }
    return p.frames.contains { !$0.isMissing && !$0.isExcluded }
      && !isCropping && !isLoading && !isAutoCropping && !isExporting
      && !showRollTimingDialog && !showMissingFilmBaseDialog && !showRollTimingConfirmation
      && !showMissingReversalCropDialog && !showMissingReversalCalibrationDialog
      && !showReversalAutoWhiteConfirmation && !showReversalAutoWhiteDialog
      && !showReversalAutoExposureConfirmation && !showReversalAutoExposureDialog
      && !isNeutralSampling && !sampling && !whitePointSampling
      && pendingReversalMatrixCalibration == nil
  }
  var canStartReversalAutoWhite: Bool {
    canOpenReversalAutoWhite && hasAllReversalFramesCropped && hasReversalBorder
  }
  var canOpenReversalAutoExposure: Bool {
    canOpenReversalAutoWhite
  }
  var canStartReversalAutoExposure: Bool {
    canOpenReversalAutoExposure && hasAllReversalFramesCropped && hasFilmBase
  }
  var isAutoWhitePointRunning: Bool { isAnalyzingReversalAutoWhite }
  var canPickNeutral: Bool { hasFilmBase && hasImage && !isCropping && !sampling && !isNeutralSampling && !whitePointSampling && !isAnalyzingReversalAutoWhite && !isAnalyzingReversalAutoExposure && !isRendering }
  var canSampleWhitePoint: Bool { isReversal && hasImage && !isCropping && !isNeutralSampling && !isAnalyzingReversalAutoWhite && !isAnalyzingReversalAutoExposure && !isRendering }
  var orientation: FrameOrientation { activeFrame?.orientation ?? .identity }
  var displayedCrop: FrameCrop? { isCropping || sampling || !cropPreviewEnabled ? nil : activeFrame?.crop }
  var displayGeometry: CropGeometry? {
    try? CropGeometry(crop: displayedCrop, sourceWidth: sourceWidth,
      sourceHeight: sourceHeight, orientation: orientation)
  }
  var displayWidth: Int { displayGeometry?.outputWidth ?? 0 }
  var displayHeight: Int { displayGeometry?.outputHeight ?? 0 }
  var cropDraftGeometry: CropGeometry? {
    guard isCropping else { return nil }
    return try? CropGeometry(crop: cropDraft, sourceWidth: sourceWidth,
      sourceHeight: sourceHeight, orientation: orientation)
  }
  /// Only controls and pointer gestures use the direction-adjusted copy. The
  /// actual draft, project value and batch snapshot stay in original coordinates.
  var displayedCropDraft: FrameCrop? { cropDraftGeometry?.displayCrop }
  var exportSettings: ProjectExportSettings { project?.exportSettings ?? .init() }
  var matrix: PrintDensityMatrix { project?.calibration.matrix ?? .identity }

  let recentRolls: RecentRolls?

  init(recentRolls: RecentRolls? = nil, timingDefaults: UserDefaults = .standard, matrixStore: MatrixLibraryStore = .init(), previewWarmupEnabled: Bool = true, neutralSolver: @escaping NeutralSolver = { samples, calibration, adjustments, lut, profile in
    try NeutralTiming.solve(samples, calibration: calibration, adjustments: adjustments,
      lut: lut, p3Profile: profile)
  }) {
    self.timingDefaults = timingDefaults
    self.timingMode = TimingMode(rawValue: timingDefaults.string(forKey: TimingMode.preferenceKey) ?? "") ?? .simple
    self.recentRolls = recentRolls
    self.matrixStore = matrixStore
    self.neutralSolver = neutralSolver
    self.previewWarmupEnabled = previewWarmupEnabled
    do { matrixLibrary = try matrixStore.load() }
    catch { matrixLibraryError = error.localizedDescription }
    undoManager.groupsByEvent = false
    do { assets = try AppAssets() } catch { errorMessage = error.localizedDescription }
  }
  // MARK: - Import, Geometry, Sync & Calibration State
  var proxyPreparationTask: Task<Void, Never>?
  var importGeneration = UUID()
  var importURL: URL?
  var importReplacingRecent: String?
  @Published var isImporting = false { didSet { schedulePreviewWarmup() } }
  @Published var importCompleted = 0
  @Published var importTotal = 0
  @Published var importFailure: String?
  var proxyLoader: @Sendable (URL) throws -> Void = { _ = try SourceImageIO.metadata(url: $0) }

  var rawGeometryMetadataLoader: @Sendable (URL) throws -> TIFFMetadata = {
    try SourceImageIO.metadata(url: $0)
  }
  var preparedGeometryMetadata: [URL: TIFFMetadata] = [:]
  @Published var isPreparingGeometry = false { didSet { schedulePreviewWarmup() } }
  var geometryPreparationTask: Task<Void, Never>?
  var geometryPreparationToken = UUID()
  @Published var showSync = false
  @Published var syncTiming = false
  @Published var syncContrast = false
  @Published var syncLUT = false
  var hasSyncSelection: Bool { syncTiming || syncContrast || syncLUT || syncCrop }
  @Published var syncCrop = false
  var syncTargetIDs: Set<UUID> {
    selection.selectedFrameIDs.subtracting(selection.activeFrameID.map { [$0] } ?? [])
  }
  var canSync: Bool { activeFrame != nil && !syncTargetIDs.isEmpty && !isCropping && !isLoading }
  var pendingReversalMatrixCalibration: ReversalCalibration? { didSet { schedulePreviewWarmup() } }

  var pendingMatrixCalibration: FilmCalibration? { didSet { schedulePreviewWarmup() } }

  let adjustmentKeyboard = AdjustmentKeyboard()

  // MARK: - Roll Lifecycle, Selection & Persistence
  func openPanel() {
    guard !isExporting else { return }
    let panel = NSOpenPanel()
    panel.title = "打开底片文件夹"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    if panel.runModal() == .OK, let url = panel.url { open(url) }
  }
  func openRecent(_ entry: RecentRoll) {
    guard !isExporting else { return }
    var directory: ObjCBool = false
    if FileManager.default.fileExists(atPath: entry.path, isDirectory: &directory), directory.boolValue {
      open(entry.url)
      return
    }
    let panel = NSOpenPanel()
    panel.title = "重新定位胶卷：\(entry.url.lastPathComponent)"
    panel.message = "原位置不可用，请连接硬盘后重试，或选择这卷的新位置。"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let roll = try ProjectStore.open(folder: url)
      guard roll.id == entry.projectID else {
        errorMessage = "所选文件夹不是这卷胶卷。请选取包含原胶卷设置的文件夹，或使用打开按钮打开其他胶卷。"
        return
      }
      open(url, replacingRecent: entry.path)
    } catch { errorMessage = error.localizedDescription }
  }
  func open(_ url: URL, discardUnsaved: Bool = false, replacingRecent: String? = nil) {
    stopTimingKey()
    guard !isExporting else {
      errorMessage = "请先完成或取消当前导出"
      return
    }
    guard discardUnsaved || (saveCropBeforeSwitching() && flushSave()) else { return }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
      errorMessage = "文件不存在：\(url.lastPathComponent)"
      return
    }
    cancelRollTiming()
    cancelReversalAutoWhite()
    cancelReversalAutoExposure()
    cancelAutoCrop()
    resetAutoCropReview()
    cancelGeometryPreparation()
    let targetFolder = isDirectory.boolValue ? url : url.deletingLastPathComponent()
    let preferred = isDirectory.boolValue ? nil : url
    do {
      let roll = try ProjectStore.open(folder: targetFolder, preferredFile: preferred)
      beginImport(roll, folder: targetFolder, preferred: preferred, replacingRecent: replacingRecent)
    } catch { errorMessage = error.localizedDescription }
  }
  func activateRoll(_ roll: RollProject, folder targetFolder: URL,
    preferred: URL?, replacingRecent: String?) {
    if folder != targetFolder { snapshot = nil }
    thumbnails = [:]
    presentationCache.clear()
    loadTask?.cancel()
    renderTask?.cancel()
    thumbnailCoordinator.reset()
    persistence.cancel()
    folder = targetFolder
    project = roll
    recentRolls?.record(folder: targetFolder, projectID: roll.id, replacing: replacingRecent, name: roll.name)
    saveFailure = false
    selection = SelectionState()
    let available = roll.frames.filter { !$0.isMissing }
    let chosen =
      available.first { $0.filename == preferred?.lastPathComponent } ?? available.first {
        $0.id == roll.lastActiveFrameID
      } ?? available.first
    if let chosen {
      selection.click(chosen.id, ordered: available.map(\.id), command: false, shift: false)
    }
    undoManager.removeAllActions()
    undoRevision += 1
    dirty = true
    sampling = false
    _ = flushSave()
    loadActive()
    refreshThumbnails()
    if roll.loadedModificationDate == nil { newRollNamingID = roll.id }
  }
  func returnHome() {
    if isImporting { cancelImport(); return }
    guard project != nil, !isExporting else { return }
    stopTimingKey()
    endAdjustment()
    guard saveCropBeforeSwitching(), flushSave() else { return }
    resetEditor()
  }
  func resetEditor() {
    cancelPreviewWarmup()
    cancelRollTiming()
    cancelReversalAutoWhite()
    cancelReversalAutoExposure()
    cancelAutoCrop()
    resetAutoCropReview()
    project = nil
    folder = nil
    newRollNamingID = nil
    selection = SelectionState()
    snapshot = nil
    loadActive()
    thumbnailCoordinator.reset()
    thumbnails = [:]
    presentationCache.clear()
    preparedGeometryMetadata = [:]
    gestureBefore = nil
    showSync = false
    matrixManager = nil
    showMatrixMenu = false
    exportDialog?.dismiss()
    showExportDialog = false
    exportSummary = nil
    undoManager.removeAllActions()
    undoRevision += 1
    errorMessage = nil
  }

  func select(_ id: UUID, command: Bool = false, shift: Bool = false) {
    stopTimingKey()
    guard let project else { return }
    let old = selection.activeFrameID
    var nextSelection = selection
    nextSelection.click(
      id, ordered: project.frames.filter { !$0.isMissing }.map(\.id), command: command, shift: shift
    )
    if old != nextSelection.activeFrameID, !saveCropBeforeSwitching() { return }
    if old != nextSelection.activeFrameID { retainCropPreview() }
    selection = nextSelection
    if old != selection.activeFrameID {
      loadActive(preservingCropMode: isCropping, preservingSamplingMode: sampling)
    }
    self.project?.lastActiveFrameID = selection.activeFrameID
    dirty = true
    scheduleSave()
  }
  func saveCropBeforeSwitching(confirm: Bool = false) -> Bool {
    // A loading frame has no editable draft; nil must not clear its saved crop.
    guard canEditCrop,
      var next = project,
      let index = next.frames.firstIndex(where: { $0.id == selection.activeFrameID })
    else { return true }
    do {
      next.frames[index].crop = try cropDraft?.sourceCoordinates(sourceWidth: sourceWidth,
        sourceHeight: sourceHeight, orientation: orientation)
        .constrained(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
      guard let old = project else { return true }
      if confirm || next.frames[index].crop != old.frames[index].crop {
        next.frames[index].cropOrigin = .manual
        next.frames[index].cropNeedsReview = false
      }
      guard next.frames != old.frames else { return true }
      registerUndo(old: old, name: "裁剪照片")
      project = next
      dirty = true
      refreshThumbnails(affectedIDs: [next.frames[index].id])
      scheduleSave(immediate: true)
      return true
    } catch {
      errorMessage = error.localizedDescription
      return false
    }
  }
  func selectAdjacentFrame(_ delta: Int) {
    let frames = project?.frames.filter { !$0.isMissing && (!isCropping || !reviewOnlyPendingCrops || $0.cropNeedsReview) } ?? []
    guard !frames.isEmpty else { return }
    guard let index = frames.firstIndex(where: { $0.id == selection.activeFrameID }) else {
      select(frames[0].id)
      return
    }
    let next = index + delta
    guard frames.indices.contains(next), next != index else { return }
    select(frames[next].id)
  }
  func selectAll() {
    stopTimingKey()
    guard let project else { return }
    let before = selection.activeFrameID
    var nextSelection = selection
    nextSelection.selectAll(project.frames.filter { !$0.isMissing }.map(\.id))
    if before != nextSelection.activeFrameID { retainCropPreview() }
    selection = nextSelection
    if before != selection.activeFrameID { loadActive() }
  }
  func cancelImport() {
    importGeneration = UUID()
    proxyPreparationTask?.cancel()
    proxyPreparationTask = nil
    isImporting = false
    importFailure = nil
    importURL = nil
  }
  func retryImport() {
    guard let importURL else { return }
    open(importURL, replacingRecent: importReplacingRecent)
  }
  func beginImport(_ roll: RollProject, folder targetFolder: URL,
    preferred: URL?, replacingRecent: String?) {
    // Keep the project unpublished: all editor/menu commands remain unavailable.
    resetEditor()
    cancelImport()
    let urls = roll.frames.filter { !$0.isMissing }
      .map { targetFolder.appendingPathComponent($0.filename) }
    guard !urls.isEmpty else {
      activateRoll(roll, folder: targetFolder, preferred: preferred, replacingRecent: replacingRecent)
      return
    }
    isImporting = true
    importCompleted = 0
    importTotal = urls.count
    importURL = preferred ?? targetFolder
    importReplacingRecent = replacingRecent
    let generation = importGeneration
    let loader = proxyLoader
    proxyPreparationTask = Task {
      let failures = await SourcePrewarmer.prepare(urls, progress: { [weak self] completed in
        await self?.updateImportProgress(completed, generation: generation)
      }, load: loader)
      guard !Task.isCancelled, generation == importGeneration else { return }
      proxyPreparationTask = nil
      guard failures.isEmpty else {
        importFailure = failures.map { "\($0.url.lastPathComponent)：\($0.message)" }.joined(separator: "\n")
        return
      }
      isImporting = false
      importURL = nil
      activateRoll(roll, folder: targetFolder, preferred: preferred, replacingRecent: replacingRecent)
    }
  }
  func updateImportProgress(_ completed: Int, generation: UUID) {
    guard generation == importGeneration, isImporting else { return }
    importCompleted = completed
  }
  func scheduleSave(immediate: Bool = false) {
    persistence.cancel()
    if immediate {
      _ = flushSave()
      return
    }
    persistence.schedule { [weak self] in _ = self?.flushSave() }
  }
  @discardableResult func flushSave() -> Bool {
    persistence.cancel()
    guard dirty, let folder, let project else { return true }
    do {
      try persistence.save(project, folder: folder)
      dirty = false
      saveFailure = false
      return true
    } catch {
      saveFailure = true
      errorMessage = "调色仍保留在内存，保存失败：\(error.localizedDescription)"
      return false
    }
  }
  func reloadDiscardingUnsaved() {
    guard let folder else { return }
    errorMessage = nil
    open(folder, discardUnsaved: true)
  }
  func backupPanel() {
    guard let project else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "\(folder?.lastPathComponent ?? "Roll")-Printroom-settings.json"
    panel.title = "另存调色设置副本"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      guard
        url.standardizedFileURL.resolvingSymlinksInPath()
          != folder?.appendingPathComponent(ProjectStore.filename).standardizedFileURL
          .resolvingSymlinksInPath()
      else { throw PrintroomError.invalid("请为设置副本选择不同文件名，不能覆盖当前项目") }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(project).write(to: url, options: .atomic)
      errorMessage = nil
    } catch { errorMessage = error.localizedDescription }
  }
  func restoreBackupPanel() {
    guard folder != nil else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.title = "恢复本卷调色设置副本"
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do { try restoreBackup(data: Data(contentsOf: url)) } catch {
      errorMessage = error.localizedDescription
    }
  }
  func restoreBackup(data: Data) throws {
    guard let folder, let previous = project else { throw PrintroomError.invalid("请先打开对应胶卷") }
    let backup = try ProjectStore.decodeSnapshot(data)
    let urls = backup.frames.filter { $0.crop?.geometryVersion == 1 }
      .map { folder.appendingPathComponent($0.filename) }
      .filter { FileManager.default.fileExists(atPath: $0.path) }
    if prepareGeometryIfNeeded(urls, then: {
      do { try self.restoreBackup(data: data) } catch { self.errorMessage = error.localizedDescription }
    }) { return }
    var next = try ProjectStore.open(folder: folder, preferredFile: nil)
    guard next.id == backup.id else { throw PrintroomError.invalid("设置副本属于另一卷底片") }
    for i in next.frames.indices {
      if let source = backup.frames.first(where: { $0.id == next.frames[i].id }) {
        next.frames[i].isExcluded = source.isExcluded
        next.frames[i].adjustments = source.adjustments
        next.frames[i].orientation = source.orientation
        next.frames[i].crop = source.crop
        if let crop = source.crop, crop.geometryVersion == 1, !next.frames[i].isMissing,
          let metadata = try? geometryMetadata(folder.appendingPathComponent(next.frames[i].filename))
        {
          next.frames[i].crop = try crop.sourceCoordinates(sourceWidth: metadata.width,
            sourceHeight: metadata.height, orientation: source.orientation)
        }
      }
    }
    next.exportSettings = backup.exportSettings
    next.name = backup.name
    next.sprocketWhitening = backup.sprocketWhitening
    next.calibration = backup.calibration
    next.calibrationNeedsReview = false
    try ProjectStore.save(next, folder: folder)
    cancelSampling()
    isCropping = false
    cropDraft = nil
    sampling = false
    previewImage = nil
    cropViewportToken += 1
    registerUndo(old: previous, name: "恢复设置副本")
    project = next
    dirty = false
    saveFailure = false
    errorMessage = nil
    render()
    refreshThumbnails(changedFrom: previous, to: next)
  }
  var rollName: String { project?.name ?? folder?.lastPathComponent ?? "Printroom" }

  func nameNewRollIfNeeded() {
    guard let id = newRollNamingID, project?.id == id else { return }
    newRollNamingID = nil
    renameRollPanel()
  }

  func openRollFolderInFinder() {
    guard let folder else { return }
    if !NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path) {
      errorMessage = "无法在 Finder 中打开底片文件夹。"
    }
  }

  func requestSwitchFilmType(to newType: FilmType) {
    guard let current = project, current.filmType != newType,
      !isExporting, !isLoading, !isCropping, !isAutoCropping else { return }
    stopTimingKey()
    endAdjustment()
    guard hasCalibrationOrEdits else {
      commitSwitchFilmType(to: newType)
      return
    }
    let alert = NSAlert()
    alert.messageText = "将重置所有照片，是否切换？"
    alert.informativeText = ""
    alert.alertStyle = .warning
    alert.addButton(withTitle: "切换")
    alert.addButton(withTitle: "取消")
    let complete: (NSApplication.ModalResponse) -> Void = { [weak self] response in
      guard response == .alertFirstButtonReturn else { return }
      self?.commitSwitchFilmType(to: newType)
    }
    if let window = NSApp.keyWindow { alert.beginSheetModal(for: window, completionHandler: complete) }
    else { complete(alert.runModal()) }
  }

  func commitSwitchFilmType(to newType: FilmType) {
    guard let old = project, old.filmType != newType else { return }
    stopTimingKey()
    endAdjustment()
    cancelSampling()
    cancelRollTiming()
    cancelReversalAutoWhite()
    cancelReversalAutoExposure()
    cancelAutoCrop()
    sampling = false
    let cmos = old.filmType == .reversal ? old.reversalCalibration.cmosMatrix : old.calibration.cmosMatrix
    var next = old
    next.filmType = newType
    var negCal = FilmCalibration()
    negCal.cmosMatrix = cmos
    negCal.sampledCMOSMatrix = cmos
    negCal.matrix = .ledLightSource
    negCal.sampledDensityMatrix = .ledLightSource
    next.calibration = negCal
    var revCal = ReversalCalibration()
    revCal.cmosMatrix = cmos
    revCal.sampledCMOSMatrix = cmos
    next.reversalCalibration = revCal
    next.sprocketWhitening = .init()
    for index in next.frames.indices {
      next.frames[index].adjustments = .init()
      next.frames[index].reversalAdjustments = .init()
    }
    registerUndo(old: old, name: "切换为\(newType.label)")
    snapshot = nil
    project = next
    presentationCache.clear()
    stage = .final
    dirty = true
    render()
    refreshThumbnails()
    scheduleSave(immediate: true)
  }

  func renameRollPanel(recent: RecentRoll? = nil) {
    guard let target = recent?.url ?? folder else { return }
    NSApp.keyWindow?.makeFirstResponder(nil)
    stopTimingKey()
    endAdjustment()
    let isCurrent = folder?.standardizedFileURL.resolvingSymlinksInPath() == target.standardizedFileURL.resolvingSymlinksInPath()
    do {
      let original = try isCurrent ? project : ProjectStore.open(folder: target)
      guard let original else { return }
      let dialog = NSAlert()
      dialog.messageText = "胶卷设置"
      let container = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 64))
      let field = NSTextField(string: original.name ?? "")
      field.placeholderString = target.lastPathComponent
      field.frame = NSRect(x: 0, y: 36, width: 360, height: 24)
      let typeLabel = NSTextField(labelWithString: "胶片类型")
      typeLabel.font = .systemFont(ofSize: 12)
      typeLabel.frame = NSRect(x: 0, y: 5, width: 64, height: 20)
      let segmented = NSSegmentedControl(
        labels: FilmType.allCases.map(\.label),
        trackingMode: .selectOne,
        target: nil,
        action: nil)
      segmented.selectedSegment = original.filmType == .reversal ? 1 : 0
      segmented.frame = NSRect(x: 70, y: 2, width: 160, height: 26)
      container.addSubview(field)
      container.addSubview(typeLabel)
      container.addSubview(segmented)
      dialog.accessoryView = container
      dialog.addButton(withTitle: "保存")
      dialog.addButton(withTitle: "取消")
      dialog.window.initialFirstResponder = field
      let complete: (NSApplication.ModalResponse) -> Void = { [weak self] response in
        guard response == .alertFirstButtonReturn, let self else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String? = text.isEmpty ? nil : text
        let chosenType: FilmType = segmented.selectedSegment == 1 ? .reversal : .negative
        if isCurrent {
          guard self.project?.id == original.id else { return }
          self.project?.name = name
          self.dirty = true
          if self.flushSave() { self.recentRolls?.updateName(folder: target, name: name) }
          if chosenType != self.filmType {
            DispatchQueue.main.async { [weak self] in
              self?.requestSwitchFilmType(to: chosenType)
            }
          }
        } else {
          do {
            var updated = original
            updated.name = name
            if updated.filmType != chosenType {
              let cmos = updated.filmType == .reversal ? updated.reversalCalibration.cmosMatrix : updated.calibration.cmosMatrix
              updated.filmType = chosenType
              var negCal = FilmCalibration(); negCal.cmosMatrix = cmos; negCal.sampledCMOSMatrix = cmos
              negCal.matrix = .ledLightSource; negCal.sampledDensityMatrix = .ledLightSource
              updated.calibration = negCal
              var revCal = ReversalCalibration(); revCal.cmosMatrix = cmos; revCal.sampledCMOSMatrix = cmos
              updated.reversalCalibration = revCal
              updated.sprocketWhitening = .init()
              for idx in updated.frames.indices {
                updated.frames[idx].adjustments = .init()
                updated.frames[idx].reversalAdjustments = .init()
              }
            }
            _ = try ProjectStore.save(updated, folder: target)
            self.recentRolls?.updateName(folder: target, name: name)
          } catch { self.errorMessage = error.localizedDescription }
        }
      }
      if let window = NSApp.keyWindow { dialog.beginSheetModal(for: window, completionHandler: complete) }
      else { complete(dialog.runModal()) }
    } catch { errorMessage = error.localizedDescription }
  }

  func relocatePanel(_ frameID: UUID) {
    guard let frame = project?.frames.first(where: { $0.id == frameID }), frame.isMissing else { return }
    let panel = NSOpenPanel()
    panel.title = "重新定位 \(frame.filename) · 选择本卷中的 TIFF 或 RAW"
    panel.allowedContentTypes = SourceImageIO.supportedContentTypes
    panel.directoryURL = folder
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    relocate(frameID, to: url)
  }
  func relocate(_ frameID: UUID, to url: URL) {
    guard let previous = project, let capturedFolder = folder else { return }
    cancelGeometryPreparation()
    if SourceImageIO.isRAW(url) {
      let encoded = geometryProjectSnapshot(previous)
      let token = UUID()
      geometryPreparationToken = token
      isPreparingGeometry = true
      geometryPreparationTask = Task {
        defer {
          if geometryPreparationToken == token {
            isPreparingGeometry = false
            geometryPreparationTask = nil
          }
        }
        do {
          let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let next = try ProjectStore.relocate(previous, frameID: frameID, to: url, folder: capturedFolder)
            try Task.checkCancellation()
            return next
          }
          let next = try await withTaskCancellationHandler {
            try await worker.value
          } onCancel: { worker.cancel() }
          try Task.checkCancellation()
          guard geometryPreparationToken == token, folder == capturedFolder,
            project.flatMap({ geometryProjectSnapshot($0) }) == encoded else { return }
          finishRelocation(previous: previous, next: next, frameID: frameID)
        } catch {
          guard !Task.isCancelled, geometryPreparationToken == token, folder == capturedFolder else { return }
          errorMessage = error.localizedDescription
        }
      }
    } else {
      do {
        let next = try ProjectStore.relocate(previous, frameID: frameID, to: url, folder: capturedFolder)
        finishRelocation(previous: previous, next: next, frameID: frameID)
      } catch { errorMessage = error.localizedDescription }
    }
  }
  func finishRelocation(previous: RollProject, next: RollProject, frameID: UUID) {
    registerUndo(old: previous, name: "重新定位照片")
    project = next
    dirty = true
    selection = SelectionState()
    selection.click(frameID, ordered: next.frames.filter { !$0.isMissing }.map(\.id))
    project?.lastActiveFrameID = frameID
    loadActive()
    refreshThumbnails()
    scheduleSave(immediate: true)
  }
}
