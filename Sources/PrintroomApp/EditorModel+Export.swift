import AppKit
import ImageIO
import PrintroomCore
import SwiftUI
import UniformTypeIdentifiers

extension EditorModel {
  func exportPanel() {
    guard let project, let frame = activeFrame, folder != nil, !isExporting, !isCropping else { return }
    showExportPanel(project: project, targets: [frame.id])
  }
  func batchExportPanel(allFrames: Bool) {
    guard let project, !isExporting, !isCropping else { return }
    let targets = allFrames ? Set(project.frames.map(\.id)) : selection.selectedFrameIDs
    guard !targets.isEmpty else { return }
    showExportPanel(project: project, targets: targets)
  }
  func showExportPanel(project: RollProject, targets: Set<UUID>) {
    guard !showExportDialog else { return }
    guard project.frames.contains(where: { targets.contains($0.id) && !$0.isExcluded }) else {
      errorMessage = "所选照片均已排除，没有可导出的照片。"
      return
    }
    let options = ExportOptionsView(settings: project.exportSettings, filenamePrefix: rollName)
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil else { return }
    let dialog = ExportDialogController(options: options, start: { [weak self] in
      guard let self, self.project?.id == project.id, !self.isExporting,
        options.isValid, let directory = options.destinationURL else { return }
      self.setExportSettings(options.settings)
      guard self.flushSave() else {
        self.exportDialog?.finish(message: "导出失败：设置未保存", detail: self.errorMessage)
        self.errorMessage = nil
        return
      }
      self.startExport(targetIDs: targets, directory: directory, filenamePrefix: options.filenamePrefix)
    }, cancel: { [weak self] in self?.cancelExport() }, close: { [weak self] in
      self?.showExportDialog = false
      self?.exportDialog = nil
    })
    exportDialog = dialog
    showExportDialog = true
    dialog.present(on: window)
  }

  func startExport(targetIDs: Set<UUID>, directory: URL, explicitDestination: URL? = nil, filenamePrefix: String? = nil) {
    guard let project, let assets, !isExporting else { return }
    do {
      // Captures targets, TIFF identities, calibration and edits; RAW pixels are read at export time.
      let request = try ExportRequest(project: project, targetIDs: targetIDs,
        destinationDirectory: directory, explicitDestination: explicitDestination, filenamePrefix: filenamePrefix)
      exportGeneration = UUID()
      let generation = exportGeneration
      isExporting = true
      exportProgress = 0
      exportDetail = "准备导出 \(request.frames.count) 张"
      exportSummary = nil
      exportDialog?.showProgress(fraction: 0, detail: exportDetail)
      exportTask = Task {
        do {
          let summary = try await exportEngine.run(request, lut: assets.lut, p3Profile: assets.profile, fujifilmLUT: assets.fujifilmLUT) { progress in
            Task { @MainActor [weak self] in
              guard let self, self.exportGeneration == generation, self.isExporting,
                progress.fraction >= self.exportProgress else { return }
              self.exportProgress = progress.fraction
              self.exportDetail = "\(progress.processedCount)/\(progress.totalCount)"
              self.exportDialog?.showProgress(fraction: progress.fraction, detail: self.exportDetail)
            }
          }
          exportSummary = summary
          if summary.wasCancelled {
            exportDetail = "导出已取消 · 已完成 \(summary.completedCount) 张"
          } else if summary.failedCount > 0 {
            exportDetail = "导出失败 · 成功 \(summary.completedCount) 张，失败 \(summary.failedCount) 张"
          } else {
            exportDetail = "导出成功 · \(summary.completedCount) 张"
          }
          exportDialog?.finish(message: exportDetail,
            detail: summary.results.compactMap(\.error).first)
        } catch {
          exportDetail = "导出失败"
          if let exportDialog { exportDialog.finish(message: exportDetail, detail: error.localizedDescription) }
          else { errorMessage = error.localizedDescription }
        }
        isExporting = false
      }
    } catch {
      exportDetail = "导出失败"
      if let exportDialog { exportDialog.finish(message: exportDetail, detail: error.localizedDescription) }
      else { errorMessage = error.localizedDescription }
    }
  }
  func cancelExport() {
    exportTask?.cancel()
    exportDetail = "正在取消…"
    exportDialog?.showProgress(fraction: exportProgress, detail: exportDetail)
  }
  func setExportSettings(_ settings: ProjectExportSettings) {
    guard project != nil, exportSettings != settings else { return }
    project?.exportSettings = settings
    dirty = true
    scheduleSave(immediate: true)
  }
}
