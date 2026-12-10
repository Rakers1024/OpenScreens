import CoreGraphics
import CoreImage
import CoreVideo
import IOSurface
import QuartzCore

/// Runtime gate for the modern per-layer EDR APIs. Keep every reference to
/// iOS/macOS 26 symbols inside the guarded helpers so the package remains safe
/// to load on its iOS 18 / macOS 15 deployment targets.
enum VNCBrightnessCapability {
    static var isEDRPresentationAvailable: Bool {
        #if os(visionOS)
        return false
        #else
        if #available(iOS 26.0, macCatalyst 26.0, macOS 26.0, *) {
            return true
        }
        return false
        #endif
    }

    static func effectiveGain(_ gain: Double, supported: Bool? = nil) -> Double {
        let isSupported = supported ?? isEDRPresentationAvailable
        guard isSupported else { return 1.0 }
        return min(max(gain, 1.0), 16.0)
    }

    @MainActor
    static func prepareForEDR(_ layer: CALayer) {
        #if !os(visionOS)
        if #available(iOS 26.0, macCatalyst 26.0, macOS 26.0, *) {
            layer.preferredDynamicRange = .high
        }
        #endif
    }

    @MainActor
    static func setContentHeadroom(_ gain: Double, on layer: CALayer) {
        #if !os(visionOS)
        if #available(iOS 26.0, macCatalyst 26.0, macOS 26.0, *) {
            layer.contentsHeadroom = CGFloat(gain)
        }
        #endif
    }
}

/// Converts an SDR image into an extended-linear, half-float IOSurface and
/// presents it on a CALayer. The normal VNC image/video renderer remains
/// visible underneath and this layer has no contents at neutral gain, keeping
/// the original SDR presentation path intact.
@MainActor
final class VNCBrightnessPresenter {
    let layer = CALayer()

