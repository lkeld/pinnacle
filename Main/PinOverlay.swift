import Cocoa
import ScreenCaptureKit
import SwiftUI

// Floating window that live-mirrors the pinned window via ScreenCaptureKit.
// Used when raising via the Accessibility API has no effect (macOS 26 accepts
// kAXRaiseAction but no longer reorders another app's window): we cannot keep
// the real window on top, but we can keep a mirror of it on top of everything
// without ever touching keyboard focus.
final class PinOverlay: NSObject, SCStreamDelegate, SCStreamOutput {
    // Ghost pins show a branded placeholder card instead of live pixels:
    // no capture, no Screen Recording permission, no system capture pill
    enum Style {
        case mirror
        case snapshot
        case ghost
    }

    var onTargetGone: (() -> Void)?
    var onActivateTarget: (() -> Void)?
    // Another pinned window covering this one is not an adversary: standing
    // down prevents two overlapping pins from ping-ponging their mirrors
    var isPinnedPeer: ((CGWindowID) -> Bool)?

    private var style: Style = .mirror
    private var appName: String?
    private var appIcon: NSImage?

    private var stoppedOverlay = false
    private var overlayWindow: NSWindow?
    private var contentLayer: CALayer?
    private var placeholderLayer: CALayer?
    private var stream: SCStream?
    private var positionTimer: Timer?
    private var targetWindowID: CGWindowID = 0
    private var targetOwnerPID: pid_t = 0
    private var lastFrame: CGRect = .zero

