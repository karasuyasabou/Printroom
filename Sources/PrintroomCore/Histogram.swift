import Foundation

public struct HistogramChannel: Equatable, Sendable {
  public fileprivate(set) var bins = [UInt64](repeating: 0, count: 256)
  public fileprivate(set) var belowRange: UInt64 = 0
  public fileprivate(set) var aboveRange: UInt64 = 0
  public fileprivate(set) var nonFinite: UInt64 = 0
  public fileprivate(set) var blackEndpoint: UInt64 = 0
  public fileprivate(set) var whiteEndpoint: UInt64 = 0
  /// Finite values at/beyond the diagnostic/export range. Non-finite values are separate.
  public var blackClipped: UInt64 { belowRange + blackEndpoint }
  public var whiteClipped: UInt64 { aboveRange + whiteEndpoint }
}

public struct HistogramStatistics: Equatable, Sendable {
  public let channels: [HistogramChannel]
  public let stage: PipelineStage
  public let pixelCount: Int
  public let sampleCount: Int
  public let domainMax: Float
  public var isApproximate: Bool { sampleCount != pixelCount }
  public let isPreview: Bool
  public var unit: String {
    switch stage {
    case .l0, .l1, .l2: "线性透射率（0–1）"
    case .d0, .d1, .d2, .d3:
      domainMax != 1 ? "物理光密度（0–\(String(format: "%.1f", domainMax)) D）" : "归一化密度 N（CV / 1024）"
    case .final: "P3-D65 Gamma 2.6 编码值（0–1）"
    }
  }

  /// Whole buffer statistics before presentation color management. Caller must supply the whole
  /// photograph (possibly a preview), never a visible viewport or source tile. In-range [0,domainMax] samples
  /// use min(255, floor((value/domainMax)*256)); finite outliers and nonfinite values are reported separately,
  /// never folded into edge bins. Pixel values are not clipped or otherwise changed.
  public static func compute(
    _ buffer: PixelBuffer, stage: PipelineStage, isPreview: Bool = true,
    domainMax: Float = 1.0,
    cancelled: @Sendable () -> Bool = { false }
  ) throws -> HistogramStatistics {
    guard buffer.width > 0, buffer.height > 0, buffer.width <= Int.max / buffer.height,
      buffer.width * buffer.height == buffer.pixels.count,
      domainMax.isFinite, domainMax > 0
    else { throw PrintroomError.invalid("直方图像素缓冲区尺寸无效") }
    if cancelled() { throw CancellationError() }
    var channels = [HistogramChannel(), HistogramChannel(), HistogramChannel()]
    for (index, pixel) in buffer.pixels.enumerated() {
      if index % 4096 == 0, cancelled() { throw CancellationError() }
      for channel in 0..<3 {
        let value = pixel[channel]
        if !value.isFinite { channels[channel].nonFinite += 1 }
        else if value < 0 { channels[channel].belowRange += 1 }
        else if value > domainMax { channels[channel].aboveRange += 1 }
        else {
          if value == 0 { channels[channel].blackEndpoint += 1 }
          if value == domainMax { channels[channel].whiteEndpoint += 1 }
          let scaled = domainMax == 1 ? value : value / domainMax
          channels[channel].bins[min(255, Int(scaled * 256))] += 1
        }
      }
    }
    if cancelled() { throw CancellationError() }
    return Self(channels: channels, stage: stage, pixelCount: buffer.pixels.count,
                sampleCount: buffer.pixels.count, domainMax: domainMax,
                isPreview: isPreview)
  }

  /// Deterministic whole-image grid: one sample per 4×4 cell for large previews.
  /// Counts describe actual samples, never extrapolated full-image counts.
  public static func computePreview(
    _ buffer: PixelBuffer, stage: PipelineStage,
    domainMax: Float = 1.0,
    cancelled: @Sendable () -> Bool = { false }
  ) throws -> HistogramStatistics {
    guard buffer.width > 0, buffer.height > 0, buffer.width <= Int.max / buffer.height,
      buffer.width * buffer.height == buffer.pixels.count,
      domainMax.isFinite, domainMax > 0
    else { throw PrintroomError.invalid("直方图像素缓冲区尺寸无效") }
    guard buffer.pixels.count > 131_072 else {
      return try compute(buffer, stage: stage, domainMax: domainMax, cancelled: cancelled)
    }
    let width = (buffer.width - 1) / 4 + 1
    let height = (buffer.height - 1) / 4 + 1
    var sampled = PixelBuffer(width: width, height: height,
      pixels: [])
    sampled.pixels.reserveCapacity(width * height)
    for y in stride(from: 0, to: buffer.height, by: 4) {
      if cancelled() { throw CancellationError() }
      let row = min(y + 2, buffer.height - 1) * buffer.width
      for x in stride(from: 0, to: buffer.width, by: 4) {
        sampled.pixels.append(buffer.pixels[row + min(x + 2, buffer.width - 1)])
      }
    }
    let result = try compute(sampled, stage: stage, domainMax: domainMax, cancelled: cancelled)
    return Self(channels: result.channels, stage: stage, pixelCount: buffer.pixels.count,
      sampleCount: result.sampleCount, domainMax: domainMax, isPreview: true)
  }
}
