#if os(iOS)
import Perception
import AVFoundation
import AVKit
import OpenScreensCore
import SwiftUI
import os
import UIKit
import rootshellVNC

/// Shows a session's remote screen in Picture in Picture, so it can be kept
/// an eye on from another app.
///
/// The system's floating window shows a sample-buffer layer, and the layer
/// is given the pictures the session shows on its own screen, as they are,
/// by a ``PictureInPictureFeed``: nothing is copied or drawn on the way, and
/// the layer scales them to the window. With two displays, the window shows
/// the first.
///
/// The window takes those pictures at the rate the settings ask for, and
/// only as they come: a still screen gives it nothing to do. Asked for from
/// a button, it is given pictures only while it is up. To come up by itself
/// on the way out of the app, the window needs a picture already there, so
/// the layer is then given one a second for as long as the session is on
/// screen.
///
/// The window closes when the app is in front again, and stays up while
/// the session reconnects.
@MainActor @Perceptible
final class PictureInPicture: NSObject {
    /// Whether this device can show Picture in Picture at all.
    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// Whether the remote screen is in the floating window, or on its way
    /// there.
    private(set) var isActive = false

    /// How often the window is drawn.
    @PerceptionIgnored var frameRate = PictureInPictureFrameRate.fifteen {
        didSet { followFrames() }
    }

    /// Whether leaving the app during the session takes the screen along.
    @PerceptionIgnored var startsAutomatically = false {
        didSet {
            controller?.canStartPictureInPictureAutomaticallyFromInline = startsAutomatically
            followFrames()
        }
    }

    /// What the system shows. It has to be in a window for Picture in
    /// Picture to start from it; ``PictureInPictureLayer`` puts it there.
    @PerceptionIgnored let layer = AVSampleBufferDisplayLayer()

    @PerceptionIgnored private weak var session: RemoteSession?
    @PerceptionIgnored private var controller: AVPictureInPictureController?
    @PerceptionIgnored private var feed: PictureInPictureFeed?
    /// The last two pictures given to the layer. The system reads a surface
    /// for a short while after the next one has replaced it, and a surface
    /// let go of could be written again before then.
    @PerceptionIgnored private var given: [CVPixelBuffer] = []
    /// Whether the session is on screen and connected.
    @PerceptionIgnored private var isPrepared = false
    /// Whether the app is in the background, from when it went until it
    /// comes back to the front.
    @PerceptionIgnored private var isAppInBackground = UIApplication.shared.applicationState == .background
    /// Whether the app has been in the background since it was last active.
    @PerceptionIgnored private var wasInBackground = false
    /// Whether the window has the audio session active, which keeps the app
    /// running behind it.
    @PerceptionIgnored private var holdsAudioSession = false
    @PerceptionIgnored private var lifecycleTasks: [Task<Void, Never>] = []
    /// When the session came on screen, on the host's clock: where the
    /// window's time range starts. The system asks for that range on
    /// threads of its own.
    nonisolated private let liveSince = OSAllocatedUnfairLock(initialState: CMTime.invalid)
    /// Whether the window is shown as paused, which the system asks on
    /// threads of its own. It is playing while it is up, and while it may
    /// come up by itself; otherwise it is paused, and so not brought up by
    /// the system when the app is left. In the iPad Simulator the system
    /// brought up a window shown as playing whether it had been asked to
    /// or not.
    nonisolated private let isPaused = OSAllocatedUnfairLock(initialState: true)

    /// A picture a second, for the window to open on.
    private static let standbyInterval: TimeInterval = 1

    init(session: RemoteSession) {
        self.session = session
        super.init()
        feed = PictureInPictureFeed(session: session) { [weak self] picture in
            self?.show(picture)
        }
        layer.videoGravity = .resizeAspect
        guard Self.isSupported else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        // A live screen has nothing to skip through.
        controller.requiresLinearPlayback = true
        self.controller = controller
        observeApplicationLifecycle()
    }

    isolated deinit {
        lifecycleTasks.forEach { $0.cancel() }
    }

    private func observeApplicationLifecycle() {
        let center = NotificationCenter.default
        lifecycleTasks = [
            Task { [weak self] in
                for await _ in center.notifications(named: UIApplication.didEnterBackgroundNotification) {
                    guard !Task.isCancelled, let self else { return }
                    isAppInBackground = true
                    wasInBackground = true
                    followFrames()
                }
            },
            Task { [weak self] in
                for await _ in center.notifications(named: UIApplication.willEnterForegroundNotification) {
                    guard !Task.isCancelled, let self else { return }
                    isAppInBackground = false
                    followFrames()
                }
            },
            Task { [weak self] in
                for await _ in center.notifications(named: UIApplication.didBecomeActiveNotification) {
                    guard !Task.isCancelled, let self else { return }
                    guard wasInBackground else { continue }
                    // Back in the app, which shows the session itself. Asked
                    // to close before the app is active again, the window
                    // stayed up in the iPad Simulator.
                    wasInBackground = false
                    stop()
                }
            },
        ]
    }

