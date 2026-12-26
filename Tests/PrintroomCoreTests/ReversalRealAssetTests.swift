import Foundation
import XCTest
@testable import PrintroomCore

final class ReversalRealAssetTests: XCTestCase {
  func testRealRVP50SampleRoll() throws {
    guard ProcessInfo.processInfo.environment["PRINTROOM_REVERSAL_VERIFY"] == "1" else {
      throw XCTSkip("Set PRINTROOM_REVERSAL_VERIFY=1 to run real RVP50 ARW verification")
    }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let sampleDir = root.appendingPathComponent("TEST/REVERSAL", isDirectory: true)
    let outDir = root.appendingPathComponent("scratch/reversal-verification", isDirectory: true)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    let files = try FileManager.default.contentsOfDirectory(at: sampleDir, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension.uppercased() == "ARW" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
    XCTAssertEqual(files.count, 8, "Expected 8 RVP50 ARW samples in TEST/REVERSAL")

    let p3Profile = try Data(contentsOf: root.appendingPathComponent("ICC/DCIP3_D65.icc"))
    let converter = try OutputColorConverter(p3Profile: p3Profile, output: .displayP3)
    let gpu = try MetalPipeline()

    // 1. Read 1600 proxies & run reversal AutoCrop (3:2)
    var images: [LinearImage] = []
    var metas: [(width: Int, height: Int)] = []
    var seeds: [AutoCropSeed] = []
    var analyses: [AutoCropAnalysis] = []

    for url in files {
      let meta = try SourceImageIO.metadata(url: url)
      let proxy = try SourceImageIO.readPreview(url: url, maxDimension: 1600)
      let analysis = try AutoCropAnalyzer.prepare(proxy, sourceWidth: meta.width, sourceHeight: meta.height, filmType: .reversal)
      images.append(proxy)
      metas.append((meta.width, meta.height))
      seeds.append(analysis.seed)
      analyses.append(analysis)
      print("LOADED \(url.lastPathComponent): meta=\(meta.width)x\(meta.height) proxy=\(proxy.width)x\(proxy.height)")
    }

    let template = try AutoCropAnalyzer.template(fromSeeds: seeds, aspectRatio: 1.5)
    print(String(format: "AUTOCROP TEMPLATE (reversal 3:2): width=%.2f height=%.2f seeds=%d",
      template.width, template.height, template.seedCount))

    var crops: [FrameCrop] = []
    var cropReports: [[String: Any]] = []
    for (i, file) in files.enumerated() {
      let isEndpoint = (i == 0 || i == files.count - 1)
      let fit = try AutoCropAnalyzer.fit(
        analyses[i], template: template,
        sourceWidth: metas[i].width, sourceHeight: metas[i].height,
        requiresAllEdges: isEndpoint)
      crops.append(fit.crop)
      print(String(format: "CROP %@: cx=%.4f cy=%.4f w=%.4f angle=%.2f review=%@ evidence=%@",
        file.lastPathComponent, fit.crop.centerX, fit.crop.centerY, fit.crop.width,
        fit.crop.angleDegrees, fit.needsReview ? "YES" : "NO",
        fit.evidence.map { String(format: "%.3f", $0) }.joined(separator: ",")))
      cropReports.append([
        "name": file.lastPathComponent,
        "centerX": fit.crop.centerX, "centerY": fit.crop.centerY,
        "width": fit.crop.width, "angleDegrees": fit.crop.angleDegrees,
        "needsReview": fit.needsReview, "evidence": fit.evidence,
      ])
    }

    // Helper: write a PixelBuffer (P3 Gamma 2.6) to Display P3 8-bit JPG
    func writeJPG(_ buffer: PixelBuffer, name: String) throws {
      let converted = try converter.convert(buffer)
      let url = outDir.appendingPathComponent(name)
      try? FileManager.default.removeItem(at: url)
      try JPEGCodec.write(url: url, width: converted.width, height: converted.height,
        profile: converter.outputProfile) { rows in
        let start = rows.lowerBound * converted.width
        let end = rows.upperBound * converted.width
        let slice = PixelBuffer(width: converted.width, height: rows.count, pixels: Array(converted.pixels[start..<end]))
        return try OutputColorConverter.quantize8(slice)
      }
    }

    func toBuffer(_ image: LinearImage) -> PixelBuffer {
      var pixels: [SIMD4<Float>] = []
      pixels.reserveCapacity(image.width * image.height)
      for y in 0..<image.height {
        for x in 0..<image.width {
          pixels.append(SIMD4(image.pixel(x: x, y: y), 1))
        }
      }
      return PixelBuffer(width: image.width, height: image.height, pixels: pixels)
    }

    // 2. Locate DSC07726.ARW for calibration
    let refIdx = files.firstIndex { $0.lastPathComponent == "DSC07726.ARW" } ?? 0
    let refImg = images[refIdx]
    let refBuf = toBuffer(refImg)
    let refMeta = metas[refIdx]
    let refGeom = try CropGeometry(crop: crops[refIdx], sourceWidth: refMeta.width, sourceHeight: refMeta.height)
    let refRect = refGeom.rect

    // Save raw preview of DSC07726 (gamma 2.6 encoded for inspection) with subtle grid every 100px
    var rawGrid = refBuf.pixels.map { p in
      SIMD4<Float>(
        pow(max(0, min(1, p.x * 2.5)), 1.0 / 2.6),
        pow(max(0, min(1, p.y * 2.5)), 1.0 / 2.6),
        pow(max(0, min(1, p.z * 2.5)), 1.0 / 2.6), 1)
    }
    for y in 0..<refImg.height {
      for x in 0..<refImg.width {
        if x % 100 == 0 || y % 100 == 0 {
          rawGrid[y * refImg.width + x] = SIMD4(0.9, 0.2, 0.2, 1)
        }
      }
    }
    try writeJPG(PixelBuffer(width: refImg.width, height: refImg.height, pixels: rawGrid), name: "DSC07726_raw_grid.jpg")

    // Parse optional REVERSAL_BORDER_RECT="x,y,w,h" and REVERSAL_NEUTRAL_POINT="x,y"
    let env = ProcessInfo.processInfo.environment
    let borderRect: PixelRect
    if let s = env["REVERSAL_BORDER_RECT"], case let parts = s.split(separator: ",").compactMap({ Int($0) }), parts.count == 4 {
      borderRect = PixelRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    } else {
      // Sample left/right/top/bottom dark border strip strictly outside crop rect on DSC07726 proxy
      let scaleX = Double(refImg.width) / Double(refMeta.width)
      let scaleY = Double(refImg.height) / Double(refMeta.height)
      let cropLeft = Int(refRect.minX * scaleX)
      let cropTop = Int(refRect.minY * scaleY)
      let cropRight = Int(refRect.maxX * scaleX)
      let cropBottom = Int(refRect.maxY * scaleY)
      print("DSC07726 proxy crop bounds: left=\(cropLeft) right=\(cropRight) top=\(cropTop) bottom=\(cropBottom)")
      if cropLeft >= 24 {
        borderRect = PixelRect(x: max(4, cropLeft / 2 - 6), y: refImg.height / 2 - 40, width: 12, height: 80)
      } else if refImg.width - cropRight >= 24 {
        borderRect = PixelRect(x: min(refImg.width - 16, cropRight + 6), y: refImg.height / 2 - 40, width: 12, height: 80)
      } else if cropTop >= 20 {
        borderRect = PixelRect(x: refImg.width / 2 - 40, y: max(2, cropTop / 2 - 4), width: 80, height: 8)
      } else {
        borderRect = PixelRect(x: refImg.width / 2 - 40, y: min(refImg.height - 10, cropBottom + 2), width: 80, height: 8)
      }
    }

    // Also inspect border darkness across 4 edges
    func regionStats(_ r: PixelRect, label: String) {
      var rs: [Float] = [], gs: [Float] = [], bs: [Float] = []
      for y in max(0, r.y)..<min(refImg.height, r.y + r.height) {
        for x in max(0, r.x)..<min(refImg.width, r.x + r.width) {
          let p = MatrixPreset.sonyA7CII.coefficients.apply(refImg.pixel(x: x, y: y))
          rs.append(p.x); gs.append(p.y); bs.append(p.z)
        }
      }
      rs.sort(); gs.sort(); bs.sort()
      guard !rs.isEmpty else { return }
      let m = SIMD3(rs[rs.count/2], gs[gs.count/2], bs[bs.count/2])
      let d = ReversalPipeline.density(fromLinear: m)
      print(String(format: "BORDER_STAT %@ rect=(%d,%d,%d,%d): medianL1=(%.5f,%.5f,%.5f) D=(%.3f,%.3f,%.3f)",
        label, r.x, r.y, r.width, r.height, m.x, m.y, m.z, d.x, d.y, d.z))
    }
    regionStats(borderRect, label: "selected")
    regionStats(PixelRect(x: 600, y: 1005, width: 80, height: 12), label: "bottom_between_sprockets")

    // Check raw uncalibrated stats inside crop on DSC07726
    var borderCal = try ReversalPipeline.calibrateBorder(
      image: refImg, rect: borderRect, sourceFrameID: UUID(), cmosMatrix: .sonyA7CII)
    print(String(format: "INITIAL CAL (no neutral): borderD=(%.4f,%.4f,%.4f) fadeGain=(%.4f,%.4f,%.4f) tBlack=%.6f",
      borderCal.borderDensity!.x, borderCal.borderDensity!.y, borderCal.borderDensity!.z,
      borderCal.fadeGain.x, borderCal.fadeGain.y, borderCal.fadeGain.z,
      ReversalPipeline.blackTransmittance(for: borderCal)))

    // Neutral snow sample point on DSC07726
    let nx: Int, ny: Int
    if let s = env["REVERSAL_NEUTRAL_POINT"], case let parts = s.split(separator: ",").compactMap({ Int($0) }), parts.count == 2 {
      nx = parts[0]; ny = parts[1]
    } else {
      // Find brightest unclipped neutral-ish patch in upper middle area (likely snow peak)
      var bestScore: Float = -1
      var bestX = refImg.width / 2, bestY = refImg.height / 3
      for y in stride(from: refImg.height / 5, to: refImg.height * 3 / 5, by: 16) {
        for x in stride(from: refImg.width / 4, to: refImg.width * 3 / 4, by: 16) {
          let p = MatrixPreset.sonyA7CII.coefficients.apply(refImg.pixel(x: x, y: y))
          if p.x > 0.05 && p.x < 0.85 && p.y > 0.05 && p.y < 0.85 && p.z > 0.05 && p.z < 0.85 {
            let lum = (p.x + p.y + p.z) / 3
            if lum > bestScore { bestScore = lum; bestX = x; bestY = y }
          }
        }
      }
      nx = bestX; ny = bestY
    }

    let side = 13
    var patchPixels: [SIMD4<Float>] = []
    for y in max(0, ny - side/2)..<min(refImg.height, ny - side/2 + side) {
      for x in max(0, nx - side/2)..<min(refImg.width, nx - side/2 + side) {
        patchPixels.append(SIMD4(refImg.pixel(x: x, y: y), 1))
      }
    }
    let patchBuf = PixelBuffer(width: side, height: side, pixels: patchPixels)
    print("NEUTRAL SAMPLE POINT on DSC07726 proxy: (\(nx), \(ny))")
    if let solved = try? ReversalPipeline.solveRollNeutral(patchBuf, calibration: borderCal) {
      borderCal = solved
      print(String(format: "SOLVED ROLL CAL: borderD=(%.4f,%.4f,%.4f) rollOffsetD=(%.4f,%.4f,%.4f) fadeGain=(%.4f,%.4f,%.4f) tBlack=%.6f",
        borderCal.borderDensity!.x, borderCal.borderDensity!.y, borderCal.borderDensity!.z,
        borderCal.rollOffsetD.x, borderCal.rollOffsetD.y, borderCal.rollOffsetD.z,
        borderCal.fadeGain.x, borderCal.fadeGain.y, borderCal.fadeGain.z,
        ReversalPipeline.blackTransmittance(for: borderCal)))
    } else {
      print("WARNING: solveRollNeutral failed at (\(nx), \(ny)); continuing with un-offset borderCal")
    }

    // 3. Verify CPU vs Metal on real DSC07726 proxy
    let cpuRef = try ReversalPipeline.render(refBuf, calibration: borderCal, adjustments: .init(), stage: .final)
    let gpuRef = try gpu.renderReversal(refBuf, calibration: borderCal, adjustments: .init(), stage: .final)
    var maxDiff: Float = 0
    for i in cpuRef.pixels.indices {
      for c in 0..<3 {
        maxDiff = max(maxDiff, abs(cpuRef.pixels[i][c] - gpuRef.pixels[i][c]))
      }
    }
    print(String(format: "REAL ARW CPU vs Metal maxDiff = %.6e", maxDiff))
    XCTAssertLessThanOrEqual(maxDiff, 2e-4)

    // 4. Render all 8 frames (cropped) + exposure variants for DSC07756 + full uncropped for DSC07726
    var autoBuffers: [PixelBuffer] = []
    for (i, file) in files.enumerated() {
      let stem = file.deletingPathExtension().lastPathComponent
      let buf = toBuffer(images[i])
      let geom = try CropGeometry(crop: crops[i], sourceWidth: metas[i].width, sourceHeight: metas[i].height)
      let croppedInput = try geom.render(buf, maxDimension: 1600)
      let mx = Int(Double(croppedInput.width) * 0.03)
      let my = Int(Double(croppedInput.height) * 0.03)
      var trimmed: [SIMD4<Float>] = []
      let tw = croppedInput.width - 2 * mx, th = croppedInput.height - 2 * my
      trimmed.reserveCapacity(tw * th)
      for y in my..<(my + th) {
        let row = y * croppedInput.width
        trimmed.append(contentsOf: croppedInput.pixels[(row + mx)..<(row + mx + tw)])
      }
      autoBuffers.append(PixelBuffer(width: tw, height: th, pixels: trimmed))
      let rendered = try gpu.renderReversal(croppedInput, calibration: borderCal, adjustments: .init(), stage: .final)
      try writeJPG(rendered, name: "\(stem).jpg")
      if stem == "DSC07726" {
        let fullRendered = try gpu.renderReversal(buf, calibration: borderCal, adjustments: .init(), stage: .final)
        try writeJPG(fullRendered, name: "\(stem)_full.jpg")
        // Also export without neutral offset for A/B comparison
        let noOffsetCal = try ReversalPipeline.recalibrate(borderCal, rollOffsetD: .zero)
        let rawCal = try gpu.renderReversal(croppedInput, calibration: noOffsetCal, adjustments: .init(), stage: .final)
        try writeJPG(rawCal, name: "\(stem)_no_offset.jpg")
      }
      if stem == "DSC07756" {
        for exp: Float in [0.6, 0.9, 1.2] {
          let bright = try gpu.renderReversal(croppedInput, calibration: borderCal,
            adjustments: ReversalFrameAdjustments(exposure: exp), stage: .final)
          try writeJPG(bright, name: String(format: "%@_exp_%.1f.jpg", stem, exp))
        }
      }
      print("EXPORTED \(stem).jpg (\(rendered.width)x\(rendered.height))")
    }

    // 5. Evaluate roll-wide Auto Dmin on the 8 cropped RVP50 frames (3% trimmed)
    let rawBorderOnly = try ReversalPipeline.calibrateBorder(
      image: refImg, rect: borderRect, sourceFrameID: UUID(), cmosMatrix: .sonyA7CII)
    let autoDMin = try ReversalPipeline.estimateAutoWhitePoint(autoBuffers, cmosMatrix: .sonyA7CII)
    let autoCal = try ReversalPipeline.applyWhitePointDensity(autoDMin, calibration: rawBorderOnly)
    print(String(format: "AUTO DMIN: dMin=(%.4f,%.4f,%.4f) rollOffsetD=(%.4f,%.4f,%.4f) fadeGain=(%.4f,%.4f,%.4f) tBlack=%.6f",
      autoDMin.x, autoDMin.y, autoDMin.z,
      autoCal.rollOffsetD.x, autoCal.rollOffsetD.y, autoCal.rollOffsetD.z,
      autoCal.fadeGain.x, autoCal.fadeGain.y, autoCal.fadeGain.z,
      ReversalPipeline.blackTransmittance(for: autoCal)))
    for stem in ["DSC07726", "DSC07742"] {
      if let idx = files.firstIndex(where: { $0.deletingPathExtension().lastPathComponent == stem }) {
        let buf = toBuffer(images[idx])
        let geom = try CropGeometry(crop: crops[idx], sourceWidth: metas[idx].width, sourceHeight: metas[idx].height)
        let croppedInput = try geom.render(buf, maxDimension: 1600)
        let rendered = try gpu.renderReversal(croppedInput, calibration: autoCal, adjustments: .init(), stage: .final)
        try writeJPG(rendered, name: "\(stem)_auto_dmin.jpg")
        print("EXPORTED \(stem)_auto_dmin.jpg")
      }
    }

    let report: [String: Any] = [
      "borderRect": [borderRect.x, borderRect.y, borderRect.width, borderRect.height],
      "neutralPoint": [nx, ny],
      "borderDensity": [borderCal.borderDensity!.x, borderCal.borderDensity!.y, borderCal.borderDensity!.z],
      "rollOffsetD": [borderCal.rollOffsetD.x, borderCal.rollOffsetD.y, borderCal.rollOffsetD.z],
      "fadeGain": [borderCal.fadeGain.x, borderCal.fadeGain.y, borderCal.fadeGain.z],
      "autoDMin": [autoDMin.x, autoDMin.y, autoDMin.z],
      "autoRollOffsetD": [autoCal.rollOffsetD.x, autoCal.rollOffsetD.y, autoCal.rollOffsetD.z],
      "autoFadeGain": [autoCal.fadeGain.x, autoCal.fadeGain.y, autoCal.fadeGain.z],
      "gammaView": borderCal.gammaView,
      "cpuMetalMaxDiff": maxDiff,
      "template": ["width": template.width, "height": template.height, "seeds": template.seedCount],
      "crops": cropReports,
    ]
    let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    try json.write(to: outDir.appendingPathComponent("report.json"))
  }
}
