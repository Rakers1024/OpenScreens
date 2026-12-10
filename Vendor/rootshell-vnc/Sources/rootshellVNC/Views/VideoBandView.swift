import SwiftUI
import CoreVideo
import CoreMedia
import CoreImage
import QuartzCore
import AVFoundation
import VideoToolbox
import RFBProtocol
import RFBRendering
import RFBTransport

/// GPU renderer for Apple's high-performance HEVC screen bands.
///
/// Each RTP SSRC is a horizontal band of the screen. The bands are stitched
/// into one IOSurface-backed frame before presentation. Apple follows the same
/// single-surface model for compound HEVC; independent display layers can
/// consume the change-gated bands at different times and expose seams or
/// transiently incomplete surfaces even when every decoded band is clean.
///
/// A stream of one band that is the whole picture needs no stitching. When
/// that band arrives as the decoder made it, it is shown as it is: nothing is
/// drawn again and nothing is copied on the way to the screen.
@MainActor
public final class VideoBandLayerRenderer {

    private let displayLayer = AVSampleBufferDisplayLayer()
    private let brightnessPresenter = VNCBrightnessPresenter(contentsGravity: .resize)
    /// The layer the host view displays. Boosted IOSurface contents live on
    /// this same layer, preserving the renderer's one atomic display sublayer.
    public var containerLayer: CALayer { brightnessPresenter.layer }
    private let compositor = CompoundBandSurfaceCompositor()
    private var bandBuffers: [UInt32: CVPixelBuffer] = [:]
    private var previousBandBuffers: [UInt32: CVPixelBuffer] = [:]
    private var displayedBuffer: CVPixelBuffer?
    private var previousDisplayedBuffer: CVPixelBuffer?
    private var screenWidth: CGFloat = 0
    private var screenHeight: CGFloat = 0
    private var viewBounds: CGRect = .zero
    /// A media renegotiation can replace every SSRC. Retain the previous
    /// generation on screen while the server negotiates, then remove its
    /// layers in the same transaction that installs the first new frame.
    private var replaceLayersOnNextFrame = false
    /// Display pixel density. Hand-made CALayers default to 1.0, which renders
    /// at half resolution on a Retina display (blurry, "compressed"); this must
    /// track the screen's scale.
    private var pixelScale: CGFloat = 2
    /// How many pictures have been handed to the screen. A host can watch it
    /// to tell a moving picture from a still one.
    public private(set) var frameCommitCount: UInt64 = 0
    private(set) var streamGenerationCount: UInt64 = 0
    private(set) var lastCommitBandCount = 0
    private(set) var partialCommitCount: UInt64 = 0
    private var expectedBandCount = Int(AppleMediaVideoMode.negotiatedTilesPerFrame)
    private var brightnessGain = 1.0

    /// Called after a complete stitched surface has been committed. Consumers
    /// such as one-shot Vision analysis can inspect the exact full image
    /// without adding a second compositor or touching individual HEVC bands.
    var onFrameCommitted: ((CVPixelBuffer, UInt64) -> Void)?

    /// The picture now shown, itself and not a copy: the decoder's own
    /// picture, or the one the bands were stitched into. For a host that
    /// shows the picture somewhere else as well, such as a sample-buffer
    /// layer of its own. Nil until a stream has shown a picture.
    public var presentedPicture: CVPixelBuffer? { displayedBuffer }

    /// Called on the main actor with each picture as it is shown.
    ///
    /// The picture is the one given to the layer, not a copy, and it is not
    /// brightened. A decoder or stitching surface that is held is not
    /// written again until it is let go; the next pictures are made in
    /// others.
    public var onPicturePresented: ((CVPixelBuffer) -> Void)?

    var renderedBandCount: Int { bandBuffers.count }