    func start(windowID: CGWindowID, ownerPID: pid_t, frame: CGRect, style: Style = .mirror, appName: String? = nil, appIcon: NSImage? = nil) {
        self.style = style
        self.appName = appName
        self.appIcon = appIcon
        targetWindowID = windowID
        targetOwnerPID = ownerPID
        lastFrame = frame
        createOverlayWindow(frame: frame)
        // Capture starts lazily in show(): a running stream lights up macOS's
        // screen-recording indicator, so only capture while actually mirroring
        positionTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.trackTarget()
        }
        // App switches are exactly when occlusion flips; reacting to them
        // directly beats waiting out the next poll tick
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.trackTarget(force: true)
        }
        print("PinOverlay: started for window \(windowID)")
    }

    func stop() {
        stoppedOverlay = true
        stopSnapshotRefresh()
        positionTimer?.invalidate()
        positionTimer = nil
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        delayedStop?.cancel()
        delayedStop = nil
        stopStream()
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
        contentLayer = nil
        print("PinOverlay: stopped")
    }

    // Shown only while the real window is covered; when it is frontmost the
    // mirror would just sit on top of identical pixels and add capture lag
    private func show() {
        delayedStop?.cancel()
        delayedStop = nil
        guard let window = overlayWindow, !window.isVisible else { return }
        window.orderFrontRegardless()
        switch style {
        case .mirror:
            startStreamIfNeeded()
        case .snapshot:
            startSnapshotRefresh()
        case .ghost:
            break
        }
    }

    // Periodic one-shot screenshots (the way AltTab does it): live-ish content
    // with no running SCStream, so the system shows only the brief capture
    // indicator instead of the persistent menu-bar pill
    private func startSnapshotRefresh() {
        guard snapshotTimer == nil else { return }
        captureStill()
        let timer = Timer.scheduledTimer(withTimeInterval: snapshotInterval, repeats: true) { [weak self] _ in
            self?.captureStill()
        }
        RunLoop.main.add(timer, forMode: .common)
        snapshotTimer = timer
    }

    private func stopSnapshotRefresh() {
        snapshotTimer?.invalidate()
        snapshotTimer = nil
    }

    private func captureStill() {
        guard #available(macOS 14.0, *), !capturingStill else { return }
        capturingStill = true
        let size = lastFrame.size // read on the main thread (caller is main)
        Task(priority: .utility) {
            defer { Task { @MainActor in self.capturingStill = false } }
            // Resolve the window once, then reuse the filter every frame:
            // re-fetching the whole shareable-content list 3x/sec was wasteful
            let filter: SCContentFilter
            if let cached = cachedFilter {
                filter = cached
            } else {
                guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                      let target = content.windows.first(where: { $0.windowID == targetWindowID }) else { return }
                filter = SCContentFilter(desktopIndependentWindow: target)
                cachedFilter = filter
            }
            let config = SCStreamConfiguration()
            let scale = NSScreen.main?.backingScaleFactor ?? 2.0
            config.width = max(1, Int(size.width * scale))
            config.height = max(1, Int(size.height * scale))
            config.showsCursor = false
            config.ignoreShadowsDisplay = true
            config.ignoreShadowsSingleWindow = true
            guard let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
                cachedFilter = nil // window may have changed; re-resolve next time
                return
            }
            await MainActor.run {
                self.contentLayer?.contents = cgImage
                self.removePlaceholder()
            }
        }
    }

    func hide(keepWarm: Bool = true) {
        guard let window = overlayWindow, window.isVisible else {
            if !keepWarm {
                delayedStop?.cancel()
                delayedStop = nil
                stopStream()
            }
            return
        }
        window.orderOut(nil)
        stopSnapshotRefresh()
        delayedStop?.cancel()
        guard keepWarm else {
            delayedStop = nil
            stopStream()
            return
        }
        // Keep the stream warm briefly: rapid click-in/click-out would
        // otherwise pay the capture restart latency as a visible flicker.
        // Short, because a running stream keeps the system capture pill up.
        let item = DispatchWorkItem { [weak self] in
            self?.stopStream()
            self?.delayedStop = nil
        }
        delayedStop = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    private var streamActive = false
    private var capturingStill = false
    private var cachedFilter: SCContentFilter?
    private var hiddenTick = false
    private var snapshotTimer: Timer?
    private let snapshotInterval: TimeInterval = 0.3 // ~3fps: live enough, cheap
    private var delayedStop: DispatchWorkItem?
    private var activationObserver: Any?

    private func startStreamIfNeeded() {
        guard !streamActive else { return }
        streamActive = true
        Task { await startCapture() }
    }

    private func stopStream() {
        streamActive = false
        stream?.stopCapture { _ in }
        stream = nil
    }

    private func createOverlayWindow(frame: CGRect) {
        let window = NSWindow(
            contentRect: Self.appKitRect(fromCGRect: style == .ghost ? Self.chipRect(over: frame) : frame),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = style == .ghost
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]

        if style == .ghost {
            let chip = GhostChipView(icon: appIcon, name: appName ?? "Pinned window") { [weak self] in
                self?.onActivateTarget?()
            }
            window.contentView = NSHostingView(rootView: chip)
        } else {
            let view = ClickThroughToTargetView()
            view.onClick = { [weak self] in self?.onActivateTarget?() }
            view.wantsLayer = true
            view.layer?.cornerRadius = 10
            view.layer?.masksToBounds = true
            view.layer?.contentsGravity = .resize
            window.contentView = view
            contentLayer = view.layer
            installPlaceholder(in: view.layer, size: window.frame.size)
        }

        overlayWindow = window
    }

    // A compact card hovering near the top of the covered window's area
    private static func chipRect(over frame: CGRect) -> CGRect {
        let width: CGFloat = 248
        let height: CGFloat = 64
        return CGRect(
            x: frame.midX - width / 2,
            y: frame.minY + 16,
            width: width,
            height: height
        )
    }

    // Branded surface shown until the first captured frame arrives, so the
    // warm-up gap doesn't read as the window vanishing
    private func installPlaceholder(in layer: CALayer?, size: CGSize) {
        guard let layer else { return }
        let gradient = CAGradientLayer()
        gradient.colors = [
            CGColor(srgbRed: 0x1A/255, green: 0x52/255, blue: 0x44/255, alpha: 1),
            CGColor(srgbRed: 0x0B/255, green: 0x24/255, blue: 0x1E/255, alpha: 1),
        ]
        gradient.startPoint = CGPoint(x: 1, y: 0)
        gradient.endPoint = CGPoint(x: 0, y: 1)
        gradient.frame = CGRect(origin: .zero, size: size)
        gradient.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]

        let config = NSImage.SymbolConfiguration(pointSize: 40, weight: .medium)
            .applying(.init(paletteColors: [NSColor.white.withAlphaComponent(0.55)]))
        if let symbol = NSImage(systemSymbolName: "square.3.layers.3d.top.filled", accessibilityDescription: nil)?
            .withSymbolConfiguration(config),
           let cgImage = symbol.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let glyph = CALayer()
            let glyphSize = CGSize(width: 52, height: 52)
            glyph.contents = cgImage
            glyph.contentsGravity = .resizeAspect
            glyph.frame = CGRect(
                x: (size.width - glyphSize.width) / 2,
                y: (size.height - glyphSize.height) / 2,
                width: glyphSize.width,
                height: glyphSize.height
            )
            glyph.autoresizingMask = [.layerMinXMargin, .layerMaxXMargin, .layerMinYMargin, .layerMaxYMargin]
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.45
            pulse.toValue = 1.0
            pulse.duration = 0.9
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            glyph.add(pulse, forKey: "pulse")
            gradient.addSublayer(glyph)
        }

        layer.addSublayer(gradient)
        placeholderLayer = gradient
    }

    private func removePlaceholder() {
        guard let placeholder = placeholderLayer else { return }
        placeholderLayer = nil
        CATransaction.begin()
        CATransaction.setCompletionBlock { placeholder.removeFromSuperlayer() }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.25
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        placeholder.add(fade, forKey: "fadeOut")
        CATransaction.commit()
    }

    private func startCapture() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let target = content.windows.first(where: { $0.windowID == targetWindowID }) else {
                print("PinOverlay: window \(targetWindowID) not found in shareable content")
                await MainActor.run { self.onTargetGone?() }
                return
            }

            let filter = SCContentFilter(desktopIndependentWindow: target)
            let config = mirrorConfig(width: target.frame.width, height: target.frame.height)
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            try await stream.startCapture()
            // The mirror may have hidden again while capture was spinning up
            if !streamActive {
                stream.stopCapture { _ in }
                return
            }
            self.stream = stream
            print("PinOverlay: capture started (\(config.width)x\(config.height))")
        } catch {
            print("PinOverlay: capture failed: \(error)")
            await MainActor.run { self.onTargetGone?() }
        }
    }

    private enum Cover { case civilian, peer }

    // One window-server query per tick yields both the target's position and
    // its occlusion; a separate per-tick query for each was the main idle cost.
    private func trackTarget(force: Bool = false) {
        // ~5Hz while hidden (occlusion backstop only — the activation observer
        // catches the common cover/uncover trigger instantly); 10Hz while
        // visible so the mirror follows a moving window smoothly
        if !force, !(overlayWindow?.isVisible ?? false) {
            hiddenTick.toggle()
            if hiddenTick { return }
        }

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
        let ownPID = NSRunningApplication.current.processIdentifier
        let hitArea = lastFrame.insetBy(dx: 2, dy: 2)

        // Front to back: the first window that covers the target decides
        // occlusion; the target's own entry gives its current bounds
        var cover: Cover?
        var targetBounds: CGRect?
        for entry in list {
            let number = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init)
            if number == targetWindowID {
                if let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary {
                    targetBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
                }
                break // reached the target; nothing below it can cover it
            }
            guard cover == nil,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID, pid != targetOwnerPID,
                  let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            if bounds.intersects(hitArea) {
                cover = (number.map { isPinnedPeer?($0) == true } ?? false) ? .peer : .civilian
            }
        }

        guard let frame = targetBounds else {
            // Off screen: one extra query distinguishes a closed window (gone)
            // from a minimized one (still pinned, overlay just hidden)
            let stillExists = !((CGWindowListCopyWindowInfo([.optionIncludingWindow], targetWindowID) as? [[String: Any]])?.isEmpty ?? true)
            if stillExists {
                hide(keepWarm: false)
            } else if !stoppedOverlay {
                print("PinOverlay: target window disappeared")
                onTargetGone?()
            }
            return
        }

        switch cover {
        case .civilian:
            show()
        case .peer:
            hide() // another pinned window covers this one: stand down
        case nil:
            // Nothing covering. If the target's app is frontmost the user
            // clicked into it: drop capture now so the system pill clears.
            let targetFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetOwnerPID
            hide(keepWarm: !targetFrontmost)
        }

        guard frame != lastFrame else { return }
        let sizeChanged = frame.size != lastFrame.size
        lastFrame = frame
        overlayWindow?.setFrame(Self.appKitRect(fromCGRect: style == .ghost ? Self.chipRect(over: frame) : frame), display: true)
        if style == .mirror, sizeChanged, let stream {
            stream.updateConfiguration(mirrorConfig(width: frame.width, height: frame.height)) { error in
                if let error { print("PinOverlay: resize reconfigure failed: \(error)") }
            }
        }
    }

    private func mirrorConfig(width: CGFloat, height: CGFloat) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        config.width = Int(width * scale)
        config.height = Int(height * scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 5
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        if #available(macOS 14.0, *) {
            config.ignoreShadowsDisplay = true
            config.ignoreShadowsSingleWindow = true
        }
        return config
    }

    // CGWindow coordinates are top-left relative to the primary display;
    // AppKit's are bottom-left relative to the same display
    private static func appKitRect(fromCGRect frame: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(
            x: frame.origin.x,
            y: primaryHeight - frame.origin.y - frame.height,
            width: frame.width,
            height: frame.height
        )
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let pixelBuffer = sampleBuffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return }
        contentLayer?.contents = surface
        removePlaceholder()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.streamActive, !self.stoppedOverlay else { return } // our own stop, not a failure
            print("PinOverlay: stream stopped: \(error)")
            self.onTargetGone?()
        }
    }
}

// Compact ghost-pin card: names the covered window, click summons it
private struct GhostChipView: View {
    let icon: NSImage?
    let name: String
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 34, height: 34)
            } else {
                Image(systemName: "square.3.layers.3d.top.filled")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(Color(hex: "#58E5AF") ?? .green)
                    .frame(width: 34, height: 34)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text("Click to bring forward")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.5))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(
                gradient: Gradient(colors: [Color(hex: "#1A5244") ?? .green, Color(hex: "#0B241E") ?? .black]),
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder((Color(hex: "#58E5AF") ?? .green).opacity(0.3), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

// Clicking the mirror focuses the real window instead of whatever sits under it
private final class ClickThroughToTargetView: NSView {
    var onClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}
