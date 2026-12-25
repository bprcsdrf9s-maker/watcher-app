import SwiftUI
import AVFoundation

/// Test only: the same HDR colors in four layers. 1: in the format films use, labeled (how it should look).
/// 2: like the small window's frames now, labeled. 3: the same without a label (before). 4: ordinary white, for scale.
struct ColorHost: UIViewRepresentable {
    static let patches: [(Double, Double, Double)] = [(64, 64, 64), (100, 100, 100), (148, 148, 148), (150, 110, 60), (60, 120, 150), (110, 60, 60)]

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        for (row, kind) in ["film", "labeled", "plain", "white"].enumerated() {
            let layer = AVSampleBufferDisplayLayer()
            layer.frame = CGRect(x: 0, y: 150 + row * 110, width: 360, height: 100)
            layer.videoGravity = .resize
            view.layer.addSublayer(layer)
            guard let buffer = Self.buffer(kind) else { print("no buffer \(kind)"); continue }
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &fd)
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: fd!, sampleTiming: &timing, sampleBufferOut: &sample)
            let all = CMSampleBufferGetSampleAttachmentsArray(sample!, createIfNecessary: true)!
            CFDictionarySetValue(unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self),
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            layer.sampleBufferRenderer.enqueue(sample!)
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    static func buffer(_ kind: String) -> CVPixelBuffer? {
        let w = 360, h = 100
        let format = kind == "film" ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out)
        guard let out else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        for y in 0..<h {
            for x in 0..<w {
                let c = kind == "white" ? (255, 255, 255) : patches[x / 60]
                let (r, g, b) = (c.0 / 255, c.1 / 255, c.2 / 255)
                if kind == "film" {
                    let l = 0.2627 * r + 0.678 * g + 0.0593 * b
                    let row = CVPixelBufferGetBaseAddressOfPlane(out, 0)! + y * CVPixelBufferGetBytesPerRowOfPlane(out, 0)
                    row.assumingMemoryBound(to: UInt16.self)[x] = UInt16(64 + 876 * l) << 6
                    if y % 2 == 0, x % 2 == 0 {
                        let uv = (CVPixelBufferGetBaseAddressOfPlane(out, 1)! + y / 2 * CVPixelBufferGetBytesPerRowOfPlane(out, 1)).assumingMemoryBound(to: UInt16.self)
                        uv[x] = UInt16(512 + 896 * (b - l) / 1.8814) << 6
                        uv[x + 1] = UInt16(512 + 896 * (r - l) / 1.4746) << 6
                    }
                } else {
                    let px = CVPixelBufferGetBaseAddress(out)! + y * CVPixelBufferGetBytesPerRow(out) + x * 4
                    px.storeBytes(of: UInt8(c.2), as: UInt8.self); px.storeBytes(of: UInt8(c.1), toByteOffset: 1, as: UInt8.self)
                    px.storeBytes(of: UInt8(c.0), toByteOffset: 2, as: UInt8.self); px.storeBytes(of: 255, toByteOffset: 3, as: UInt8.self)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(out, [])
        if kind == "film" || kind == "labeled" {
            CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        }
        if kind == "film" { CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate) }
        return out
    }
}

@main struct ColorProbeApp: App {
    var body: some Scene { WindowGroup { ColorHost().ignoresSafeArea().background(.black) } }
}
