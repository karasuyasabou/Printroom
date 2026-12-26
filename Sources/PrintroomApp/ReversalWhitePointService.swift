import Foundation
import PrintroomCore

struct ReversalAutoWhiteResult: Sendable {
  let calibration: ReversalCalibration
  let sources: [SourceStamp]
}

struct ReversalAutoExposureResult: Sendable {
  let exposures: [UUID: Float]
  let sources: [SourceStamp]
}

enum ReversalWhitePointService {
  static func run(
    project: RollProject, folder: URL,
    progress: @escaping @Sendable (String) async -> Void
  ) async throws -> ReversalAutoWhiteResult {
    let worker = Task.detached(priority: .userInitiated) {
      guard project.reversalCalibration.hasBorder else {
        throw PrintroomError.invalid("请先框选未曝光片基后再进行白色对齐。")
      }
      let frames = project.frames.filter { !$0.isMissing && !$0.isExcluded }
      guard !frames.isEmpty else {
        throw PrintroomError.invalid("胶卷没有可用照片，无法进行白色对齐。")
      }
      guard frames.allSatisfy({ $0.crop != nil }) else {
        throw PrintroomError.invalid("请先完成整卷裁剪后再进行白色对齐，避免边缘杂光干扰。")
      }
      var sources: [SourceStamp] = []
      var whiteBuffers: [PixelBuffer] = []
      whiteBuffers.reserveCapacity(frames.count)

      for (i, frame) in frames.enumerated() {
        try Task.checkCancellation()
        await progress("分析 \(i + 1)/\(frames.count)")
        let url = folder.appendingPathComponent(frame.filename)
        let stamp = try SourceStamp(url: url)
        let meta = try SourceImageIO.metadata(url: url)
        guard let crop = frame.crop else {
          throw PrintroomError.invalid("请先完成整卷裁剪后再进行白色对齐，避免边缘杂光干扰。")
        }
        let image = try SourceImageIO.readPreview(url: url, maxDimension: 1600)
        let geometry = try CropGeometry(
          crop: crop, sourceWidth: meta.width, sourceHeight: meta.height, orientation: frame.orientation)
        let cropped = try geometry.render(
          image.preview(maxDimension: 1600), maxDimension: 1600, cancelled: { Task.isCancelled })
        guard try SourceStamp(url: url) == stamp else {
          throw PrintroomError.invalid("分析期间照片已改变，请重新分析。")
        }
        sources.append(stamp)
        whiteBuffers.append(trimMargins(cropped, fractionX: 0.03, fractionY: 0.03))
      }

      try Task.checkCancellation()
      await progress("正在计算…")
      let dMin = try ReversalPipeline.estimateAutoWhitePoint(
        whiteBuffers, cmosMatrix: project.reversalCalibration.cmosMatrix)
      let calibration = try ReversalPipeline.applyWhitePointDensity(
        dMin, calibration: project.reversalCalibration)

      for stamp in sources where try SourceStamp(url: stamp.url) != stamp {
        throw PrintroomError.invalid("分析期间照片已改变，请重新分析。")
      }
      return ReversalAutoWhiteResult(calibration: calibration, sources: sources)
    }
    return try await withTaskCancellationHandler(
      operation: { try await worker.value },
      onCancel: { worker.cancel() })
  }

  private static func trimMargins(_ buffer: PixelBuffer, fractionX: Double, fractionY: Double) -> PixelBuffer {
    let w = buffer.width, h = buffer.height
    let mx = Int(Double(w) * fractionX)
    let my = Int(Double(h) * fractionY)
    let outW = w - 2 * mx
    let outH = h - 2 * my
    guard outW >= 8, outH >= 8 else { return buffer }
    var pixels: [SIMD4<Float>] = []
    pixels.reserveCapacity(outW * outH)
    for y in my..<(my + outH) {
      let row = y * w
      pixels.append(contentsOf: buffer.pixels[(row + mx)..<(row + mx + outW)])
    }
    return PixelBuffer(width: outW, height: outH, pixels: pixels)
  }
}

enum ReversalAutoExposureService {
  static func run(
    project: RollProject, folder: URL,
    progress: @escaping @Sendable (String) async -> Void
  ) async throws -> ReversalAutoExposureResult {
    let worker = Task.detached(priority: .userInitiated) {
      guard project.reversalCalibration.isCalibrated else {
        throw PrintroomError.invalid("请先完成片基与白色校准后再进行自动曝光。")
      }
      let frames = project.frames.filter { !$0.isMissing && !$0.isExcluded }
      guard !frames.isEmpty else {
        throw PrintroomError.invalid("胶卷没有可用照片，无法进行自动曝光。")
      }
      guard frames.allSatisfy({ $0.crop != nil }) else {
        throw PrintroomError.invalid("请先完成整卷裁剪后再进行自动曝光，避免边缘杂光干扰。")
      }
      var sources: [SourceStamp] = []
      var exposures: [UUID: Float] = [:]
      sources.reserveCapacity(frames.count)
      exposures.reserveCapacity(frames.count)

      for (i, frame) in frames.enumerated() {
        try Task.checkCancellation()
        await progress("分析 \(i + 1)/\(frames.count)")
        let url = folder.appendingPathComponent(frame.filename)
        let stamp = try SourceStamp(url: url)
        let meta = try SourceImageIO.metadata(url: url)
        guard let crop = frame.crop else {
          throw PrintroomError.invalid("请先完成整卷裁剪后再进行自动曝光，避免边缘杂光干扰。")
        }
        let image = try SourceImageIO.readPreview(url: url, maxDimension: 1600)
        let geometry = try CropGeometry(
          crop: crop, sourceWidth: meta.width, sourceHeight: meta.height, orientation: frame.orientation)
        let cropped = try geometry.render(
          image.preview(maxDimension: 1600), maxDimension: 1600, cancelled: { Task.isCancelled })
        let exposure = try ReversalPipeline.automaticExposure(
          cropped, calibration: project.reversalCalibration, adjustments: frame.reversalAdjustments)
        guard try SourceStamp(url: url) == stamp else {
          throw PrintroomError.invalid("分析期间照片已改变，请重新分析。")
        }
        sources.append(stamp)
        exposures[frame.id] = exposure
      }

      for stamp in sources where try SourceStamp(url: stamp.url) != stamp {
        throw PrintroomError.invalid("分析期间照片已改变，请重新分析。")
      }
      return ReversalAutoExposureResult(exposures: exposures, sources: sources)
    }
    return try await withTaskCancellationHandler(
      operation: { try await worker.value },
      onCancel: { worker.cancel() })
  }
}