    var renderedBandDimensions: [(width: Int, height: Int)] {
        bandBuffers.values.map {
            (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0))
        }
    }

    public init() {
        containerLayer.masksToBounds = true
        containerLayer.contentsScale = pixelScale
        displayLayer.videoGravity = .resize
        displayLayer.masksToBounds = true
        displayLayer.contentsScale = pixelScale
        // A picture given a time is shown at that time on the host's uptime
        // clock, the one the playout times are worked out on. Only pictures
        // that are paced are given one; see `BandFrameCoalescer`.
        var timebase: CMTimebase?
        if BandFrameCoalescer.pacesPictures, CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: Self.uptime())
            CMTimebaseSetRate(timebase, rate: 1)
            displayLayer.controlTimebase = timebase
        }
        containerLayer.addSublayer(displayLayer)
    }

    private static func uptime() -> CMTime {
        CMTime(
            value: CMTimeValue(DispatchTime.now().uptimeNanoseconds),
            timescale: 1_000_000_000)
    }

    /// Pictures due this soon are shown at once: handing one to the layer
    /// and the layer putting it up take about that long anyway.
    private static let presentationLeadNanos: UInt64 = 1_000_000
    private static let longestWaitNanos: UInt64 = 150_000_000

    /// Sets the layer's clock to the host's again, before a stream starts.
    private func resynchroniseClock() {
        guard let timebase = displayLayer.controlTimebase else { return }
        CMTimebaseSetTime(timebase, time: Self.uptime())
        CMTimebaseSetRate(timebase, rate: 1)
    }

    /// Apply the host's global HDR brightness gain. The presenter internally
    /// forces this to neutral on pre-26 systems and retains the native
    /// AVSampleBufferDisplayLayer path when no boost is active.
    public func setBrightnessGain(_ gain: Double) {
        guard brightnessGain != gain else { return }
        brightnessGain = gain
        brightnessPresenter.setGain(gain)
        reconcilePresentationPath()
    }

    /// Set the backing scale to the host display's scale so the decoded frames
    /// render at native pixel density.
    public func setPixelScale(_ scale: CGFloat) {
        guard scale > 0, scale != pixelScale else { return }
        pixelScale = scale
        containerLayer.contentsScale = scale
        displayLayer.contentsScale = scale
    }

    public func setScreenSize(width: Int, height: Int) {
        screenWidth = CGFloat(width)
        screenHeight = CGFloat(height)
        layout()
    }

    public func configureExpectedBandCount(_ count: Int) {
        expectedBandCount = max(1, count)
    }

    public func reset() {
        bandBuffers.removeAll()
        previousBandBuffers.removeAll()
        displayedBuffer = nil
        previousDisplayedBuffer = nil
        compositor.reset()
        replaceLayersOnNextFrame = false
        hasPendingSuspendedBands = false
        if isPresentationSuspended || VNCPresentationPolicy.isPresentationProhibited() {
            // Connection setup/teardown can run while the device is locked
            // (background launch, reconnect). The flush and brightness or
            // presentation-path mutations are layer commits the secure gate
            // must cover too, so they wait for resume.
            pendingDisplayFlush = true
            pendingPresenterReset = true
            return
        }
        pendingDisplayFlush = false
        pendingPresenterReset = false
        flushDisplay(removingImage: true)
        resynchroniseClock()
        brightnessPresenter.reset()
        brightnessPresenter.setGain(brightnessGain)
        reconcilePresentationPath()
    }

    public func beginStreamGeneration(
        expectedBandCount: Int = Int(AppleMediaVideoMode.negotiatedTilesPerFrame)
    ) {
        streamGenerationCount &+= 1
        self.expectedBandCount = expectedBandCount
        replaceLayersOnNextFrame = true
    }

    /// Push a synchronized screen-band set as one stitched display surface.
    /// `BandFrameCoalescer` freezes the inputs; the compositor then copies the
    /// retained static bands and dirty bands into a single atomic frame.
    /// - Parameter presentAt: When to show the picture, in host uptime
    ///   nanoseconds; nil, or a time already near, for at once.
    public func setBands(_ buffers: [UInt32: CVPixelBuffer], presentAt: UInt64? = nil) {
        guard !buffers.isEmpty else { return }
        if isPresentationSuspended || VNCPresentationPolicy.isPresentationProhibited() {
            recordBandsWhileSuspended(buffers)
            return
        }
        frameCommitCount &+= 1
        lastCommitBandCount = buffers.count
        if buffers.count != expectedBandCount {
            partialCommitCount &+= 1
        }
        performPendingDisplayFlushIfNeeded()
        if replaceLayersOnNextFrame {
            flushDisplay(removingImage: true)
            bandBuffers.removeAll()
            previousBandBuffers.removeAll()
            displayedBuffer = nil
            previousDisplayedBuffer = nil
            compositor.reset()
            replaceLayersOnNextFrame = false
        }
        for (ssrc, pixelBuffer) in buffers {
            previousBandBuffers[ssrc] = bandBuffers[ssrc]
            bandBuffers[ssrc] = pixelBuffer
        }
        hasPendingSuspendedBands = false
        presentComposedFrame(presentAt: presentAt)
    }

    /// Stop committing frames to the display while the host is in a state
    /// where presentation could land inside the secure-mode lock snapshot.
    /// Decoded bands keep accumulating so the codec and generation state stay
    /// warm; clearing suspension composes one reconciling frame so the screen
    /// is fresh at unlock instead of stale until the next delta.
    public private(set) var isPresentationSuspended = false
    private var pendingDisplayFlush = false
    private var pendingPresenterReset = false
    private var hasPendingSuspendedBands = false

    public func setPresentationSuspended(_ suspended: Bool) {
        guard isPresentationSuspended != suspended else { return }
        isPresentationSuspended = suspended
        if suspended {
            // Discard queued-but-unpresented samples. Best-effort narrowing:
            // samples carry display-immediately timing so at most ~one frame
            // is in flight, mirroring the terminal path's accepted post-drain
            // residual window. The displayed image stays: removing it would
            // itself be a visible commit.
            flushDisplay(removingImage: false)
        } else {
            presentPendingBandsAfterResume()
        }
    }

    /// Present bands retained while presentation was blocked by the host's
    /// global gate alone. Renderers on panes created while the gate was
    /// already armed never see a true-to-false transition of the instance
    /// flag, so `setPresentationSuspended(false)` is a guarded no-op there.
    public func presentPendingBandsIfAny() {
        guard !isPresentationSuspended else { return }
        presentPendingBandsAfterResume()
    }

    private func recordBandsWhileSuspended(_ buffers: [UInt32: CVPixelBuffer]) {
        if replaceLayersOnNextFrame {
            // Pure-state part of the renegotiation reset; the display-layer
            // flush is itself a layer commit, so it waits for resume.
            bandBuffers.removeAll()
            previousBandBuffers.removeAll()
            compositor.reset()
            replaceLayersOnNextFrame = false
            pendingDisplayFlush = true
        }
        for (ssrc, pixelBuffer) in buffers {
            previousBandBuffers[ssrc] = bandBuffers[ssrc]
            bandBuffers[ssrc] = pixelBuffer
        }
        hasPendingSuspendedBands = true
    }

    private func presentPendingBandsAfterResume() {
        // The instance flag can clear while the host-level gate is still
        // armed (a tab switch driven by remote traffic on a locked device).
        // Leave the pending state set; the next setBands that passes the
        // gate composes from the full retained band set.
        guard !VNCPresentationPolicy.isPresentationProhibited() else { return }
        performPendingDisplayFlushIfNeeded()
        guard hasPendingSuspendedBands, !bandBuffers.isEmpty else { return }
        hasPendingSuspendedBands = false
        frameCommitCount &+= 1
        lastCommitBandCount = bandBuffers.count
        presentComposedFrame()
    }

    /// Display-layer half of a renegotiation or full reset that arrived while
    /// suspended, deferred because the flush is itself a layer commit.
    private func performPendingDisplayFlushIfNeeded() {
        guard pendingDisplayFlush else { return }
        flushDisplay(removingImage: true)
        displayedBuffer = nil
        previousDisplayedBuffer = nil
        pendingDisplayFlush = false
        if pendingPresenterReset {
            brightnessPresenter.reset()
            brightnessPresenter.setGain(brightnessGain)
            reconcilePresentationPath()
            pendingPresenterReset = false
        }
    }

    /// How many of the frames committed were a decoded picture shown as it
    /// was, with no stitched copy made of it.
    private(set) var directCommitCount: UInt64 = 0
    /// How many of the frames committed were given a time to be shown at,
    /// rather than shown at once.
    private(set) var pacedCommitCount: UInt64 = 0

    /// Whether a whole picture is shown as the decoder made it. It is until
    /// the layer has refused such pictures: from then on they are drawn
    /// again as BGRA first, which is what every layer was given before.
    ///
    /// The layer showed the decoder's pictures on every display and in every
    /// simulator they were tried on. This is for the ones they were not.
    private(set) var showsDecodedPicturesAsTheyAre = true
    private var lastCommitWasDecodedPicture = false
    private var decodedPictureFailureCount = 0
    private var firstDecodedPictureFailureNanos: UInt64 = 0
    /// A layer fails once when the app comes back from being put away, and
    /// is emptied and goes on. One that cannot show what it is given fails
    /// with every picture.
    private static let decodedPictureFailuresBeforeDrawingAgain = 3
    private static let decodedPictureFailureWindowNanos: UInt64 = 10_000_000_000
    private let log = VNCLogger(category: "VideoBandLayerRenderer")

    /// What the tests put in the place of the layer's own word and of the
    /// clock: they have no way to make a layer fail.
    var layerHasFailed: (() -> Bool)?
    var uptimeNanoseconds: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    private func noteLayerFailure() {
        guard showsDecodedPicturesAsTheyAre, lastCommitWasDecodedPicture else { return }
        let now = uptimeNanoseconds()
        if decodedPictureFailureCount == 0
            || now &- firstDecodedPictureFailureNanos > Self.decodedPictureFailureWindowNanos {
            decodedPictureFailureCount = 0
            firstDecodedPictureFailureNanos = now
        }
        decodedPictureFailureCount += 1
        guard decodedPictureFailureCount >= Self.decodedPictureFailuresBeforeDrawingAgain else {
            return
        }
        showsDecodedPicturesAsTheyAre = false
        log.warning(
            "The layer failed \(decodedPictureFailureCount) times with a decoded picture on it; "
                + "pictures are drawn again as BGRA from here on")
    }

    /// The one band, when it is the whole picture as the decoder made it.
    ///
    /// It has to be the picture's own size: a band with padding below the
    /// desktop is clipped by the stitching, and what is handed on afterwards
    /// has to be the desktop and no more.
    private func decodedWholePicture(width: Int, height: Int) -> CVPixelBuffer? {
        guard showsDecodedPicturesAsTheyAre,
              bandBuffers.count == 1,
              let only = bandBuffers.first?.value,
              CVPixelBufferGetWidth(only) == width,
              CVPixelBufferGetHeight(only) == height,
              HEVCDecoder.directlyShownPixelFormats.contains(
                CVPixelBufferGetPixelFormatType(only)) else { return nil }
        return only
    }

    private var displayHasFailed: Bool {
        if #available(macOS 14, iOS 17, *) { return displayLayer.sampleBufferRenderer.status == .failed }
        return displayLayer.status == .failed
    }

    private func flushDisplay(removingImage: Bool) {
        if #available(macOS 14, iOS 17, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: removingImage, completionHandler: nil)
        } else if removingImage {
            displayLayer.flushAndRemoveImage()
        } else {
            displayLayer.flush()
        }
    }

    private func enqueueDisplaySample(_ sample: CMSampleBuffer) {
        if #available(macOS 14, iOS 17, *) {
            displayLayer.sampleBufferRenderer.enqueue(sample)
        } else {
            displayLayer.enqueue(sample)
        }
    }

    private func presentComposedFrame(presentAt: UInt64? = nil) {
        let width = Int(screenWidth)
        let height = Int(screenHeight)
        guard width > 0, height > 0 else { return }
        let layerFailed = layerHasFailed?() ?? displayHasFailed
        if layerFailed {
            noteLayerFailure()
        }
        let frame: CVPixelBuffer
        if let decoded = decodedWholePicture(width: width, height: height) {
            frame = decoded
            directCommitCount &+= 1
            lastCommitWasDecodedPicture = true
        } else if let composed = compositor.compose(
            bands: bandBuffers,
            width: width,
            height: height) {
            frame = composed
            lastCommitWasDecodedPicture = false
        } else {
            return
        }

        // The display renderer can retain an enqueued sample beyond this call.
        // Keep two explicit generations as well so neither Core Animation nor
        // Core Image can observe a pool surface after it has been recycled.
        // A decoded picture is kept the same way, and the decoder makes its
        // next ones in other surfaces for as long as this one is held.
        previousDisplayedBuffer = displayedBuffer
        displayedBuffer = frame
        brightnessPresenter.setSource(frame, gain: brightnessGain)
        reconcilePresentationPath()

        if layerFailed {
            flushDisplay(removingImage: false)
        }
        let now = DispatchTime.now().uptimeNanoseconds
        // A time further off than any playout delay is a clock gone wrong,
        // and is not waited for either.
        let timed = presentAt.flatMap {
            displayLayer.controlTimebase != nil
                && $0 > now &+ Self.presentationLeadNanos && $0 < now &+ Self.longestWaitNanos ? $0 : nil
        }
        if let timed {
            pacedCommitCount &+= 1
        }
        if let sampleBuffer = Self.makeDisplaySample(from: frame, presentAt: timed) {
            enqueueDisplaySample(sampleBuffer)
        }
        onFrameCommitted?(frame, streamGenerationCount)
        onPicturePresented?(frame)
    }

    /// Wrap an already-decoded image buffer without copying its pixels. The
    /// display-immediately attachment lets the coalescer control cadence while
    /// AVFoundation performs the correct YUV conversion and surface lifetime
    /// management.
    private static func makeDisplaySample(
        from pixelBuffer: CVPixelBuffer,
        presentAt: UInt64? = nil
    ) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription) == noErr,
              let formatDescription else {
            return nil
        }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: presentAt.map {
                CMTime(value: CMTimeValue($0), timescale: 1_000_000_000)
            } ?? .invalid,
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer else {
            return nil
        }
        if presentAt == nil,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(
                    kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sampleBuffer
    }

    /// The frame currently on screen as an image, for screenshots and
    /// previews. Nil until the first frame of a stream has been presented.
    public func snapshotImage() -> CGImage? {
        guard let displayedBuffer else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(displayedBuffer, options: nil, imageOut: &image)
        return image
    }

    /// The host view's bounds. Drives aspect-fit layout.
    public func setViewBounds(_ bounds: CGRect) {
        viewBounds = bounds
        layout()
    }

    /// Position the one stitched desktop surface. Coded band padding has
    /// already been clipped by `CompoundBandSurfaceCompositor`.
    public func layout() {
        guard screenWidth > 0, screenHeight > 0, viewBounds.width > 0, viewBounds.height > 0 else { return }

        // Aspect-fit the native screen into the view.
        let scale = min(viewBounds.width / screenWidth, viewBounds.height / screenHeight)
        let fitWidth = screenWidth * scale
        let fitHeight = screenHeight * scale
        let originX = viewBounds.minX + (viewBounds.width - fitWidth) / 2
        let originY = viewBounds.minY + (viewBounds.height - fitHeight) / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.frame = CGRect(x: originX, y: originY, width: fitWidth, height: fitHeight)
        displayLayer.frame = containerLayer.bounds
        CATransaction.commit()
    }

    private func reconcilePresentationPath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.isHidden = brightnessPresenter.isPresentingBoostedContent
        CATransaction.commit()
    }
}

