#if canImport(Metal)
import Foundation
@preconcurrency import Metal

/// The same normalized-density contract as PipelineReference; no color conversion.
public final class MetalPipeline: @unchecked Sendable {
  private let device: MTLDevice
  private let queue: MTLCommandQueue
  private let state: MTLComputePipelineState
  private let reversalState: MTLComputePipelineState
  private let whiteningState: MTLComputePipelineState
  private let defaultSession: Session
  public var deviceName: String { device.name }

  public init() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
      throw PrintroomError.invalid("此设备无法创建 Metal 上下文")
    }
    let options = MTLCompileOptions()
    if #available(macOS 15.0, *) {
      options.mathMode = .safe
    } else {
      options.fastMathEnabled = false
    }
    let library = try PerformanceTrace.measure("metal.library_compile") { try device.makeLibrary(source: Self.shader, options: options) }
    guard let function = library.makeFunction(name: "printroomPipeline") else {
      throw PrintroomError.invalid("Metal 管线函数缺失")
    }
    let state = try device.makeComputePipelineState(function: function)
    guard let reversal = library.makeFunction(name: "printroomReversalPipeline") else {
      throw PrintroomError.invalid("Metal 反转片管线函数缺失")
    }
    let reversalState = try device.makeComputePipelineState(function: reversal)
    guard let whitening = library.makeFunction(name: "printroomSprocketWhitening") else {
      throw PrintroomError.invalid("Metal 齿孔合成函数缺失")
    }
    let whiteningState = try device.makeComputePipelineState(function: whitening)
    self.device = device
    self.queue = queue
    self.state = state
    self.reversalState = reversalState
    self.whiteningState = whiteningState
    self.defaultSession = Session(device: device, queue: queue, state: state,
      reversalState: reversalState, whiteningState: whiteningState)
  }

  /// A lane owns its buffers, so main preview, thumbnails and ROI do not evict
  /// each other's cached source or wait for each other's CPU-side render lock.
  public func makeSession() -> Session {
    Session(device: device, queue: queue, state: state,
      reversalState: reversalState, whiteningState: whiteningState)
  }

  /// Existing export callers keep the full pipeline and reuse bounded buffers.
  public func render(
    _ input: PixelBuffer, calibration: FilmCalibration, adjustments: FrameAdjustments, lut: CubeLUT,
    stage: PipelineStage = .final, sprocketWhitening: SprocketWhiteningContext? = nil
  ) throws -> PixelBuffer {
    try defaultSession.render(
      input, calibration: calibration, adjustments: adjustments, lut: lut, stage: stage,
      sprocketWhitening: sprocketWhitening)
  }

  public func renderReversal(
    _ input: PixelBuffer, calibration: ReversalCalibration, adjustments: ReversalFrameAdjustments,
    stage: PipelineStage = .final
  ) throws -> PixelBuffer {
    try defaultSession.renderReversal(
      input, calibration: calibration, adjustments: adjustments, stage: stage)
  }

  public final class Session: @unchecked Sendable {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let state: MTLComputePipelineState
    private let reversalState: MTLComputePipelineState
    private let whiteningState: MTLComputePipelineState
    private let lock = NSLock()
    // At most one source, result and D1 per lane, each capped at 40 MiB retained.
    // Larger pixel buffers are supported but their buffers are released after use.
    private static let retainedPixelByteLimit = 1600 * 1600 * MemoryLayout<SIMD4<Float>>.stride
    private var source, destination, density, table: MTLBuffer?
    private var cachedSource: SourceKey?
    private var cachedDensity: DensityKey?
    private var cachedReversalDensity: ReversalDensityKey?
    private var cachedLUT: CubeLUT?
    private var counters = Statistics()

    public struct Statistics: Sendable {
      public fileprivate(set) var bufferAllocations = 0
      public fileprivate(set) var sourceUploads = 0
      public fileprivate(set) var lutUploads = 0
      public fileprivate(set) var densityPasses = 0
      public fileprivate(set) var densityCacheHits = 0
      public fileprivate(set) var retainedPixelBytes = 0
    }
    public var statistics: Statistics {
      lock.withLock {
        var result = counters
        result.retainedPixelBytes = (source?.length ?? 0) + (destination?.length ?? 0) + (density?.length ?? 0)
        return result
      }
    }

    fileprivate init(device: MTLDevice, queue: MTLCommandQueue, state: MTLComputePipelineState,
      reversalState: MTLComputePipelineState, whiteningState: MTLComputePipelineState) {
      self.device = device
      self.queue = queue
      self.state = state
      self.reversalState = reversalState
      self.whiteningState = whiteningState
    }

    private struct SourceKey: Equatable {
      let identity: UUID
      let width, height: Int
    }
    private struct DensityKey: Equatable {
      let source: SourceKey
      let gain: SIMD3<Float>
      let matrix: PrintDensityMatrix
      let cmos: MatrixPreset
    }
    private struct ReversalDensityKey: Equatable {
      let source: SourceKey
      let cmos: MatrixPreset
      let rollOffsetD: SIMD3<Float>
      let fadeGain: SIMD3<Float>
    }

    /// inputIdentity names an immutable pixel revision, not a frame or a memory
    /// address. A caller must change it whenever samples change. With nil, input
    /// validation/upload runs every time and no source/D1 result is reused.
    public func render(
      _ input: PixelBuffer, calibration: FilmCalibration, adjustments: FrameAdjustments, lut: CubeLUT,
      stage: PipelineStage = .final, inputIdentity: UUID? = nil,
      sprocketWhitening: SprocketWhiteningContext? = nil
    ) throws -> PixelBuffer {
      try lock.withLock {
        try Pipeline.validate(adjustments)
        if stage == .final { try sprocketWhitening?.validate(input) }
        let (count, overflow) = input.width.multipliedReportingOverflow(by: input.height)
        guard input.width > 0, input.height > 0, !overflow,
          count == input.pixels.count, count <= Int(UInt32.max)
        else { throw PrintroomError.invalid("预览像素尺寸不匹配") }
        let key = inputIdentity.map { SourceKey(identity: $0, width: input.width, height: input.height) }
        let sourceIsCached = key != nil && key == cachedSource
        guard (sourceIsCached || input.pixels.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })),
          (0..<3).allSatisfy({
            calibration.gainRGB[$0].isFinite && calibration.gainRGB[$0] > 0
              && calibration.filmBaseOffsetCV[$0].isFinite
          })
        else { throw PrintroomError.invalid("管线输入包含非法值") }
        let bytes = count * MemoryLayout<SIMD4<Float>>.stride
        defer {
          if bytes > Self.retainedPixelByteLimit {
            source = nil
            destination = nil
            density = nil
            cachedSource = nil
            cachedDensity = nil
          }
        }
        if !sourceIsCached {
          // Invalidate before allocation: a later allocation failure must not
          // leave the old key pointing at a newly allocated, empty buffer.
          cachedSource = nil
          cachedDensity = nil
          cachedReversalDensity = nil
        }
        cachedReversalDensity = nil
        let uploadTrace = PerformanceTrace.begin()
        let src = try buffer(&source, length: bytes)
        let dst = try buffer(&destination, length: bytes)
        if !sourceIsCached {
          input.pixels.withUnsafeBytes { src.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
          cachedSource = key
          counters.sourceUploads += 1
        }
        let tableBytes = lut.values.count * MemoryLayout<SIMD4<Float>>.stride
        let lutBuffer = try buffer(&table, length: tableBytes)
        if cachedLUT?.size != lut.size || cachedLUT?.values != lut.values {
          lut.values.withUnsafeBytes {
            lutBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: tableBytes)
          }
          cachedLUT = lut
          counters.lutUploads += 1
        }
        PerformanceTrace.end("metal.buffer_allocate_upload", uploadTrace)
        let encodeTrace = PerformanceTrace.begin()
        let t = adjustments.timing
        let c = adjustments.contrast
        var params = Parameters(
          cmosR: calibration.cmosMatrix.coefficients.row(0),
          cmosG: calibration.cmosMatrix.coefficients.row(1),
          cmosB: calibration.cmosMatrix.coefficients.row(2),
          densityR: calibration.matrix.coefficients.row(0),
          densityG: calibration.matrix.coefficients.row(1),
          densityB: calibration.matrix.coefficients.row(2),
          gain: SIMD4(calibration.gainRGB, 0),
          offset: SIMD4(
            (calibration.filmBaseOffsetCV
              + SIMD3(Float(t.master + t.red), Float(t.master + t.green), Float(t.master + t.blue)))
              / 1024, 0), contrast: SIMD4(c.master * c.red, c.master * c.green, c.master * c.blue, 0),
          count: UInt32(count), stage: UInt32(stage.rawValue), lutSize: UInt32(lut.size),
          matrix: calibration.matrix.coefficients == .identity ? 0 : 1,
          cmos: calibration.cmosMatrix.coefficients == .identity ? 0 : 1, sourceStage: 0)
        let densityKey = key.flatMap { source in
          stage.rawValue >= PipelineStage.d1.rawValue
            ? DensityKey(source: source, gain: calibration.gainRGB, matrix: calibration.matrix, cmos: calibration.cmosMatrix) : nil
        }
        let d1Buffer = try densityKey.map { _ in try buffer(&density, length: bytes) }
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
        else { throw PrintroomError.invalid("Metal 命令创建失败") }
        encoder.setComputePipelineState(state)
        encoder.setBuffer(lutBuffer, offset: 0, index: 2)
        let w = min(state.maxTotalThreadsPerThreadgroup, 256)
        func encode(source: MTLBuffer, destination: MTLBuffer, parameters: inout Parameters) {
          encoder.setBuffer(source, offset: 0, index: 0)
          encoder.setBuffer(destination, offset: 0, index: 1)
          encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 3)
          encoder.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: 1, depth: 1))
        }
        var outputBuffer = dst
        var pendingDensity: DensityKey?
        if let densityKey, let d1 = d1Buffer {
          if cachedDensity != densityKey {
            cachedDensity = nil
            var prefix = params
            prefix.stage = UInt32(PipelineStage.d1.rawValue)
            encode(source: src, destination: d1, parameters: &prefix)
            encoder.memoryBarrier(resources: [d1])
            pendingDensity = densityKey
            counters.densityPasses += 1
          } else {
            counters.densityCacheHits += 1
          }
          if stage == .d1 {
            outputBuffer = d1
          } else {
            params.sourceStage = UInt32(PipelineStage.d1.rawValue)
            encode(source: d1, destination: dst, parameters: &params)
          }
        } else {
          encode(source: src, destination: dst, parameters: &params)
        }
        if stage == .final, calibration.isCalibrated, let whitening = sprocketWhitening, whitening.enabled {
          encoder.memoryBarrier(resources: [dst])
          encoder.setComputePipelineState(whiteningState)
          encoder.setBuffer(src, offset: 0, index: 0)
          encoder.setBuffer(dst, offset: 0, index: 1)
          var mask = WhiteningParameters(mapX: whitening.mapX, mapY: whitening.mapY,
            limits: SIMD4(whitening.threshold, SprocketWhiteningContext.transition,
              SprocketWhiteningContext.protectionMargin, 0), width: UInt32(input.width))
          encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 3)
          encoder.setBytes(&mask, length: MemoryLayout<WhiteningParameters>.stride, index: 4)
          encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: min(whiteningState.maxTotalThreadsPerThreadgroup, 256), height: 1, depth: 1))
        }
        encoder.endEncoding()
        PerformanceTrace.end("metal.command_encode", encodeTrace)
        let waitTrace = PerformanceTrace.begin()
        command.commit()
        command.waitUntilCompleted()
        PerformanceTrace.end("metal.submit_wait", waitTrace)
        if PerformanceTrace.enabled, command.gpuEndTime >= command.gpuStartTime {
          PerformanceTrace.observe("metal.gpu_execution", seconds: command.gpuEndTime - command.gpuStartTime)
        }
        if let error = command.error {
          cachedDensity = nil
          throw error
        }
        let readbackTrace = PerformanceTrace.begin()
        let output = Array(UnsafeBufferPointer(
          start: outputBuffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count), count: count))
        guard output.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
          cachedDensity = nil
          throw PrintroomError.invalid("Metal 计算产生非有限数值")
        }
        PerformanceTrace.end("metal.readback_validate", readbackTrace)
        if let pendingDensity { cachedDensity = pendingDensity }
        return PixelBuffer(width: input.width, height: input.height, pixels: output)
      }
    }

    public func renderReversal(
      _ input: PixelBuffer, calibration: ReversalCalibration, adjustments: ReversalFrameAdjustments,
      stage: PipelineStage = .final, inputIdentity: UUID? = nil
    ) throws -> PixelBuffer {
      try lock.withLock {
        try ReversalPipeline.validate(calibration)
        try ReversalPipeline.validate(adjustments)
        let (count, overflow) = input.width.multipliedReportingOverflow(by: input.height)
        guard input.width > 0, input.height > 0, !overflow,
          count == input.pixels.count, count <= Int(UInt32.max)
        else { throw PrintroomError.invalid("预览像素尺寸不匹配") }
        let key = inputIdentity.map { SourceKey(identity: $0, width: input.width, height: input.height) }
        let sourceIsCached = key != nil && key == cachedSource
        guard sourceIsCached || input.pixels.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
        else { throw PrintroomError.invalid("管线输入包含非法值") }
        let bytes = count * MemoryLayout<SIMD4<Float>>.stride
        defer {
          if bytes > Self.retainedPixelByteLimit {
            source = nil
            destination = nil
            density = nil
            cachedSource = nil
            cachedDensity = nil
            cachedReversalDensity = nil
          }
        }
        if !sourceIsCached {
          cachedSource = nil
          cachedDensity = nil
          cachedReversalDensity = nil
        }
        cachedDensity = nil
        let src = try buffer(&source, length: bytes)
        let dst = try buffer(&destination, length: bytes)
        if !sourceIsCached {
          input.pixels.withUnsafeBytes { src.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
          cachedSource = key
          counters.sourceUploads += 1
        }
        var params = ReversalParameters(
          cmosR: calibration.cmosMatrix.coefficients.row(0),
          cmosG: calibration.cmosMatrix.coefficients.row(1),
          cmosB: calibration.cmosMatrix.coefficients.row(2),
          rollOffsetD: SIMD4(calibration.rollOffsetD, 0),
          fadeGain: SIMD4(calibration.fadeGain, 0),
          frameOffsetD: SIMD4(adjustments.timingOffsetD, 0),
          contrast: adjustments.contrast,
          gammaView: calibration.gammaView,
          midGray: ReversalPipeline.midGrayDensity,
          blackTransmittance: ReversalPipeline.blackTransmittance(for: calibration),
          count: UInt32(count),
          stage: UInt32(stage.rawValue),
          cmos: calibration.cmosMatrix.coefficients == .identity ? 0 : 1,
          sourceStage: 0)
        let densityKey = key.flatMap { source in
          stage.rawValue >= PipelineStage.d1.rawValue
            ? ReversalDensityKey(source: source, cmos: calibration.cmosMatrix,
                rollOffsetD: calibration.rollOffsetD, fadeGain: calibration.fadeGain)
            : nil
        }
        let d1Buffer = try densityKey.map { _ in try buffer(&density, length: bytes) }
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
        else { throw PrintroomError.invalid("Metal 命令创建失败") }
        encoder.setComputePipelineState(reversalState)
        let w = min(reversalState.maxTotalThreadsPerThreadgroup, 256)
        func encode(source: MTLBuffer, destination: MTLBuffer, parameters: inout ReversalParameters) {
          encoder.setBuffer(source, offset: 0, index: 0)
          encoder.setBuffer(destination, offset: 0, index: 1)
          encoder.setBytes(&parameters, length: MemoryLayout<ReversalParameters>.stride, index: 3)
          encoder.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: 1, depth: 1))
        }
        var outputBuffer = dst
        var pendingDensity: ReversalDensityKey?
        if let densityKey, let d1 = d1Buffer {
          if cachedReversalDensity != densityKey {
            cachedReversalDensity = nil
            var prefix = params
            prefix.stage = UInt32(PipelineStage.d1.rawValue)
            encode(source: src, destination: d1, parameters: &prefix)
            encoder.memoryBarrier(resources: [d1])
            pendingDensity = densityKey
            counters.densityPasses += 1
          } else {
            counters.densityCacheHits += 1
          }
          if stage == .d1 {
            outputBuffer = d1
          } else {
            params.sourceStage = UInt32(PipelineStage.d1.rawValue)
            encode(source: d1, destination: dst, parameters: &params)
          }
        } else {
          encode(source: src, destination: dst, parameters: &params)
        }
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error {
          cachedReversalDensity = nil
          throw error
        }
        let output = Array(UnsafeBufferPointer(
          start: outputBuffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count), count: count))
        guard output.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
          cachedReversalDensity = nil
          throw PrintroomError.invalid("Metal 反转片计算产生非有限数值")
        }
        if let pendingDensity { cachedReversalDensity = pendingDensity }
        return PixelBuffer(width: input.width, height: input.height, pixels: output)
      }
    }

    private func buffer(_ existing: inout MTLBuffer?, length: Int) throws -> MTLBuffer {
      if let existing, existing.length == length { return existing }
      guard let allocated = device.makeBuffer(length: length, options: .storageModeShared)
      else { throw PrintroomError.invalid("Metal 缓冲区分配失败") }
      existing = allocated
      counters.bufferAllocations += 1
      return allocated
    }
  }

  private struct WhiteningParameters {
    var mapX, mapY, limits: SIMD4<Float>
    var width: UInt32
  }
  private struct Parameters {
    var cmosR, cmosG, cmosB, densityR, densityG, densityB: SIMD4<Float>
    var gain, offset, contrast: SIMD4<Float>
    var count, stage, lutSize, matrix, cmos, sourceStage: UInt32
  }
  private struct ReversalParameters {
    var cmosR, cmosG, cmosB, rollOffsetD, fadeGain, frameOffsetD: SIMD4<Float>
    var contrast, gammaView, midGray, blackTransmittance: Float
    var count, stage, cmos, sourceStage: UInt32
  }
  private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Params { float4 cmosR; float4 cmosG; float4 cmosB; float4 densityR; float4 densityG; float4 densityB; float4 gain; float4 offset; float4 contrast; uint count; uint stage; uint lutSize; uint matrix; uint cmos; uint sourceStage; };
    struct ReversalParams { float4 cmosR; float4 cmosG; float4 cmosB; float4 rollOffsetD; float4 fadeGain; float4 frameOffsetD; float contrast; float gammaView; float midGray; float blackTransmittance; uint count; uint stage; uint cmos; uint sourceStage; };
    struct WhiteningParams { float4 mapX; float4 mapY; float4 limits; uint width; };
    kernel void printroomReversalPipeline(device const float4 *src [[buffer(0)]], device float4 *dst [[buffer(1)]], constant ReversalParams& p [[buffer(3)]], uint i [[thread_position_in_grid]]) {
        if (i>=p.count) return;
        float3 v=src[i].xyz;
        bool valid=all(isfinite(v));
        if (p.sourceStage<1 && p.stage>=1 && p.cmos==1) v=float3(dot(p.cmosR.xyz,v),dot(p.cmosG.xyz,v),dot(p.cmosB.xyz,v));
        valid=valid && all(isfinite(v));
        if (p.sourceStage<3 && p.stage>=3) v=-log10(max(v,float3(1e-6f)));
        valid=valid && all(isfinite(v));
        if (p.sourceStage<4 && p.stage>=4) v=p.midGray+p.fadeGain.xyz*(v+p.rollOffsetD.xyz-p.midGray);
        valid=valid && all(isfinite(v));
        if (p.sourceStage<5 && p.stage>=5) v+=p.frameOffsetD.xyz;
        valid=valid && all(isfinite(v));
        if (p.sourceStage<6 && p.stage>=6) v=p.midGray+p.contrast*(v-p.midGray);
        valid=valid && all(isfinite(v));
        if (p.sourceStage<7 && p.stage>=7) {
            float3 expArg=clamp(-p.gammaView*v,float3(-38.0f),float3(8.0f));
            float3 lRaw=pow(float3(10.0f),expArg);
            float3 l=max(float3(0.0f),(lRaw-p.blackTransmittance)/max(1e-6f,1.0f-p.blackTransmittance));
            float peak=max(l.x,max(l.y,l.z));
            float3 lView=l;
            if (peak>0.80f) {
                float headroom=0.20f;
                float u=min((peak-0.80f)/headroom,10000.0f);
                float u2=u*u;
                float mOut=0.80f+headroom*(u/sqrt(1.0f+u2));
                float alpha=u2/(u2+6.25f);
                float3 scaled=l*(mOut/peak);
                lView=clamp(scaled+alpha*(float3(mOut)-scaled),0.0f,1.0f);
            }
            v=select(float3(0.0f),pow(lView,float3(1.0f/2.6f)),lView>float3(0.0f));
        }
        if (!valid) v=float3(NAN);
        dst[i]=float4(v,1);
    }
    kernel void printroomSprocketWhitening(device const float4 *src [[buffer(0)]],
        device float4 *dst [[buffer(1)]], constant Params& p [[buffer(3)]],
        constant WhiteningParams& m [[buffer(4)]], uint i [[thread_position_in_grid]]) {
        if (i>=p.count) return;
        float x=float(i % m.width), y=float(i / m.width);
        float cx=m.mapX.x*x+m.mapX.y*y+m.mapX.z;
        float cy=m.mapY.x*x+m.mapY.y*y+m.mapY.z;
        float margin=m.limits.z;
        if (cx>=-margin && cx<=1.0f+margin && cy>=-margin && cy<=1.0f+margin) return;
        float3 raw=src[i].xyz;
        float3 linear=p.cmos==1 ? float3(dot(p.cmosR.xyz,raw),dot(p.cmosG.xyz,raw),dot(p.cmosB.xyz,raw)) : raw;
        float3 relative=linear*p.gain.xyz/0.75f;
        float brightness=min(relative.x,min(relative.y,relative.z));
        float t=clamp((brightness-m.limits.x)/m.limits.y,0.0f,1.0f);
        float amount=t*t*(3.0f-2.0f*t);
        if (amount==0.0f) return;
        dst[i]=amount==1.0f ? float4(1.0f) : float4(dst[i].xyz+(1.0f-dst[i].xyz)*amount,1.0f);
    }
    float3 lookup(device const float4 *table, uint n, float3 p) {
        float3 q = clamp(p,0.0f,1.0f)*float(n-1);
        uint3 a=uint3(floor(q)); uint3 b=min(a+1,uint3(n-1)); float3 f=q-float3(a);
        float3 c000=table[a.x+n*a.y+n*n*a.z].xyz, c100=table[b.x+n*a.y+n*n*a.z].xyz;
        float3 c010=table[a.x+n*b.y+n*n*a.z].xyz, c110=table[b.x+n*b.y+n*n*a.z].xyz;
        float3 c001=table[a.x+n*a.y+n*n*b.z].xyz, c101=table[b.x+n*a.y+n*n*b.z].xyz;
        float3 c011=table[a.x+n*b.y+n*n*b.z].xyz, c111=table[b.x+n*b.y+n*n*b.z].xyz;
        return mix(mix(mix(c000,c100,f.x),mix(c010,c110,f.x),f.y),mix(mix(c001,c101,f.x),mix(c011,c111,f.x),f.y),f.z);
    }
    kernel void printroomPipeline(device const float4 *src [[buffer(0)]], device float4 *dst [[buffer(1)]], device const float4 *table [[buffer(2)]], constant Params& p [[buffer(3)]], uint i [[thread_position_in_grid]]) {
        if (i>=p.count) return;
        float3 v=src[i].xyz;
        bool valid=all(isfinite(v));
        if (p.sourceStage<1 && p.stage>=1 && p.cmos==1) v=float3(dot(p.cmosR.xyz,v),dot(p.cmosG.xyz,v),dot(p.cmosB.xyz,v));
        valid=valid && all(isfinite(v));
        if (p.sourceStage<2 && p.stage>=2) v*=p.gain.xyz;
        valid=valid && all(isfinite(v));
        if (p.sourceStage<3 && p.stage>=3) v=-log10(max(v,float3(1e-6f)))/2.048f;
        valid=valid && all(isfinite(v));
        if (p.sourceStage<4 && p.stage>=4 && p.matrix==1) v=float3(dot(p.densityR.xyz,v),dot(p.densityG.xyz,v),dot(p.densityB.xyz,v));
        valid=valid && all(isfinite(v));
        if (p.sourceStage<5 && p.stage>=5) v+=p.offset.xyz;
        valid=valid && all(isfinite(v));
        if (p.sourceStage<6 && p.stage>=6) v=\(contrastPivotCV).0f/1024.0f+p.contrast.xyz*(v-\(contrastPivotCV).0f/1024.0f);
        valid=valid && all(isfinite(v));
        if (p.sourceStage<7 && p.stage>=7) v=lookup(table,p.lutSize,v);
        if (!valid) v=float3(NAN);
        dst[i]=float4(v,1);
    }
    """
}
#else
import CWinPlatform
import Foundation

/// Windows Direct3D 11 compute implementation matching MetalPipeline's exact contract.
public final class MetalPipeline: @unchecked Sendable {
  fileprivate final class DeviceHolder: @unchecked Sendable {
    let raw: OpaquePointer
    let name: String
    init() throws {
      var buffer = [CChar](repeating: 0, count: 256)
      var winErr: UInt32 = 0
      guard let ptr = pr_win_gpu_create(&buffer, buffer.count, &winErr) else {
        throw PrintroomError.invalid("此设备无法创建 Direct3D 11 计算管线（0x\(String(winErr, radix: 16))）")
      }
      raw = ptr
      name = buffer.withUnsafeBufferPointer { buf in
        String(cString: buf.baseAddress!)
      }
    }
    deinit {
      pr_win_gpu_destroy(raw)
    }
  }

  private let holder: DeviceHolder
  private let defaultSession: Session
  public var deviceName: String { holder.name }

  public init() throws {
    holder = try DeviceHolder()
    defaultSession = Session(device: holder)
  }

  public func makeSession() -> Session {
    Session(device: holder)
  }

  public func render(
    _ input: PixelBuffer, calibration: FilmCalibration, adjustments: FrameAdjustments, lut: CubeLUT,
    stage: PipelineStage = .final, sprocketWhitening: SprocketWhiteningContext? = nil
  ) throws -> PixelBuffer {
    try defaultSession.render(
      input, calibration: calibration, adjustments: adjustments, lut: lut, stage: stage,
      sprocketWhitening: sprocketWhitening)
  }

  public func renderReversal(
    _ input: PixelBuffer, calibration: ReversalCalibration, adjustments: ReversalFrameAdjustments,
    stage: PipelineStage = .final
  ) throws -> PixelBuffer {
    try defaultSession.renderReversal(
      input, calibration: calibration, adjustments: adjustments, stage: stage)
  }

  public final class Session: @unchecked Sendable {
    private let device: DeviceHolder
    private let sessionPtr: OpaquePointer
    private let lock = NSLock()
    private static let retainedPixelByteLimit = 1600 * 1600 * MemoryLayout<SIMD4<Float>>.stride
    private var cachedSource: SourceKey?
    private var cachedDensity: DensityKey?
    private var cachedReversalDensity: ReversalDensityKey?
    private var cachedLUT: CubeLUT?
    private var densityCacheHits: Int = 0

    public struct Statistics: Sendable {
      public fileprivate(set) var bufferAllocations = 0
      public fileprivate(set) var sourceUploads = 0
      public fileprivate(set) var lutUploads = 0
      public fileprivate(set) var densityPasses = 0
      public fileprivate(set) var densityCacheHits = 0
      public fileprivate(set) var retainedPixelBytes = 0
    }

    public var statistics: Statistics {
      lock.withLock {
        var native = PRWinGPUSessionStats()
        pr_win_gpu_session_get_stats(sessionPtr, &native)
        var s = Statistics()
        s.bufferAllocations = Int(native.buffer_allocations)
        s.sourceUploads = Int(native.source_uploads)
        s.lutUploads = Int(native.lut_uploads)
        s.densityPasses = Int(native.density_passes)
        s.densityCacheHits = densityCacheHits
        s.retainedPixelBytes = Int(native.retained_pixel_bytes)
        return s
      }
    }

    fileprivate init(device: DeviceHolder) {
      self.device = device
      self.sessionPtr = pr_win_gpu_session_create(device.raw)!
    }

    deinit {
      pr_win_gpu_session_destroy(sessionPtr)
    }

    private struct SourceKey: Equatable {
      let identity: UUID
      let width, height: Int
    }
    private struct DensityKey: Equatable {
      let source: SourceKey
      let gain: SIMD3<Float>
      let matrix: PrintDensityMatrix
      let cmos: MatrixPreset
    }
    private struct ReversalDensityKey: Equatable {
      let source: SourceKey
      let cmos: MatrixPreset
      let rollOffsetD: SIMD3<Float>
      let fadeGain: SIMD3<Float>
    }

    public func render(
      _ input: PixelBuffer, calibration: FilmCalibration, adjustments: FrameAdjustments, lut: CubeLUT,
      stage: PipelineStage = .final, inputIdentity: UUID? = nil,
      sprocketWhitening: SprocketWhiteningContext? = nil
    ) throws -> PixelBuffer {
      try lock.withLock {
        try Pipeline.validate(adjustments)
        if stage == .final { try sprocketWhitening?.validate(input) }
        let (count, overflow) = input.width.multipliedReportingOverflow(by: input.height)
        guard input.width > 0, input.height > 0, !overflow,
          count == input.pixels.count, count <= Int(UInt32.max)
        else { throw PrintroomError.invalid("预览像素尺寸不匹配") }

        let key = inputIdentity.map { SourceKey(identity: $0, width: input.width, height: input.height) }
        let sourceIsCached = key != nil && key == cachedSource
        guard (sourceIsCached || input.pixels.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })),
          (0..<3).allSatisfy({
            calibration.gainRGB[$0].isFinite && calibration.gainRGB[$0] > 0
              && calibration.filmBaseOffsetCV[$0].isFinite
          })
        else { throw PrintroomError.invalid("管线输入包含非法值") }

        let bytes = count * MemoryLayout<SIMD4<Float>>.stride
        defer {
          if bytes > Self.retainedPixelByteLimit {
            pr_win_gpu_session_release_pixel_buffers(sessionPtr)
            cachedSource = nil
            cachedDensity = nil
          }
        }
        if !sourceIsCached {
          cachedSource = nil
          cachedDensity = nil
          cachedReversalDensity = nil
        }
        cachedReversalDensity = nil

        let needLUTUpload = cachedLUT?.size != lut.size || cachedLUT?.values != lut.values
        let needD1 = key != nil && stage.rawValue >= PipelineStage.d1.rawValue
        var winErr: UInt32 = 0
        let prepRc: Int32 = input.pixels.withUnsafeBytes { srcRaw in
          lut.values.withUnsafeBytes { lutRaw in
            let srcPtr = srcRaw.baseAddress!.assumingMemoryBound(to: Float.self)
            let lutPtr = lutRaw.baseAddress!.assumingMemoryBound(to: Float.self)
            return pr_win_gpu_session_prepare_buffers(
              sessionPtr,
              count,
              srcPtr, sourceIsCached ? 0 : 1,
              lut.values.count,
              lutPtr, needLUTUpload ? 1 : 0,
              needD1 ? 1 : 0,
              &winErr)
          }
        }
        guard prepRc == 0 else {
          cachedSource = nil
          cachedDensity = nil
          cachedLUT = nil
          throw PrintroomError.invalid("GPU 缓冲区准备失败（0x\(String(winErr, radix: 16))）")
        }
        if !sourceIsCached { cachedSource = key }
        if needLUTUpload { cachedLUT = lut }

        let t = adjustments.timing
        let c = adjustments.contrast
        let cmosR = calibration.cmosMatrix.coefficients.row(0)
        let cmosG = calibration.cmosMatrix.coefficients.row(1)
        let cmosB = calibration.cmosMatrix.coefficients.row(2)
        let denR = calibration.matrix.coefficients.row(0)
        let denG = calibration.matrix.coefficients.row(1)
        let denB = calibration.matrix.coefficients.row(2)
        let gainV = calibration.gainRGB
        let offV = (calibration.filmBaseOffsetCV
          + SIMD3(Float(t.master + t.red), Float(t.master + t.green), Float(t.master + t.blue))) / 1024
        let conV = SIMD3(c.master * c.red, c.master * c.green, c.master * c.blue)

        var params = PRWinGPUParams(
          cmosR: (cmosR.x, cmosR.y, cmosR.z, cmosR.w),
          cmosG: (cmosG.x, cmosG.y, cmosG.z, cmosG.w),
          cmosB: (cmosB.x, cmosB.y, cmosB.z, cmosB.w),
          densityR: (denR.x, denR.y, denR.z, denR.w),
          densityG: (denG.x, denG.y, denG.z, denG.w),
          densityB: (denB.x, denB.y, denB.z, denB.w),
          gain: (gainV.x, gainV.y, gainV.z, 0),
          offset: (offV.x, offV.y, offV.z, 0),
          contrast: (conV.x, conV.y, conV.z, 0),
          count: UInt32(count),
          stage: UInt32(stage.rawValue),
          lutSize: UInt32(lut.size),
          matrix: calibration.matrix.coefficients == .identity ? 0 : 1,
          cmos: calibration.cmosMatrix.coefficients == .identity ? 0 : 1,
          sourceStage: 0,
          groupsX: 0,
          pad0: 0)

        let densityKey = key.flatMap { source in
          stage.rawValue >= PipelineStage.d1.rawValue
            ? DensityKey(source: source, gain: calibration.gainRGB, matrix: calibration.matrix, cmos: calibration.cmosMatrix)
            : nil
        }

        var outputSlot: Int32 = 1
        var pendingDensity: DensityKey?
        if let densityKey {
          if cachedDensity != densityKey {
            cachedDensity = nil
            var prefix = params
            prefix.stage = UInt32(PipelineStage.d1.rawValue)
            guard pr_win_gpu_session_dispatch_pipeline(sessionPtr, 0, 2, &prefix, &winErr) == 0 else {
              throw PrintroomError.invalid("GPU D1 管线执行失败（0x\(String(winErr, radix: 16))）")
            }
            pendingDensity = densityKey
          } else {
            densityCacheHits += 1
          }
          if stage == .d1 {
            outputSlot = 2
          } else {
            params.sourceStage = UInt32(PipelineStage.d1.rawValue)
            guard pr_win_gpu_session_dispatch_pipeline(sessionPtr, 2, 1, &params, &winErr) == 0 else {
              cachedDensity = nil
              throw PrintroomError.invalid("GPU 管线执行失败（0x\(String(winErr, radix: 16))）")
            }
          }
        } else {
          guard pr_win_gpu_session_dispatch_pipeline(sessionPtr, 0, 1, &params, &winErr) == 0 else {
            throw PrintroomError.invalid("GPU 管线执行失败（0x\(String(winErr, radix: 16))）")
          }
        }

        if stage == .final, calibration.isCalibrated, let whitening = sprocketWhitening, whitening.enabled {
          var mask = PRWinGPUWhiteningParams(
            mapX: (whitening.mapX.x, whitening.mapX.y, whitening.mapX.z, whitening.mapX.w),
            mapY: (whitening.mapY.x, whitening.mapY.y, whitening.mapY.z, whitening.mapY.w),
            limits: (whitening.threshold, SprocketWhiteningContext.transition, SprocketWhiteningContext.protectionMargin, 0),
            width: UInt32(input.width),
            groupsX: 0,
            pad0: 0,
            pad1: 0)
          guard pr_win_gpu_session_dispatch_whitening(sessionPtr, &params, &mask, &winErr) == 0 else {
            cachedDensity = nil
            throw PrintroomError.invalid("GPU 齿孔置白执行失败（0x\(String(winErr, radix: 16))）")
          }
        }

        var output = [SIMD4<Float>](repeating: .zero, count: count)
        let rbRc: Int32 = output.withUnsafeMutableBytes { rawOut in
          let outPtr = rawOut.baseAddress!.assumingMemoryBound(to: Float.self)
          return pr_win_gpu_session_readback(sessionPtr, outputSlot, outPtr, count, &winErr)
        }
        guard rbRc == 0 else {
          cachedDensity = nil
          throw PrintroomError.invalid("GPU 回读失败（0x\(String(winErr, radix: 16))）")
        }
        guard output.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
          cachedDensity = nil
          throw PrintroomError.invalid("GPU 计算产生非有限数值")
        }
        if let pendingDensity { cachedDensity = pendingDensity }
        return PixelBuffer(width: input.width, height: input.height, pixels: output)
      }
    }

    public func renderReversal(
      _ input: PixelBuffer, calibration: ReversalCalibration, adjustments: ReversalFrameAdjustments,
      stage: PipelineStage = .final, inputIdentity: UUID? = nil
    ) throws -> PixelBuffer {
      try lock.withLock {
        try ReversalPipeline.validate(calibration)
        try ReversalPipeline.validate(adjustments)
        let (count, overflow) = input.width.multipliedReportingOverflow(by: input.height)
        guard input.width > 0, input.height > 0, !overflow,
          count == input.pixels.count, count <= Int(UInt32.max)
        else { throw PrintroomError.invalid("预览像素尺寸不匹配") }

        let key = inputIdentity.map { SourceKey(identity: $0, width: input.width, height: input.height) }
        let sourceIsCached = key != nil && key == cachedSource
        guard sourceIsCached || input.pixels.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
        else { throw PrintroomError.invalid("管线输入包含非法值") }

        let bytes = count * MemoryLayout<SIMD4<Float>>.stride
        defer {
          if bytes > Self.retainedPixelByteLimit {
            pr_win_gpu_session_release_pixel_buffers(sessionPtr)
            cachedSource = nil
            cachedDensity = nil
            cachedReversalDensity = nil
          }
        }
        if !sourceIsCached {
          cachedSource = nil
          cachedDensity = nil
          cachedReversalDensity = nil
        }
        cachedDensity = nil

        let needD1 = key != nil && stage.rawValue >= PipelineStage.d1.rawValue
        var winErr: UInt32 = 0
        let dummyLUT = [SIMD4<Float>(0, 0, 0, 1)]
        let prepRc: Int32 = input.pixels.withUnsafeBytes { srcRaw in
          dummyLUT.withUnsafeBytes { lutRaw in
            let srcPtr = srcRaw.baseAddress!.assumingMemoryBound(to: Float.self)
            let lutPtr = lutRaw.baseAddress!.assumingMemoryBound(to: Float.self)
            return pr_win_gpu_session_prepare_buffers(
              sessionPtr,
              count,
              srcPtr, sourceIsCached ? 0 : 1,
              dummyLUT.count,
              lutPtr, cachedLUT == nil ? 1 : 0,
              needD1 ? 1 : 0,
              &winErr)
          }
        }
        guard prepRc == 0 else {
          cachedSource = nil
          cachedDensity = nil
          cachedReversalDensity = nil
          cachedLUT = nil
          throw PrintroomError.invalid("GPU 缓冲区准备失败（0x\(String(winErr, radix: 16))）")
        }
        if !sourceIsCached { cachedSource = key }

        let cmosR = calibration.cmosMatrix.coefficients.row(0)
        let cmosG = calibration.cmosMatrix.coefficients.row(1)
        let cmosB = calibration.cmosMatrix.coefficients.row(2)
        let offD = calibration.rollOffsetD
        let gainV = calibration.fadeGain
        let frameOff = adjustments.timingOffsetD
        var params = PRWinGPUReversalParams(
          cmosR: (cmosR.x, cmosR.y, cmosR.z, cmosR.w),
          cmosG: (cmosG.x, cmosG.y, cmosG.z, cmosG.w),
          cmosB: (cmosB.x, cmosB.y, cmosB.z, cmosB.w),
          rollOffsetD: (offD.x, offD.y, offD.z, 0),
          fadeGain: (gainV.x, gainV.y, gainV.z, 0),
          frameOffsetD: (frameOff.x, frameOff.y, frameOff.z, 0),
          contrast: adjustments.contrast,
          gammaView: calibration.gammaView,
          midGray: ReversalPipeline.midGrayDensity,
          blackTransmittance: ReversalPipeline.blackTransmittance(for: calibration),
          count: UInt32(count),
          stage: UInt32(stage.rawValue),
          cmos: calibration.cmosMatrix.coefficients == .identity ? 0 : 1,
          sourceStage: 0,
          groupsX: 0,
          pad0: 0, pad1: 0, pad2: 0)

        let densityKey = key.flatMap { source in
          stage.rawValue >= PipelineStage.d1.rawValue
            ? ReversalDensityKey(source: source, cmos: calibration.cmosMatrix,
                rollOffsetD: calibration.rollOffsetD, fadeGain: calibration.fadeGain)
            : nil
        }

        var outputSlot: Int32 = 1
        var pendingDensity: ReversalDensityKey?
        if let densityKey {
          if cachedReversalDensity != densityKey {
            cachedReversalDensity = nil
            var prefix = params
            prefix.stage = UInt32(PipelineStage.d1.rawValue)
            guard pr_win_gpu_session_dispatch_reversal_pipeline(sessionPtr, 0, 2, &prefix, &winErr) == 0 else {
              throw PrintroomError.invalid("GPU 反转片 D1 管线执行失败（0x\(String(winErr, radix: 16))）")
            }
            pendingDensity = densityKey
          } else {
            densityCacheHits += 1
          }
          if stage == .d1 {
            outputSlot = 2
          } else {
            params.sourceStage = UInt32(PipelineStage.d1.rawValue)
            guard pr_win_gpu_session_dispatch_reversal_pipeline(sessionPtr, 2, 1, &params, &winErr) == 0 else {
              cachedReversalDensity = nil
              throw PrintroomError.invalid("GPU 反转片管线执行失败（0x\(String(winErr, radix: 16))）")
            }
          }
        } else {
          guard pr_win_gpu_session_dispatch_reversal_pipeline(sessionPtr, 0, 1, &params, &winErr) == 0 else {
            throw PrintroomError.invalid("GPU 反转片管线执行失败（0x\(String(winErr, radix: 16))）")
          }
        }

        var output = [SIMD4<Float>](repeating: .zero, count: count)
        let rbRc: Int32 = output.withUnsafeMutableBytes { rawOut in
          let outPtr = rawOut.baseAddress!.assumingMemoryBound(to: Float.self)
          return pr_win_gpu_session_readback(sessionPtr, outputSlot, outPtr, count, &winErr)
        }
        guard rbRc == 0 else {
          cachedReversalDensity = nil
          throw PrintroomError.invalid("GPU 回读失败（0x\(String(winErr, radix: 16))）")
        }
        guard output.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
          cachedReversalDensity = nil
          throw PrintroomError.invalid("GPU 反转片计算产生非有限数值")
        }
        if let pendingDensity { cachedReversalDensity = pendingDensity }
        return PixelBuffer(width: input.width, height: input.height, pixels: output)
      }
    }
  }
}
#endif
