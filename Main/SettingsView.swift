import SwiftUI
import KeyboardShortcuts
import LaunchAtLogin

struct SettingsView: View {
    @AppStorage("isAppPersistenceEnabled") private var isAppPersistenceEnabled: Bool = false
    @AppStorage("pinStyle") private var pinStyle: String = "mirror"
    @StateObject private var themeManager = ThemeManager.shared

    private let mint = Color(hex: "#58E5AF") ?? .green

    var body: some View {
        ZStack {
            LinearGradient(
                gradient: Gradient(colors: [Color(hex: "#1A5244")!, Color(hex: "#0B241E")!]),
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )
            .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    pinStyleCard
                    shortcutCard
                    startupCard
                    behaviorCard
                    appearanceCard
                }
                .padding(24)
            }
        }
        .frame(width: 540, height: 700)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 14) {
            LogoMark(width: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text("Pinnacle")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                Text("Settings · v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.5))
            }
            Spacer()
        }
        .padding(.bottom, 6)
    }

    // MARK: - Pin style
    private var pinStyleCard: some View {
        card(icon: "square.3.layers.3d.top.filled", title: "Pin Style") {
            VStack(spacing: 8) {
                styleRow(
                    key: "mirror",
                    icon: "play.rectangle.on.rectangle",
                    title: "Live Mirror",
                    detail: "Covered windows show a live view. macOS shows its capture indicator while the mirror is visible."
                )
                styleRow(
                    key: "snapshot",
                    icon: "camera.viewfinder",
                    title: "Snapshot",
                    detail: "Covered windows show a still image taken the moment they're covered. Capture lasts an instant, so no indicator lingers."
                )
                styleRow(
                    key: "ghost",
                    icon: "rectangle.dashed",
                    title: "Ghost Chip",
                    detail: "Covered windows show a small name card. No Screen Recording at all."
                )
                Text("Applies to the next pin.")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.35))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func styleRow(key: String, icon: String, title: String, detail: String) -> some View {
        let selected = pinStyle == key
        return Button(action: { withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { pinStyle = key } }) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(selected ? mint : .white.opacity(0.55))
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundColor(.white.opacity(0.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundColor(selected ? mint : .white.opacity(0.2))
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 11)
                    .fill(selected ? mint.opacity(0.1) : Color.white.opacity(0.03))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11)
                            .strokeBorder(selected ? mint.opacity(0.7) : .clear, lineWidth: 1.5)
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) pin style")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: - Shortcut
    private var shortcutCard: some View {
        card(icon: "command", title: "Keyboard Shortcut") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pin or unpin")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white)
                    Text("Opens the picker, or unpins the pinned window")
                        .font(.system(size: 11.5))
                        .foregroundColor(.white.opacity(0.5))
                }
                Spacer()
                KeyboardShortcuts.Recorder("", name: .pinAppShortcut)
            }
        }
    }

    // MARK: - Startup
    private var startupCard: some View {
        card(icon: "power", title: "Startup") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Launch at login")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white)
                    Text("Start Pinnacle automatically when you log in")
                        .font(.system(size: 11.5))
                        .foregroundColor(.white.opacity(0.5))
                }
                Spacer()
                LaunchAtLogin.Toggle()
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(mint)
            }
        }
    }

    // MARK: - Behavior
    private var behaviorCard: some View {
        card(icon: "gearshape.2", title: "Behavior") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Restore last pin")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white)
                    Text("Re-pin the last pinned app after a restart")
                        .font(.system(size: 11.5))
                        .foregroundColor(.white.opacity(0.5))
                }
                Spacer()
                Toggle("", isOn: $isAppPersistenceEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(mint)
            }
        }
    }

    // MARK: - Appearance
    private var appearanceCard: some View {
        card(icon: "paintbrush", title: "Appearance") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    ForEach(ThemeMode.allCases, id: \.rawValue) { mode in
                        themeButton(mode: mode)
                    }
                    Spacer()
                }

                Divider().background(Color.white.opacity(0.08))

                Text("Accent")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.5))
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(32), spacing: 10), count: 8),
                    spacing: 10
                ) {
                    ForEach(Colors.accentColors, id: \.hex) { color in
                        colorButton(color: color)
                    }
                }
            }
        }
    }

    private func themeButton(mode: ThemeMode) -> some View {
        let selected = themeManager.selectedThemeMode == mode
        return Button(action: {
            withAnimation(.easeInOut(duration: 0.2)) {
                themeManager.selectedThemeMode = mode
            }
        }) {
            HStack(spacing: 5) {
                Image(systemName: themeIcon(for: mode))
                    .font(.system(size: 11, weight: .medium))
                Text(mode.rawValue)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
            }
            .foregroundColor(selected ? Color(hex: "#0B241E")! : .white.opacity(0.7))
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(selected ? mint : Color.white.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(mode.rawValue) theme")
    }

    private func colorButton(color: (name: String, hex: String)) -> some View {
        let selected = themeManager.selectedAccentColorHex == color.hex
        return Button(action: {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                themeManager.setAccentColor(hex: color.hex)
            }
        }) {
            Circle()
                .fill(Color(hex: color.hex) ?? .blue)
                .frame(width: 24, height: 24)
                .overlay(
                    Circle()
                        .strokeBorder(Color.white, lineWidth: selected ? 2 : 0)
                )
                .scaleEffect(selected ? 1.12 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Select \(color.name)")
    }

    // MARK: - Card chrome
    private func card<Content: View>(icon: String, title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(mint)
                Text(title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.white.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
                )
        )
    }

    private func themeIcon(for mode: ThemeMode) -> String {
        switch mode {
        case .light:
            return "sun.max"
        case .dark:
            return "moon"
        default:
            return "circle.lefthalf.filled"
        }
    }
}

struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        SettingsView()
    }
}
