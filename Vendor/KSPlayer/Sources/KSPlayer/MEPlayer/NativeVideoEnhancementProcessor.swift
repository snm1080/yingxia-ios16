import Foundation
import CoreImage
import CoreML
import CoreVideo
import VideoToolbox

/// Queue-confined processor. Core Image performs the spatial motion warp on
/// the GPU; the small CPU thumbnail search supplies actual displacement fields.
final class KSNativeVideoEnhancementProcessor: @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var model: MLModel?
    private var modelAttempted = false
    var modelURL: URL?
    private var lastUpscaleInput: CVPixelBuffer?
    private var lastUpscaleOutput: CVPixelBuffer?
    private lazy var warp = CIKernel(source: Self.warpSource)
    private lazy var restoreColor = CIColorKernel(source: """
        kernel vec4 restoreColor(__sample color, __sample detail) {
            float y = dot(color.rgb, vec3(0.299, 0.587, 0.114));
            return vec4(clamp(color.rgb + detail.r - y, 0.0, 1.0), color.a);
        }
        """)

    struct Result {
        var frames: [(phase: Double, buffer: CVPixelBuffer)] = []
        var upscaledPrevious: CVPixelBuffer?
        var upscaledCurrent: CVPixelBuffer?
        var sceneCut = false
        var usedSuperResolution = false
    }

    func process(previous: CVPixelBuffer, current: CVPixelBuffer, phases: [Double], upscale: Bool) -> Result {
        var result = Result()
        let width = CVPixelBufferGetWidth(previous), height = CVPixelBufferGetHeight(previous)
        guard width == CVPixelBufferGetWidth(current), height == CVPixelBufferGetHeight(current),
              width <= 1920, height <= 1080, width >= 16, height >= 16 else { return result }
        guard let first = sourceImage(previous), let second = sourceImage(current) else { return result }
        var left = first, right = second
        if upscale, width <= 640, height <= 360,
           let a = superResolve(previous, image: first), let b = superResolve(current, image: second) {
            result.upscaledPrevious = a; result.upscaledCurrent = b
            result.usedSuperResolution = true
            left = CIImage(cvPixelBuffer: a); right = CIImage(cvPixelBuffer: b)
        }
        guard !phases.isEmpty else { return result }
        let thumbWidth = min(160, width)
        let thumbHeight = max(16, Int(Double(height) * Double(thumbWidth) / Double(width)))
        let a = thumbnail(first, width: thumbWidth, height: thumbHeight)
        let b = thumbnail(second, width: thumbWidth, height: thumbHeight)
        let forward = KSNativeMotionField.estimate(previous: a, current: b, width: thumbWidth, height: thumbHeight)
        let reverse = KSNativeMotionField.estimate(previous: b, current: a, width: thumbWidth, height: thumbHeight)
        let difference = zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        // Motion-compensated residual distinguishes a pan from a cut. Large
        // lighting/scene changes deliberately keep the unmodified source frame.
        if Float(difference) / Float(a.count * 255) > 0.22,
           max(forward.meanResidual, reverse.meanResidual) > 0.12 {
            result.sceneCut = true; return result
        }
        guard let warp else { return result }
        let f = flowImage(forward), r = flowImage(reverse)
        let extent = left.extent
        for phase in phases.prefix(5) where phase > 0 && phase < 1 {
            let images = [left, right, f, r]
            guard let image = warp.apply(extent: extent, roiCallback: { index, _ in images[Int(index)].extent },
                arguments: [left, right, f, r, phase, CIVector(x: extent.width, y: extent.height),
                            CIVector(x: CGFloat(forward.width), y: CGFloat(forward.height))]),
                  let buffer = render(image, width: Int(extent.width), height: Int(extent.height)) else { continue }
            result.frames.append((phase, buffer))
        }
        return result
    }

    private func thumbnail(_ image: CIImage, width: Int, height: Int) -> [UInt8] {
        let scaled = image.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / image.extent.width,
                                                            y: CGFloat(height) / image.extent.height))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        context.render(scaled, toBitmap: &bytes, rowBytes: width * 4,
                       bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: colorSpace)
        var luma = [UInt8](); luma.reserveCapacity(width * height)
        for index in stride(from: 0, to: bytes.count, by: 4) {
            let red = Int(bytes[index]) * 77
            let green = Int(bytes[index + 1]) * 150
            let blue = Int(bytes[index + 2]) * 29
            luma.append(UInt8((red + green + blue) >> 8))
        }
        return luma
    }

    private func flowImage(_ field: KSNativeMotionField) -> CIImage {
        let data = field.vectors.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: data, bytesPerRow: field.width * MemoryLayout<SIMD4<Float>>.stride,
            size: CGSize(width: field.width, height: field.height), format: .RGBAf, colorSpace: nil)
    }

    private func sourceImage(_ buffer: CVPixelBuffer) -> CIImage? {
        // KS's ordinary 8-bit hardware/software decode can expose legacy
        // three-plane y420. Core Image cannot directly import that format;
        // VideoToolbox understands its strides, range and color attachments.
        // Conversion remains on the same bounded enhancement worker.
        if CVPixelBufferGetPlaneCount(buffer) >= 3 {
            var image: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr,
                  let image else { return nil }
            return CIImage(cgImage: image)
        }
        return CIImage(cvPixelBuffer: buffer)
    }

    private func superResolve(_ input: CVPixelBuffer, image: CIImage) -> CVPixelBuffer? {
        if let lastUpscaleInput, lastUpscaleInput === input { return lastUpscaleOutput }
        if !modelAttempted {
            modelAttempted = true
            if let modelURL {
                let configuration = MLModelConfiguration(); configuration.computeUnits = .all
                model = try? MLModel(contentsOf: modelURL, configuration: configuration)
            }
        }
        guard let model else { return nil }
        let width = CVPixelBufferGetWidth(input), height = CVPixelBufferGetHeight(input)
        guard let gray = Self.makeBuffer(width: width, height: height, format: kCVPixelFormatType_OneComponent8) else { return nil }
        // FSRCNN was trained on normalized BT.601 luminance. Preserve the
        // original chroma; learned detail replaces luminance only.
        let luma = image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
            "inputGVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
            "inputBVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0)])
        context.render(luma, to: gray, bounds: image.extent, colorSpace: colorSpace)
        guard let features = try? MLDictionaryFeatureProvider(dictionary: ["luma": MLFeatureValue(pixelBuffer: gray)]),
              let prediction = try? model.prediction(from: features),
              let enhanced = prediction.featureValue(for: "enhanced")?.imageBufferValue,
              let restoreColor else { return nil }
        let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 2.0])
        guard let result = restoreColor.apply(extent: scaled.extent, arguments: [scaled, CIImage(cvPixelBuffer: enhanced)]),
              let output = render(result, width: width * 2, height: height * 2) else { return nil }
        lastUpscaleInput = input; lastUpscaleOutput = output
        return output
    }

    private func render(_ image: CIImage, width: Int, height: Int) -> CVPixelBuffer? {
        guard let output = Self.makeBuffer(width: width, height: height, format: kCVPixelFormatType_32BGRA) else { return nil }
        context.render(image, to: output, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        return output
    }

    private static func makeBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }

    private static let warpSource = """
        kernel vec4 nativeMotion(sampler a, sampler b, sampler f, sampler r,
                                float phase, vec2 size, vec2 grid) {
            vec2 p = destCoord() / size;
            vec2 v = sample(f, samplerTransform(f, p * grid)).rg;
            vec2 w = sample(r, samplerTransform(r, p * grid)).rg;
            vec2 pa = p - phase * v;
            vec2 pb = p - (1.0 - phase) * w;
            v = sample(f, samplerTransform(f, pa * grid)).rg;
            w = sample(r, samplerTransform(r, pb * grid)).rg;
            pa = p - phase * v;
            pb = p - (1.0 - phase) * w;
            vec4 ca = sample(a, samplerTransform(a, pa * size));
            vec4 cb = sample(b, samplerTransform(b, pb * size));
            float mismatch = length((v + w) * size);
            if (mismatch > 12.0) { return phase < 0.5 ? ca : cb; }
            return mix(ca, cb, phase);
        }
        """
}
