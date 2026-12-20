import Foundation
import AppKit
import PrismCamCore

/// Manages app-wide and global keyboard shortcuts for switching presets,
/// triggering transitions, toggling recording/streaming, muting audio, and overlays.
@MainActor
public final class HotkeyManager {
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var bindings: [HotkeyBinding] = []
    public var onAction: ((HotkeyAction) -> Void)?

    public init() {}

    deinit {
        if let m = localMonitor { NSEvent.removeMonitor(m) }
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
    }

    public func updateBindings(_ newBindings: [HotkeyBinding]) {
        self.bindings = newBindings
        ensureMonitorsInstalled()
    }

    public func stop() {
        if let m = localMonitor {
            NSEvent.removeMonitor(m)
            localMonitor = nil
        }
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
    }

    private func ensureMonitorsInstalled() {
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                if self.handleEvent(event) {
                    return nil
                }
                return event
            }
        }
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                Task { @MainActor [weak self] in
                    _ = self?.handleEvent(event)
                }
            }
        }
    }

    @discardableResult
    public func handleEvent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        // Ignore shortcuts while typing in a text field if no command/control modifier is held
        let hasPrimaryModifier = flags.contains(.command) || flags.contains(.control)
        if !hasPrimaryModifier,
           let responder = NSApp.keyWindow?.firstResponder,
           responder is NSTextView {
            return false
        }
        guard let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty else {
            return false
        }

        for binding in bindings {
            let expected = binding.keyEquivalent.lowercased()
            guard chars == expected else { continue }
            // Require Command or Control on every shortcut (blocks bare, Shift-only, and Option-only hijacks)
            guard binding.command || binding.control else { continue }
            var expectedFlags: NSEvent.ModifierFlags = []
            if binding.command { expectedFlags.insert(.command) }
            if binding.shift { expectedFlags.insert(.shift) }
            if binding.option { expectedFlags.insert(.option) }
            if binding.control { expectedFlags.insert(.control) }
            if flags == expectedFlags {
                onAction?(binding.action)
                return true
            }
        }
        return false
    }
}