/// Public replacement for the private stitched-output stage used by Apple's
/// compound HEVC pipeline. Input buffers are ordered by their monotonically
/// assigned SSRCs, placed top-to-bottom, and cropped to the negotiated desktop
/// height. Core Image performs both YCbCr/RGB conversion (when needed) and the
/// GPU copy into one IOSurface-backed BGRA frame, which is drawn as
/// ``DrawnPictureColour`` says and says so itself.
private final class CompoundBandSurfaceCompositor {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = DrawnPictureColour.space
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    func reset() {
        pool = nil
        poolWidth = 0
        poolHeight = 0
    }

    func compose(
        bands: [UInt32: CVPixelBuffer],
        width: Int,
        height: Int
    ) -> CVPixelBuffer? {
        guard !bands.isEmpty,
              let destination = makeDestination(width: width, height: height)
        else { return nil }

        let outputBounds = CGRect(x: 0, y: 0, width: width, height: height)
        var frame = CIImage(color: .black).cropped(to: outputBounds)
        var top = 0

        for (_, pixelBuffer) in bands.sorted(by: { $0.key < $1.key }) {
            guard top < height else { break }
            let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
            let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
            let validHeight = min(sourceHeight, height - top)
            guard sourceWidth > 0, validHeight > 0 else { continue }

            // CIImage uses a bottom-left origin. The server's coded padding is
            // at the bottom of the last band, so retain the top valid rows.
            let source = CIImage(cvPixelBuffer: pixelBuffer)
            let crop = CGRect(
                x: source.extent.minX,
                y: source.extent.maxY - CGFloat(validHeight),
                width: min(CGFloat(width), source.extent.width),
                height: CGFloat(validHeight))
            let destinationBottom = height - top - validHeight
            let placed = source
                .cropped(to: crop)
                .transformed(by: CGAffineTransform(
                    translationX: -crop.minX,
                    y: CGFloat(destinationBottom) - crop.minY))
            frame = placed.composited(over: frame)
            top += sourceHeight
        }

        context.render(
            frame,
            to: destination,
            bounds: outputBounds,
            colorSpace: colorSpace)
        DrawnPictureColour.mark(destination)
        return destination
    }

