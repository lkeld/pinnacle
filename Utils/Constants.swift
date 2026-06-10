import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    // Global hotkey, so plain ctrl+Z would swallow terminal job control (SIGTSTP) system-wide
    static let pinAppShortcut = Self("pinAppShortcut", default: .init(.z, modifiers: [.control, .option]))
}