    private static let kernelSource = #"""
        kernel vec4 vncBrightness(__sample color, float gain) {
            if (gain <= 1.0) {
                return color;
            }

            float alpha = color.a;
            vec3 base = color.rgb / max(alpha, 0.0001);
            float brightness = max(base.r, max(base.g, base.b));
            float highlightWeight = smoothstep(0.18, 0.82, brightness);
            float appliedGain = mix(1.0, gain, highlightWeight);
            vec3 boosted = color.rgb * appliedGain;

            float amount = 1.0 + (appliedGain - 1.0) * 0.5;
            float outputLuma = dot(boosted, vec3(0.2126, 0.7152, 0.0722));
            boosted = max(mix(vec3(outputLuma), boosted, amount), vec3(0.0));
            return vec4(boosted, alpha);
        }
        """#

    private let extendedColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private let sourceColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private lazy var context = CIContext(options: [
        .cacheIntermediates: false,
        .workingColorSpace: extendedColorSpace,
        .workingFormat: CIFormat.RGBAh,
    ])
    private lazy var kernel = CIColorKernel(source: Self.kernelSource)

    /// The picture last given, and the image that is made of it to be
    /// brightened. The image is made when the picture is first brightened:
    /// a session gives a picture for every frame whether it is brightened
    /// or not, and making an image of each was work for nothing.
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestSource: CIImage?
    private var requestedGain = 1.0
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var displayedBuffer: CVPixelBuffer?
    private var previousDisplayedBuffer: CVPixelBuffer?

    init(contentsGravity: CALayerContentsGravity) {
        layer.contentsGravity = contentsGravity
        layer.magnificationFilter = .linear
        layer.minificationFilter = .linear
        layer.masksToBounds = true
        VNCBrightnessCapability.prepareForEDR(layer)
    }

    var isPresentingBoostedContent: Bool { layer.contents != nil }
    var presentedPixelFormat: OSType? {
        displayedBuffer.map(CVPixelBufferGetPixelFormatType)
    }

    func setSource(_ image: CGImage?, gain: Double) {
        latestPixelBuffer = nil
        latestSource = image.map {
            CIImage(cgImage: $0, options: [.colorSpace: sourceColorSpace])
        }
        requestedGain = gain
        renderLatestSource()
    }

    func setSource(_ pixelBuffer: CVPixelBuffer?, gain: Double) {
        latestPixelBuffer = pixelBuffer
        latestSource = nil
        requestedGain = gain
        renderLatestSource()
    }

    private func sourceImage() -> CIImage? {
        if let latestSource { return latestSource }
        guard let buffer = latestPixelBuffer else { return nil }
        // A picture that says what its colours are is read as it says:
        // a decoded one does, and so does a stitched one. One that says
        // nothing is taken for sRGB.
        let image = Self.saysItsColours(buffer)
            ? CIImage(cvPixelBuffer: buffer)
            : CIImage(cvPixelBuffer: buffer, options: [.colorSpace: sourceColorSpace])
        latestSource = image
        return image
    }

    private static func saysItsColours(_ buffer: CVPixelBuffer) -> Bool {
        CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil) != nil
            || CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) != nil
    }

    func setGain(_ gain: Double) {
        guard requestedGain != gain else { return }
        requestedGain = gain
        renderLatestSource()
    }

    func reset() {
        latestPixelBuffer = nil
        latestSource = nil
        requestedGain = 1.0
        clearBoostedContent()
        pool = nil
        poolSize = .zero
    }

    private func renderLatestSource() {
        let gain = VNCBrightnessCapability.effectiveGain(requestedGain)
        guard gain > 1.0,
              let source = sourceImage(),
              let kernel else {
            clearBoostedContent()
            return
        }

        let sourceExtent = source.extent.integral
        let width = Int(sourceExtent.width)
        let height = Int(sourceExtent.height)
        guard width > 0, height > 0,
              let destination = makeDestination(width: width, height: height)
        else {
            clearBoostedContent()
            return
        }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let normalizedSource = source
            .cropped(to: sourceExtent)
            .transformed(by: CGAffineTransform(
                translationX: -sourceExtent.minX,
                y: -sourceExtent.minY))
        guard let output = kernel.apply(
            extent: bounds,
            roiCallback: { _, rect in rect },
            arguments: [normalizedSource, Float(gain)])
        else {
            clearBoostedContent()
            return
        }

        context.render(
            output,
            to: destination,
            bounds: bounds,
            colorSpace: extendedColorSpace)
        tag(destination, headroom: gain)

        previousDisplayedBuffer = displayedBuffer
        displayedBuffer = destination
        VNCBrightnessCapability.setContentHeadroom(gain, on: layer)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = ioSurface(for: destination)
        CATransaction.commit()
    }

    private func clearBoostedContent() {
        // With nothing shown there is nothing to take away, and this is
        // asked with every picture of a session that is not brightened.
        guard layer.contents != nil || displayedBuffer != nil else { return }
        VNCBrightnessCapability.setContentHeadroom(1.0, on: layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = nil
        CATransaction.commit()
        displayedBuffer = nil
        previousDisplayedBuffer = nil
    }

    private func makeDestination(width: Int, height: Int) -> CVPixelBuffer? {
        let size = CGSize(width: width, height: height)
        if pool == nil || poolSize != size {
            let poolAttributes: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 3,
            ]
            let pixelAttributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfaceCoreAnimationCompatibilityKey as String: true,
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttributes as CFDictionary,
                pixelAttributes as CFDictionary,
                &newPool) == kCVReturnSuccess,
                  let newPool else { return nil }
            pool = newPool
            poolSize = size
        }

        guard let pool else { return nil }
        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault,
            pool,
            &destination) == kCVReturnSuccess else { return nil }
        return destination
    }

    private func tag(_ pixelBuffer: CVPixelBuffer, headroom: Double) {
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferCGColorSpaceKey,
            extendedColorSpace,
            .shouldPropagate)

        guard let surface = ioSurface(for: pixelBuffer) else { return }
        if let propertyList = extendedColorSpace.copyPropertyList() {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, propertyList)
        } else if let name = extendedColorSpace.name {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, name)
        }
        if #available(iOS 18.0, macOS 15.0, *) {
            IOSurfaceSetValue(
                surface,
                kIOSurfaceContentHeadroom,
                NSNumber(value: headroom))
        }
    }

    private func ioSurface(for pixelBuffer: CVPixelBuffer) -> IOSurfaceRef? {
        CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
    }
}
