import SwiftUI
import ScreenCaptureKit

// Permission state is always read live from the system, never cached: that is
// what lets onboarding resume at exactly the incomplete step after a relaunch.
enum Permissions {
    // Single source of truth, same call the pin engine uses. (A systemwide AX
    // probe was tried as a staleness workaround; on macOS 26 it reports trusted
    // for untrusted processes, which split onboarding from reality.)
    static var accessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    static var screenRecordingGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    // Raising another app's window stopped working on macOS 26, so the mirror
    // engine (and its Screen Recording permission) is only required there
    static var screenRecordingRequired: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
    }
}

final class OnboardingModel: ObservableObject {
    enum Step: Int, Comparable {
        case welcome, accessibility, screenRecording, finish
        static func < (lhs: Step, rhs: Step) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    @Published var step: Step
    @Published var accessibilityGranted = Permissions.accessibilityGranted
    @Published var screenRecordingGranted = Permissions.screenRecordingGranted

    var onFinished: (() -> Void)?
    private let defaults = UserDefaults.standard
    private var promptedScreenRecording = false
    private var advanceScheduled = false

    init() {
        // Genuine first run starts at the welcome screen; a relaunch mid-setup
        // (e.g. after granting Screen Recording) resumes at whatever's left
        if defaults.bool(forKey: "hasSeenWelcome") || defaults.bool(forKey: "hasCompletedOnboarding") {
            step = Self.firstIncompleteStep() ?? .finish
        } else {
            step = .welcome
        }
    }

    static func firstIncompleteStep() -> Step? {
        if !Permissions.accessibilityGranted { return .accessibility }
        if Permissions.screenRecordingRequired && !Permissions.screenRecordingGranted { return .screenRecording }
        return nil
    }

    var steps: [Step] {
        Permissions.screenRecordingRequired
            ? [.welcome, .accessibility, .screenRecording, .finish]
            : [.welcome, .accessibility, .finish]
    }

    func refresh() {
        let ax = Permissions.accessibilityGranted
        let sr = Permissions.screenRecordingGranted
        if ax != accessibilityGranted {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { accessibilityGranted = ax }
        }
        if sr != screenRecordingGranted {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { screenRecordingGranted = sr }
        }
        // Never sit on a step that's already satisfied
        if (step == .accessibility && ax) || (step == .screenRecording && sr) {
            advanceSoon()
        }
    }

    // Let the granted checkmark land before sliding to the next step
    private func advanceSoon() {
        guard !advanceScheduled else { return }
        advanceScheduled = true
        let scheduledFrom = step
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.advanceScheduled = false
            // Continue may have been clicked in the meantime; advancing again
            // would skip a whole step (Screen Recording, typically)
            guard self?.step == scheduledFrom else { return }
            self?.advance()
        }
    }

    // Skip permission steps that are already granted (e.g. carried over from a
    // previous install) so nobody lands on a step with nothing left to do
    func advance() {
        if step == .welcome {
            defaults.set(true, forKey: "hasSeenWelcome")
        }
        guard let index = steps.firstIndex(of: step) else { return }
        var next = index + 1
        while next < steps.count {
            let candidate = steps[next]
            if candidate == .accessibility && Permissions.accessibilityGranted { next += 1; continue }
            if candidate == .screenRecording && Permissions.screenRecordingGranted { next += 1; continue }
            break
        }
        guard next < steps.count else { return }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            step = steps[next]
        }
    }

    func requestAccessibility() {
        // The system dialog deep-links into the right Settings pane and adds
        // Pinnacle to the list; no second dialog of our own
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        AXIsProcessTrustedWithOptions(options)
    }

    func requestScreenRecording() {
        // macOS shows its own prompt only once per install; after that the
        // request does nothing, so go straight to the Settings pane. Remembered
        // across launches, or the first click after a relaunch was a dead one.
        if promptedScreenRecording || defaults.bool(forKey: "promptedScreenRecording") {
            openSettings(pane: "Privacy_ScreenCapture")
        } else {
            promptedScreenRecording = true
            defaults.set(true, forKey: "promptedScreenRecording")
            CGRequestScreenCaptureAccess()
        }
    }

    func openSettings(pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    func skipScreenRecording() {
        UserDefaults.standard.set(true, forKey: "skippedScreenRecording")
        advance()
    }

    // Screen Recording only takes effect at process launch; macOS usually
    // offers quit-and-reopen itself, this is the fallback
    func relaunch() {
        let path = Bundle.main.bundleURL.path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5; /usr/bin/open \"\(path)\""]
        try? task.run()
        NSApp.terminate(nil)
    }

    func finish() {
        defaults.set(true, forKey: "hasCompletedOnboarding")
        onFinished?()
    }
}