    /// For when the session is on screen and connected.
    func prepare() {
        guard controller != nil, !isPrepared else { return }
        isPrepared = true
        let now = Self.now
        liveSince.withLock { $0 = now }
        controller?.invalidatePlaybackState()
        followFrames()
    }

    /// Closes the window and stops drawing, as the session leaves the screen.
    func end() {
        stop()
        isPrepared = false
        followFrames()
        given = []
        liveSince.withLock { $0 = .invalid }
        // Taking the picture off is drawing too.
        if !VNCPresentationPolicy.isPresentationProhibited() {
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    func toggle() {
        if isActive {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard let controller, !isActive else { return }
        isActive = true
        prepare()
        followFrames()
        Task {
            // The window can only come up once the layer has a picture to
            // show, which takes a moment after the first frame.
            for _ in 0..<20 where !controller.isPictureInPicturePossible {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard isActive else { return }
            if controller.isPictureInPicturePossible {
                controller.startPictureInPicture()
            } else {
                isActive = false
                followFrames()
            }
        }
    }

    func stop() {
        guard isActive else { return }
        if controller?.isPictureInPictureActive == true {
            controller?.stopPictureInPicture()
        } else {
            isActive = false
            followFrames()
        }
    }

    /// Closed, or never came up. In the background, the session stops with
    /// it, as it would have had the app been put away without it.
    private func windowWentAway() {
        isActive = false
        session?.pictureInPictureChanged(isUp: false)
        followFrames()
    }

    // MARK: Frames

    /// How far apart the window is given pictures, in seconds: at the rate
    /// the settings ask for while it is up, a second apart while it may come
    /// up by itself, which it does only on the way out of the app, and nil,
    /// none at all, otherwise.
    private var pictureInterval: TimeInterval? {
        guard isPrepared else { return nil }
        if isActive {
            return frameRate.framesPerSecond.map { 1 / TimeInterval($0) } ?? 0
        }
        return startsAutomatically && !isAppInBackground ? Self.standbyInterval : nil
    }

    /// Gives the window pictures at the interval wanted now, or none, and
    /// keeps the app running behind the window only while it is up.
    private func followFrames() {
        let interval = pictureInterval
        if interval != nil, !holdsAudioSession {
            // The app goes on running behind the window only while it is
            // playing; mixing leaves whatever else is playing alone.
            let audio = AVAudioSession.sharedInstance()
            try? audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            holdsAudioSession = (try? audio.setActive(true)) != nil
        } else if interval == nil, isAppInBackground, holdsAudioSession {
            // Put away without the window: nothing should keep the app
            // running, as nothing did before the window could.
            holdsAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
        feed?.interval = interval
        followPlayback()
    }

    private func followPlayback() {
        let paused = !(isActive || (startsAutomatically && isPrepared))
        let changed = isPaused.withLock { (isPaused: inout Bool) -> Bool in
            guard isPaused != paused else { return false }
            isPaused = paused
            return true
        }
        if changed {
            controller?.invalidatePlaybackState()
        }
    }

    private func show(_ picture: CVPixelBuffer) {
        guard let sample = Self.sampleBuffer(for: picture) else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
        }
        renderer.enqueue(sample)
        given = [given.last, picture].compactMap { $0 }
    }

    private nonisolated static var now: CMTime {
        CMClockGetTime(CMClockGetHostTimeClock())
    }

    /// The picture wrapped for the layer, as the engine wraps its own: no
    /// pixel is copied, and it is shown as it arrives.
    private static func sampleBuffer(for buffer: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .invalid,
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return nil }
        // Shown as it arrives, as a live picture is.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
            as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sample
    }
}

extension PictureInPicture: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        // Started from the button, or by the system on the way out.
        MainActor.assumeIsolated {
            isActive = true
            session?.pictureInPictureChanged(isUp: true)
            followFrames()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            windowWentAway()
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        MainActor.assumeIsolated {
            windowWentAway()
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // The session screen is still there, behind the window.
        completionHandler(true)
    }
}

extension PictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, setPlaying playing: Bool
    ) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController
    ) -> CMTimeRange {
        let start = liveSince.withLock { $0 }
        guard start.isValid else { return .invalid }
        // Without an end: the system shows it as live, with nothing to
        // skip through.
        return CMTimeRange(start: start, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ controller: AVPictureInPictureController
    ) -> Bool {
        isPaused.withLock { $0 }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}

/// Puts the Picture in Picture layer in the window, behind the remote
/// screen, where the system can take it from.
struct PictureInPictureLayer: UIViewRepresentable {
    let pictureInPicture: PictureInPicture

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.isUserInteractionEnabled = false
        view.layer.addSublayer(pictureInPicture.layer)
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {}

    final class HostView: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            layer.sublayers?.forEach { $0.frame = bounds }
        }
    }
}
#endif