    private func makeDestination(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || poolWidth != width || poolHeight != height {
            let poolAttributes: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 4,
            ]
            let pixelAttributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttributes as CFDictionary,
                pixelAttributes as CFDictionary,
                &newPool) == kCVReturnSuccess,
                  let newPool else { return nil }
            pool = newPool
            poolWidth = width
            poolHeight = height
        }

        guard let pool else { return nil }
        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault,
            pool,
            &destination) == kCVReturnSuccess else { return nil }
        return destination
    }
}

#if canImport(UIKit)
import UIKit

/// Hosts a ``VideoBandLayerRenderer`` and keeps its container layer sized.
private final class BandHostView: UIView {
    let renderer: VideoBandLayerRenderer

    init(renderer: VideoBandLayerRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(renderer.containerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        #if os(visionOS)
        let scale = traitCollection.displayScale
        #else
        let scale = window?.screen.scale ?? traitCollection.displayScale
        #endif
        if scale > 0 { renderer.setPixelScale(scale) }
        renderer.setViewBounds(bounds)
    }
}

/// SwiftUI wrapper that displays a session's decoded screen bands on the GPU.
public struct VideoBandView: UIViewRepresentable {
    private let renderer: VideoBandLayerRenderer
    private let brightnessGain: Double

    public init(renderer: VideoBandLayerRenderer, brightnessGain: Double = 1.0) {
        self.renderer = renderer
        self.brightnessGain = brightnessGain
    }

    public func makeUIView(context: Context) -> UIView {
        renderer.setBrightnessGain(brightnessGain)
        return BandHostView(renderer: renderer)
    }

    public func updateUIView(_ uiView: UIView, context: Context) {
        renderer.setBrightnessGain(brightnessGain)
    }
}
#endif