struct OnboardingView: View {
    @StateObject private var model = OnboardingModel()
    let onFinished: () -> Void

    private let poll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            LinearGradient(
                gradient: Gradient(colors: [Color(hex: "#1A5244")!, Color(hex: "#0B241E")!]),
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                LogoMark(width: 150)
                    .padding(.top, 44)
                    .padding(.bottom, 28)

                stepBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                StepDots(steps: model.steps.count, current: model.steps.firstIndex(of: model.step) ?? 0)
                    .padding(.bottom, 28)
            }
        }
        .frame(width: 480, height: 600)
        .preferredColorScheme(.dark)
        .onAppear { model.onFinished = onFinished }
        .onReceive(poll) { _ in model.refresh() }
    }

    @ViewBuilder
    private var stepBody: some View {
        switch model.step {
        case .welcome:
            StepContainer {
                Text("Pinnacle")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                Text("Keep any window on top of everything else.")
                    .font(.system(size: 15))
                    .foregroundColor(.white.opacity(0.65))
                    .padding(.bottom, 18)
                Button("Get Started") { model.advance() }
                    .buttonStyle(MintButtonStyle())
            }
        case .accessibility:
            PermissionStep(
                icon: "accessibility",
                title: "Accessibility",
                blurb: "Pinnacle uses the Accessibility API to find and raise the windows you pin. macOS asks you to allow this once.",
                granted: model.accessibilityGranted,
                grantTitle: "Grant Access",
                onGrant: { model.requestAccessibility() },
                onManual: { model.openSettings(pane: "Privacy_Accessibility") },
                onContinue: { model.advance() },
                footer: "Granted it but still stuck? Relaunch Pinnacle",
                onFooter: { model.relaunch() }
            )
        case .screenRecording:
            PermissionStep(
                icon: "rectangle.dashed.badge.record",
                title: "Screen Recording",
                blurb: "On macOS 26, pinned windows stay visible through a live mirror. Reading another window's pixels requires Screen Recording — nothing is recorded or saved.",
                granted: model.screenRecordingGranted,
                grantTitle: "Grant Access",
                onGrant: { model.requestScreenRecording() },
                onManual: { model.openSettings(pane: "Privacy_ScreenCapture") },
                onContinue: { model.advance() },
                footer: "Already granted it? macOS only applies this at launch — Relaunch Pinnacle",
                onFooter: { model.relaunch() }
            )
            .toolbarSkip("Skip for now") { model.skipScreenRecording() }
        case .finish:
            StepContainer {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundColor(Color(hex: "#58E5AF")!)
                    .padding(.bottom, 6)
                Text("You're all set")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                VStack(spacing: 10) {
                    Text("Press the shortcut, pick a window, and it stays on top.")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.65))
                    HStack(spacing: 6) {
                        KeyCap("⌃")
                        KeyCap("⌥")
                        KeyCap("Z")
                    }
                    Text("Pinnacle lives in your menu bar — look for the layers icon.")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.45))
                }
                .padding(.bottom, 18)
                Button("Start Pinning") { model.finish() }
                    .buttonStyle(MintButtonStyle())
            }
        }
    }
}

private struct StepContainer<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 12) { content }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 44)
            .transition(.asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            ))
    }
}

private struct PermissionStep: View {
    let icon: String
    let title: String
    let blurb: String
    let granted: Bool
    let grantTitle: String
    let onGrant: () -> Void
    let onManual: () -> Void
    let onContinue: () -> Void
    let footer: String?
    let onFooter: (() -> Void)?
    var skipTitle: String?
    var onSkip: (() -> Void)?

    var body: some View {
        StepContainer {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundColor(Color(hex: "#58E5AF")!)
                Text(title)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
            }

            Text(blurb)
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 6)

            statusPill
                .padding(.bottom, 12)

