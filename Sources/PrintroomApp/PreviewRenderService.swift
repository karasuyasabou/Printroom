import CoreGraphics
import Foundation
import PrintroomCore

struct RenderedPreview: Sendable {
  let pixels: PixelBuffer
  let image: CGImage
  var histogram: HistogramStatistics? = nil
}

/// Serializes one interactive render lane, including UInt16 display preparation.
/// A cancelled queued request exits before allocating Metal buffers. The GPU's
/// already submitted command completes, then its stale result is discarded.
actor PreviewRenderService {
  private var pipeline: MetalPipeline?
  private var session: MetalPipeline.Session?
  private struct GeometryKey: Equatable {
    let source: UUID
    let crop: FrameCrop
    let orientation: FrameOrientation
    let width: Int
    let height: Int
  }
  private var geometryKey: GeometryKey?
  private var geometryInput: PixelBuffer?
  private var geometryIdentity = UUID()
  func render(
    _ input: PixelBuffer, calibration: FilmCalibration, adjustments: FrameAdjustments,
    assets: AppAssets, stage: PipelineStage = .final, original: Bool = false,
    orientation: FrameOrientation = .identity, inputIdentity: UUID? = nil,
    crop: FrameCrop? = nil, sourceWidth: Int? = nil, sourceHeight: Int? = nil,
    includeHistogram: Bool = false, histogramStage: PipelineStage? = nil,
    histogramCrop: FrameCrop? = nil,
    sprocketWhitening: SprocketWhiteningSettings = .init(), protectedCrop: FrameCrop? = nil,
    filmType: FilmType = .negative,
    reversalCalibration: ReversalCalibration = .init(),
    reversalAdjustments: ReversalFrameAdjustments = .init()
  ) throws -> RenderedPreview {
    try autoreleasepool {
      try Task.checkCancellation()
      if pipeline !== assets.gpu || session == nil {
        pipeline = assets.gpu
        session = assets.gpu.makeSession()
      }
      var prepared = input
      var preparedIdentity = inputIdentity
      if let crop {
        let width = sourceWidth ?? input.width, height = sourceHeight ?? input.height
        let key = inputIdentity.map { GeometryKey(source: $0, crop: crop,
          orientation: orientation, width: width, height: height) }
        if let key, key == geometryKey, let cached = geometryInput {
          prepared = cached
        } else {
          let geometry = try CropGeometry(crop: crop, sourceWidth: width,
            sourceHeight: height, orientation: orientation)
          prepared = try geometry.render(input, maxDimension: max(input.width, input.height),
            cancelled: { Task.isCancelled })
          geometryKey = key
          geometryInput = key == nil ? nil : prepared
          geometryIdentity = UUID()
        }
        preparedIdentity = key == nil ? nil : geometryIdentity
      } else {
        geometryKey = nil
        geometryInput = nil
      }
      let whitening: SprocketWhiteningContext?
      if filmType == .negative, crop == nil, sprocketWhitening.enabled, calibration.isCalibrated, let protectedCrop {
        whitening = try SprocketWhiteningContext(settings: sprocketWhitening, protectedCrop: protectedCrop,
          sourceWidth: sourceWidth ?? input.width, sourceHeight: sourceHeight ?? input.height,
          renderWidth: input.width, renderHeight: input.height)
      } else { whitening = nil }
      let output: PixelBuffer
      if original {
        output = prepared
      } else if filmType == .reversal {
        output = try session!.renderReversal(
          prepared, calibration: reversalCalibration, adjustments: reversalAdjustments,
          stage: stage, inputIdentity: preparedIdentity)
      } else {
        output = try session!.render(
          prepared, calibration: calibration, adjustments: adjustments, lut: assets.lut(for: adjustments.cineonLogLUT), stage: stage,
          inputIdentity: preparedIdentity, sprocketWhitening: whitening)
      }
      try Task.checkCancellation()
      let oriented = crop == nil
        ? try orientation.transform(output, cancelled: { Task.isCancelled }) : output
      try Task.checkCancellation()
      let isDensityStage = stage == .d0 || stage == .d1 || stage == .d2 || stage == .d3
      let diagnosticScale: Float = (filmType == .reversal && isDensityStage) ? reversalHistogramMaxDensity : 1.0
      let image = try PerformanceTrace.measure("preview.display_prepare") { try DisplayImage.make(
        oriented, profile: assets.profile, diagnostic: stage != .final, original: original,
        diagnosticScale: diagnosticScale) }
      try Task.checkCancellation()
      var histogram: HistogramStatistics?
      if includeHistogram && !original {
        let statisticsStage = histogramStage ?? stage
        let isHistDensity = statisticsStage == .d0 || statisticsStage == .d1 || statisticsStage == .d2 || statisticsStage == .d3
        let domainMax: Float = (filmType == .reversal && isHistDensity) ? reversalHistogramMaxDensity : 1.0
        let statisticsPixels: PixelBuffer
        // A hidden display crop must not expand the histogram's saved region.
        if let histogramCrop, histogramCrop != crop {
          let geometry = try CropGeometry(crop: histogramCrop,
            sourceWidth: sourceWidth ?? input.width, sourceHeight: sourceHeight ?? input.height,
            orientation: orientation)
          let statisticsInput = try geometry.render(input,
            maxDimension: max(input.width, input.height), cancelled: { Task.isCancelled })
          if filmType == .reversal {
            statisticsPixels = try session!.renderReversal(statisticsInput,
              calibration: reversalCalibration, adjustments: reversalAdjustments,
              stage: statisticsStage)
          } else {
            statisticsPixels = try session!.render(statisticsInput,
              calibration: calibration, adjustments: adjustments,
              lut: assets.lut(for: adjustments.cineonLogLUT), stage: statisticsStage)
          }
        } else if statisticsStage == stage {
          statisticsPixels = oriented
        } else {
          let statisticsOutput: PixelBuffer
          if filmType == .reversal {
            statisticsOutput = try session!.renderReversal(
              prepared, calibration: reversalCalibration, adjustments: reversalAdjustments,
              stage: statisticsStage, inputIdentity: preparedIdentity)
          } else {
            statisticsOutput = try session!.render(
              prepared, calibration: calibration, adjustments: adjustments,
              lut: assets.lut(for: adjustments.cineonLogLUT), stage: statisticsStage,
              inputIdentity: preparedIdentity, sprocketWhitening: whitening)
          }
          statisticsPixels = crop == nil
            ? try orientation.transform(statisticsOutput, cancelled: { Task.isCancelled }) : statisticsOutput
        }
        histogram = try HistogramStatistics.computePreview(statisticsPixels, stage: statisticsStage,
          domainMax: domainMax, cancelled: { Task.isCancelled })
      }
      return RenderedPreview(pixels: oriented, image: image, histogram: histogram)
    }
  }
}
