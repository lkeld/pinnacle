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
    private var lastScale: CGFloat = 2
    private var suppressShowUntil: TimeInterval = 0
    private var maskedHoles: [CGRect] = []
    private var maskedSize: CGSize = .zero

    // Marks the clicks this class posts, so a mirror never reacts to its own
    static let syntheticClickTag: Int64 = 0x50494E43 // "PINC"

    func start(windowID: CGWindowID, ownerPID: pid_t, frame: CGRect, style: Style = .mirror, appName: String? = nil, appIcon: NSImage? = nil) {
        self.style = style
        self.appName = appName
        self.appIcon = appIcon
        targetWindowID = windowID
        targetOwnerPID = ownerPID
        lastFrame = frame
        lastScale = Self.backingScale(for: frame)
        createOverlayWindow(frame: frame)
        // Capture starts lazily in show(): a running stream lights up macOS's
        // screen-recording indicator, so only capture while actually mirroring
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.trackTarget()
        }
        // Common modes: keep tracking while one of Pinnacle's menus is open
        RunLoop.main.add(timer, forMode: .common)
        positionTimer = timer
        // A display being added, removed or rearranged moves the coordinate
        // origin under the mirror without the target's own frame changing
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.lastFrame = .zero // forces the next tick to re-place the mirror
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
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = nil
        delayedStop?.cancel()
        delayedStop = nil
        stopStream()
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
        clickView = nil
        contentLayer = nil
        print("PinOverlay: stopped")
    }

    // Shown only while the real window is covered; when it is frontmost the
    // mirror would just sit on top of identical pixels and add capture lag
    private func show() {
        // Just after a click on the mirror the real window is on its way
        // forward; re-showing in that gap would flicker and eat the click
        guard ProcessInfo.processInfo.systemUptime >= suppressShowUntil else { return }
        delayedStop?.cancel()
        delayedStop = nil
        guard let window = overlayWindow, !window.isVisible else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // A pin that fell back to snapshots after stream failures (sleep, the
        // lock screen) gets its smooth mirror back once things have settled
        if let downgradedAt, now - downgradedAt > 60 {
            self.downgradedAt = nil
            captureFailures = 0
            style = .mirror
        }
        // The mirror still holds whatever it showed last time, possibly long
        // ago. Stay invisible until a fresh frame lands (or briefly at most),
        // rather than flashing stale content over the user's work.
        if style != .ghost, lastContentTime > 0, now - lastContentTime > 1 {
            window.alphaValue = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak window] in
                window?.alphaValue = 1
            }
        } else {
            window.alphaValue = 1
        }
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
        let size = lastFrame.size
        let scale = lastScale
        let windowID = targetWindowID
        // All overlay state stays on the main actor; only the capture calls
        // themselves suspend off it
        Task { @MainActor in
            defer { self.capturingStill = false }
            // Resolve the window once, then reuse the filter every frame:
            // re-fetching the whole shareable-content list 3x/sec was wasteful
            let filter: SCContentFilter
            if let cached = self.cachedFilter {
                filter = cached
            } else {
                guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                      let target = content.windows.first(where: { $0.windowID == windowID }) else { return }
                filter = SCContentFilter(desktopIndependentWindow: target)
                self.cachedFilter = filter
            }
            let config = SCStreamConfiguration()
            config.width = max(1, Int(size.width * scale))
            config.height = max(1, Int(size.height * scale))
            config.showsCursor = false
            config.ignoreShadowsDisplay = true
            config.ignoreShadowsSingleWindow = true
            guard let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
                self.cachedFilter = nil // window may have changed; re-resolve next time
                return
            }
            guard !self.stoppedOverlay else { return }
            self.contentLayer?.contents = cgImage
            self.gotFreshContent()
            self.removePlaceholder()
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
    private var screenObserver: Any?
    private var clickView: ClickThroughToTargetView?
    private var lastContentTime: TimeInterval = 0
    private var downgradedAt: TimeInterval?
    private var pressPoint: CGPoint?
    private var pressButton: CGMouseButton = .left
    private var siblingWindowIDs: Set<CGWindowID> = []
    private var nonSiblingChecked: [CGWindowID: TimeInterval] = [:]

    private var streamGeneration = 0
    private var captureFailures = 0
    private var captureRetry: DispatchWorkItem?

    private func startStreamIfNeeded() {
        guard !streamActive else { return }
        streamActive = true
        // Each start gets its own generation: a start that finishes after a
        // stop (or after a newer start) knows it is stale and shuts itself
        // down instead of running on, unowned, with the capture pill lit
        streamGeneration += 1
        let generation = streamGeneration
        Task { @MainActor in await self.startCapture(generation: generation) }
    }

    private func stopStream() {
        streamActive = false
        streamGeneration += 1
        captureRetry?.cancel()
        captureRetry = nil
        stream?.stopCapture { _ in }
        stream = nil
    }

    // A capture error is not proof the window closed: sleep, the lock screen
    // and "Stop Sharing" all end a stream too. Only unpin when the window is
    // really gone; otherwise back off and try again, and if streaming keeps
    // failing fall back to periodic stills so the pin stays live.
    private func captureFailed(generation: Int) {
        guard generation == streamGeneration, !stoppedOverlay else { return }
        stream?.stopCapture { _ in } // harmless if the system already ended it
        stream = nil
        streamActive = false
        guard Self.windowExists(targetWindowID) else {
            print("PinOverlay: target window disappeared")
            onTargetGone?()
            return
        }
        captureFailures += 1
        if captureFailures >= 3, #available(macOS 14.0, *) {
            print("PinOverlay: stream keeps failing, switching this pin to snapshots")
            style = .snapshot
            downgradedAt = ProcessInfo.processInfo.systemUptime
            if overlayWindow?.isVisible == true { startSnapshotRefresh() }
            return
        }
        let delay = min(8, pow(2, Double(captureFailures - 1)))
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stoppedOverlay else { return }
            self.captureRetry = nil
            if self.style == .mirror, self.overlayWindow?.isVisible == true {
                self.startStreamIfNeeded()
            }
        }
        captureRetry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // Looked up by ID, not through a window list: the list queries leave out
    // windows that are merely off screen, so a minimised window, a hidden app
    // or a window on another Space all read as "closed" and lost their pin
    private static func windowExists(_ windowID: CGWindowID) -> Bool {
        var id = UInt(windowID)
        let ids = withUnsafeMutablePointer(to: &id) { pointer in
            CFArrayCreate(nil, UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: UnsafeRawPointer?.self), 1, nil)
        }
        guard let descriptions = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]] else { return true }
        return !descriptions.isEmpty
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
            // A tap completes on mouse-up, so the chip can hide right away
            let chip = GhostChipView(icon: appIcon, name: appName ?? "Pinned window") { [weak self] in
                self?.suppressShowUntil = ProcessInfo.processInfo.systemUptime + 1
                self?.onActivateTarget?()
                self?.hide(keepWarm: false)
            }
            window.contentView = NSHostingView(rootView: chip)
        } else {
            let view = ClickThroughToTargetView()
            view.onPress = { [weak self] point, button in self?.mirrorPressed(at: point, button: button) }
            view.onRelease = { [weak self] in self?.mirrorReleased() }
            clickView = view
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

    private func gotFreshContent() {
        lastContentTime = ProcessInfo.processInfo.systemUptime
        if overlayWindow?.alphaValue == 0 {
            overlayWindow?.alphaValue = 1
        }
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

    @MainActor
    private func startCapture(generation: Int) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard generation == streamGeneration else { return }
            guard let target = content.windows.first(where: { $0.windowID == targetWindowID }) else {
                print("PinOverlay: window \(targetWindowID) not found in shareable content")
                captureFailed(generation: generation)
                return
            }

            let filter = SCContentFilter(desktopIndependentWindow: target)
            let config = mirrorConfig(width: target.frame.width, height: target.frame.height, scale: lastScale)
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            try await stream.startCapture()
            // The mirror may have hidden, or been restarted, while capture
            // was spinning up; this stream then belongs to nobody
            guard generation == streamGeneration, streamActive else {
                try? await stream.stopCapture()
                return
            }
            self.stream = stream
            print("PinOverlay: capture started (\(config.width)x\(config.height))")
            // The window may have been resized or changed display while the
            // stream was starting, when there was no stream yet to reconfigure
            let current = mirrorConfig(width: lastFrame.width, height: lastFrame.height, scale: lastScale)
            if current.width != config.width || current.height != config.height {
                try? await stream.updateConfiguration(current)
            }
        } catch {
            print("PinOverlay: capture failed: \(error)")
            captureFailed(generation: generation)
        }
    }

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

        // Mid-click on the mirror: hold still until the button is released
        // (see mirrorPressed). The mouse-up normally ends this; the button
        // check covers an up event that never reached the view.
        if pressPoint != nil {
            if CGEventSource.buttonState(.combinedSessionState, button: pressButton) { return }
            mirrorReleased()
        }

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
        let ownPID = NSRunningApplication.current.processIdentifier
        let hitArea = lastFrame.insetBy(dx: 2, dy: 2)

        // Backstop for the same window-server quirk: if the mirror is on
        // screen while AppKit has it down as hidden, take it off again
        if let window = overlayWindow, !window.isVisible, window.windowNumber > 0,
           list.contains(where: { ($0[kCGWindowNumber as String] as? Int) == window.windowNumber }) {
            window.orderOut(nil)
        }

        // Front to back, everything above the target: an ordinary window
        // covering it summons the mirror; other pinned windows above it are
        // collected so the mirror can leave them showing through
        var covered = false
        var peerRects: [CGRect] = []
        var targetBounds: CGRect?
        for entry in list {
            let number = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init)
            if number == targetWindowID {
                if let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary {
                    targetBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
                }
                break // reached the target; nothing below it can cover it
            }
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID,
                  let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  Self.canObscure(entry, bounds: bounds),
                  bounds.intersects(hitArea) else { continue }
            // Another pinned window covering this one is not an adversary
            if let number, isPinnedPeer?(number) == true {
                peerRects.append(bounds)
                continue
            }
            guard !covered else { continue }
            // The target's own app covers it too: a call popup buried by the
            // browser's main window is as hidden as one buried by another app.
            // Only its real windows count, though — a menu or tooltip opened
            // from the pinned window must not summon the mirror over itself.
            if pid == targetOwnerPID {
                guard let number, isSiblingWindow(number) else { continue }
            }
            covered = true
        }

        guard let frame = targetBounds else {
            // Off screen: one extra query distinguishes a closed window (gone)
            // from a minimised one (still pinned, overlay just hidden)
            if Self.windowExists(targetWindowID) {
                hide(keepWarm: false)
            } else if !stoppedOverlay {
                print("PinOverlay: target window disappeared")
                onTargetGone?()
            }
            return
        }

        // Follow the window first, so the mirror never shows at a stale spot
        let scale = Self.backingScale(for: frame)
        if frame != lastFrame || scale != lastScale {
            let captureChanged = frame.size != lastFrame.size || scale != lastScale
            lastFrame = frame
            lastScale = scale
            overlayWindow?.setFrame(Self.appKitRect(fromCGRect: style == .ghost ? Self.chipRect(over: frame) : frame), display: true)
            if style == .mirror, captureChanged, let stream {
                stream.updateConfiguration(mirrorConfig(width: frame.width, height: frame.height, scale: scale)) { error in
                    if let error { print("PinOverlay: resize reconfigure failed: \(error)") }
                }
            }
        }

        if covered {
            if style == .ghost {
                // The chip is too small to share: a pinned window over its
                // spot simply wins
                let chip = Self.chipRect(over: frame)
                if peerRects.contains(where: { $0.intersects(chip) }) {
                    hide()
                    return
                }
            } else {
                // Two overlapping pins: the one in front stays visible through
                // a hole in this mirror, instead of this pin giving up entirely
                // (the old behaviour) or the two mirrors fighting for the top
                cutHoles(for: peerRects, in: frame)
            }
            show()
        } else if !peerRects.isEmpty {
            hide() // only another pinned window covers this one: stand down
        } else {
            // Nothing covering. If the target's app is frontmost the user
            // clicked into it: drop capture now so the system pill clears.
            let targetFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetOwnerPID
            hide(keepWarm: !targetFrontmost)
        }
    }

    // Windows the window server lists at the normal level but that hide
    // nothing: fully transparent helper windows and slivers a few points wide
    private static func canObscure(_ entry: [String: Any], bounds: CGRect) -> Bool {
        let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
        return alpha > 0.02 && bounds.width >= 8 && bounds.height >= 8
    }

    // Punch transparent holes in the mirror where other pinned windows sit in
    // front of this one. Transparent regions of a non-opaque window also let
    // clicks through to whatever is underneath.
    private func cutHoles(for peerRects: [CGRect], in frame: CGRect) {
        guard let layer = contentLayer else { return }
        let bounds = CGRect(origin: .zero, size: frame.size)
        // Window-server rects are top-left based; the layer is bottom-left
        let holes = peerRects
            .map { CGRect(x: $0.minX - frame.minX, y: frame.maxY - $0.maxY, width: $0.width, height: $0.height).intersection(bounds) }
            .filter { !$0.isNull && !$0.isEmpty }
        guard holes != maskedHoles || frame.size != maskedSize else { return }
        maskedHoles = holes
        maskedSize = frame.size
        clickView?.holes = holes

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if holes.isEmpty {
            layer.mask = nil
        } else {
            let path = CGMutablePath()
            path.addRect(bounds)
            holes.forEach { path.addRect($0) }
            let mask = CAShapeLayer()
            mask.frame = bounds
            mask.path = path
            mask.fillRule = .evenOdd
            layer.mask = mask
        }
        CATransaction.commit()
    }

    // MARK: - Click-through

    // A click on the mirror is a click on the window it stands for: bring the
    // real window forward, then hand it the click, so one click does what it
    // would have done had the window really been on top.
    //
    // The mirror must stay put until the button comes back up. Ordering a
    // window out from inside its own mouse-down does not stick: the window
    // server puts it back on screen when the click completes, while AppKit
    // goes on believing it is hidden — a frozen mirror stuck over the real
    // window. So: activate on the way down, hide and pass the click on once
    // the button is released.
    private func mirrorPressed(at point: CGPoint, button: CGMouseButton) {
        pressPoint = point
        pressButton = button
        onActivateTarget?() // starts the real window on its way up at once
    }

    private func mirrorReleased() {
        guard let point = pressPoint else { return }
        pressPoint = nil
        let now = ProcessInfo.processInfo.systemUptime
        suppressShowUntil = now + 1
        // Again, now the click is over: the click itself makes Pinnacle the
        // active app just after mouse-down, undoing the first hand-over and
        // leaving the keyboard pointed at nothing
        onActivateTarget?()
        hide(keepWarm: false)
        forwardClick(at: point, button: pressButton, deadline: now + 1)
    }

    private func forwardClick(at point: CGPoint, button: CGMouseButton, deadline: TimeInterval) {
        guard !stoppedOverlay, AXIsProcessTrusted(),
              ProcessInfo.processInfo.systemUptime < deadline else { return }
        // Moving away or holding on means a drag or a change of mind, and a
        // late synthetic click would land somewhere the user no longer is
        if let cursor = CGEvent(source: nil)?.location,
           hypot(cursor.x - point.x, cursor.y - point.y) > 4 { return }

        let buttonDown = CGEventSource.buttonState(.combinedSessionState, button: button)
        // Wait for the app to be active as well as on top: a click that lands
        // first only activates it and is otherwise swallowed
        let active = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetOwnerPID
        if !buttonDown, active, Self.topmostWindow(at: point) == targetWindowID {
            let source = CGEventSource(stateID: .combinedSessionState)
            let types: [CGEventType] = button == .right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
            for type in types {
                let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
                event?.flags = [] // a plain click, whatever modifier state the source carries
                event?.setIntegerValueField(.mouseEventClickState, value: 1)
                event?.setIntegerValueField(.eventSourceUserData, value: Self.syntheticClickTag)
                event?.post(tap: .cghidEventTap)
            }
            return
        }
        // The real window is not on top at that spot yet; look again shortly
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.forwardClick(at: point, button: button, deadline: deadline)
        }
    }

    // The ordinary window a click at this point would land on, or nil while
    // one of Pinnacle's own windows is still in the way
    private static func topmostWindow(at point: CGPoint) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let ownPID = NSRunningApplication.current.processIdentifier
        for entry in list {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  canObscure(entry, bounds: bounds), bounds.contains(point) else { continue }
            if pid == ownPID { return nil }
            // Anything above the mirror's own level let the original click
            // through to the mirror, so it will let this one through as well
            guard layer == 0 else { continue }
            return (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init)
        }
        return nil
    }

    // Whether a window of the target's own app is one of its standard,
    // user-facing windows (as opposed to a tooltip, menu or other helper the
    // window server also reports at the normal level). The window server does
    // not say, so ask Accessibility, and remember the answer: this runs on
    // every tick while such a window sits above the target.
    private func isSiblingWindow(_ windowID: CGWindowID) -> Bool {
        if siblingWindowIDs.contains(windowID) { return true }
        // A window that just opened may not be listed yet, so a "no" is only
        // trusted briefly
        let now = ProcessInfo.processInfo.systemUptime
        if let checked = nonSiblingChecked[windowID], now - checked < 1 { return false }

        guard let standard = Self.siblingWindowIDs(of: targetOwnerPID, timeout: 0.25) else {
            nonSiblingChecked[windowID] = now
            return false
        }
        // Replaced wholesale so closed windows don't accumulate
        siblingWindowIDs = standard
        nonSiblingChecked = nonSiblingChecked.filter { now - $0.value < 1 }
        if standard.contains(windowID) { return true }
        nonSiblingChecked[windowID] = now
        return false
    }

    // IDs of an app's ordinary top-level windows: those Accessibility calls
    // standard, plus subrole-less ones big enough to be a real window (games
    // and cross-platform toolkits). Dialogs are left out on purpose: one
    // opened from the pinned window must not summon the mirror over itself.
    // nil when the app did not answer.
    static func siblingWindowIDs(of pid: pid_t, timeout: Float) -> Set<CGWindowID>? {
        let axApp = AXUIElementCreateApplication(pid)
        // Callers are on the main thread: never wait long on a beachballing app
        AXUIElementSetMessagingTimeout(axApp, timeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        var ids: Set<CGWindowID> = []
        for window in windows {
            AXUIElementSetMessagingTimeout(window, timeout)
            var subroleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subroleRef)
            switch subroleRef as? String {
            case "AXStandardWindow":
                break
            case nil, "AXUnknown":
                var sizeRef: CFTypeRef?
                var size = CGSize.zero
                guard AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
                      let sizeValue = sizeRef, CFGetTypeID(sizeValue) == AXValueGetTypeID(),
                      AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
                      size.width >= 120, size.height >= 80 else { continue }
            default:
                continue
            }
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(window, &id) == .success, id != 0 {
                ids.insert(id)
            }
        }
        return ids
    }

    private func mirrorConfig(width: CGFloat, height: CGFloat, scale: CGFloat) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = max(1, Int(width * scale))
        config.height = max(1, Int(height * scale))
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

    // Pixel density of the display the window is (mostly) on. The main
    // display's density is wrong for a pin living on a second screen.
    private static func backingScale(for frame: CGRect) -> CGFloat {
        let rect = appKitRect(fromCGRect: frame)
        var bestArea: CGFloat = 0
        var scale = NSScreen.main?.backingScaleFactor ?? 2.0
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(rect)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                scale = screen.backingScaleFactor
            }
        }
        return scale
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let pixelBuffer = sampleBuffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return }
        captureFailures = 0
        contentLayer?.contents = surface
        gotFreshContent()
        removePlaceholder()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            // Only the stream currently in use counts; one we stopped or
            // replaced ourselves ending is not a failure
            guard let self, stream === self.stream, !self.stoppedOverlay else { return }
            print("PinOverlay: stream stopped: \(error)")
            self.captureFailed(generation: self.streamGeneration)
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

// Clicking the mirror goes to the real window instead of whatever sits under it
private final class ClickThroughToTargetView: NSView {
    // Press reports the position in global (top-left) screen coordinates
    var onPress: ((CGPoint, CGMouseButton) -> Void)?
    var onRelease: (() -> Void)?
    // Regions cut out of the mirror for other pinned windows; not ours to handle
    var holes: [CGRect] = []

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return holes.contains(where: { $0.contains(local) }) ? nil : super.hitTest(point)
    }

    // The mirror never becomes key, so every click on it is a "first" click
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { press(event, .left) }
    override func mouseUp(with event: NSEvent) { onRelease?() }
    // A right-click on the mirror opens the real window's context menu
    override func rightMouseDown(with event: NSEvent) { press(event, .right) }
    override func rightMouseUp(with event: NSEvent) { onRelease?() }

    private func press(_ event: NSEvent, _ button: CGMouseButton) {
        guard let cgEvent = event.cgEvent,
              cgEvent.getIntegerValueField(.eventSourceUserData) != PinOverlay.syntheticClickTag else { return }
        onPress?(cgEvent.location, button)
    }
}