            if granted {
                Button("Continue") { onContinue() }
                    .buttonStyle(MintButtonStyle())
            } else {
                Button(grantTitle) { onGrant() }
                    .buttonStyle(MintButtonStyle())
                Button("Open System Settings manually") { onManual() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.45))
                if let footer, let onFooter {
                    Button(footer) { onFooter() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundColor(Color(hex: "#58E5AF")!.opacity(0.8))
                        .padding(.top, 2)
                }
                if let skipTitle, let onSkip {
                    Button(skipTitle) { onSkip() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.3))
                        .padding(.top, 10)
                }
            }
        }
    }

    private var statusPill: some View {
        HStack(spacing: 7) {
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(Color(hex: "#58E5AF")!)
                Text("Granted")
                    .foregroundColor(Color(hex: "#58E5AF")!)
            } else {
                PulsingDot()
                Text("Waiting for permission…")
                    .foregroundColor(.white.opacity(0.55))
            }
        }
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(
            Capsule().fill(Color.white.opacity(granted ? 0.12 : 0.06))
        )
    }
}

private extension PermissionStep {
    func toolbarSkip(_ title: String, action: @escaping () -> Void) -> PermissionStep {
        var copy = self
        copy.skipTitle = title
        copy.onSkip = action
        return copy
    }
}

private struct PulsingDot: View {
    @State private var pulsing = false

    var body: some View {
        Circle()
            .fill(Color(hex: "#58E5AF")!.opacity(0.9))
            .frame(width: 8, height: 8)
            .scaleEffect(pulsing ? 1.0 : 0.6)
            .opacity(pulsing ? 1.0 : 0.5)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulsing = true
                }
            }
    }
}

private struct StepDots: View {
    let steps: Int
    let current: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<steps, id: \.self) { i in
                Capsule()
                    .fill(i == current ? Color(hex: "#58E5AF")! : Color.white.opacity(0.18))
                    .frame(width: i == current ? 22 : 7, height: 7)
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: current)
            }
        }
    }
}

private struct KeyCap: View {
    let label: String
    init(_ label: String) { self.label = label }

    var body: some View {
        Text(label)
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundColor(.white)
            .frame(width: 34, height: 34)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.white.opacity(0.1))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )
            )
    }
}

struct MintButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(Color(hex: "#0B241E")!)
            .padding(.horizontal, 26)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(hex: "#58E5AF")!)
            )
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// The app icon's plate stack, alive: the mint plate floats gently
struct LogoMark: View {
    let width: CGFloat
    var animatesIn: Bool = true
    @State private var floating = false
    @State private var assembled = false

    var body: some View {
        let dy = width * 0.19
        let lift = width * 0.30

        ZStack {
            IsoPlate(top: Color(hex: "#1E5F4D")!, left: Color(hex: "#143F33")!, right: Color(hex: "#10342B")!, width: width)
                .offset(y: dy)
                .opacity(assembled ? 1 : 0)
            IsoPlate(top: Color(hex: "#27735D")!, left: Color(hex: "#1A4E3F")!, right: Color(hex: "#154236")!, width: width)
                .opacity(assembled ? 1 : 0)
            IsoPlate(top: Color(hex: "#58E5AF")!, left: Color(hex: "#30B284")!, right: Color(hex: "#289871")!, width: width)
                .offset(y: assembled ? -lift + (floating ? -6 : 0) : 0)
                .shadow(color: Color(hex: "#58E5AF")!.opacity(0.25), radius: 18, y: 6)
        }
        .frame(width: width, height: width * 0.95)
        .onAppear {
            if animatesIn {
                withAnimation(.spring(response: 0.7, dampingFraction: 0.7).delay(0.15)) {
                    assembled = true
                }
            } else {
                assembled = true
            }
            withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true).delay(0.9)) {
                floating = true
            }
        }
    }
}

private struct IsoPlate: View {
    let top: Color
    let left: Color
    let right: Color
    let width: CGFloat

    var body: some View {
        let hw = width / 2
        let hh = hw / 2
        let t = width * 0.098
        Canvas { ctx, _ in
            let cx = hw
            let cy = hh
            let pT = CGPoint(x: cx, y: cy - hh)
            let pR = CGPoint(x: cx + hw, y: cy)
            let pB = CGPoint(x: cx, y: cy + hh)
            let pL = CGPoint(x: cx - hw, y: cy)

            func face(_ pts: [CGPoint], _ color: Color) {
                var path = Path()
                path.addLines(pts)
                path.closeSubpath()
                ctx.fill(path, with: .color(color))
                ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 3, lineJoin: .round))
            }

            face([pL, pB, CGPoint(x: pB.x, y: pB.y + t), CGPoint(x: pL.x, y: pL.y + t)], left)
            face([pB, pR, CGPoint(x: pR.x, y: pR.y + t), CGPoint(x: pB.x, y: pB.y + t)], right)
            face([pT, pR, pB, pL], top)
        }
        .frame(width: width, height: hh * 2 + t)
    }
}
