import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

@MainActor
final class GlobalHotkeys {
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?
    private var handlers: [UInt32: () -> Void] = [:]

    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        if eventHandler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(GetEventDispatcherTarget(), { _, event, userData -> OSStatus in
                guard let event = event, let userData = userData else { return noErr }
                var hkID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard status == noErr else { return status }
                let inst = Unmanaged<GlobalHotkeys>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    inst.handlers[hkID.id]?()
                }
                return noErr
            }, 1, &spec, selfPtr, &eventHandler)
        }
        unregister(id: id)
        handlers[id] = action
        var ref: EventHotKeyRef?
        let sig = OSType(0x4350_4454) // 'CPDT'
        let hkID = EventHotKeyID(signature: sig, id: id)
        RegisterEventHotKey(keyCode, modifiers, hkID, GetEventDispatcherTarget(), 0, &ref)
        if let ref { hotKeyRefs[id] = ref }
    }

    func unregister(id: UInt32) {
        if let ref = hotKeyRefs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        handlers.removeValue(forKey: id)
    }

    func unregisterAll() {
        for ref in hotKeyRefs.values { UnregisterEventHotKey(ref) }
        hotKeyRefs.removeAll()
        handlers.removeAll()
        if let eh = eventHandler {
            RemoveEventHandler(eh)
            eventHandler = nil
        }
    }
}

@MainActor
final class FnHotkeyMonitor {
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    private var fnDown = false
    private var fnDownTime: Date?
    private var fnComboUsed = false
    private var currentHoldMode: String = "raw"
    private var startedByCurrentHold = false
    private var latched = false
    private var debounceTask: Task<Void, Never>?

    private let onStart: (String) -> Void
    private let onStop: () -> Void
    private let onCancel: () -> Void
    private let onModeChange: (String) -> Void
    private let isRecording: () -> Bool

    init(
        isRecording: @escaping () -> Bool,
        onStart: @escaping (String) -> Void,
        onStop: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onModeChange: @escaping (String) -> Void
    ) {
        self.isRecording = isRecording
        self.onStart = onStart
        self.onStop = onStop
        self.onCancel = onCancel
        self.onModeChange = onModeChange
    }

    func start() {
        stop()
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags
            Task { @MainActor in self?.handleFlags(keyCode: keyCode, flags: flags) }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags
            Task { @MainActor in self?.handleFlags(keyCode: keyCode, flags: flags) }
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            Task { @MainActor in self?.handleKeyDown(keyCode: keyCode) }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            Task { @MainActor in self?.handleKeyDown(keyCode: keyCode) }
            return event
        }
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
    }

    func resetLatched() {
        latched = false
        startedByCurrentHold = false
        debounceTask?.cancel()
        debounceTask = nil
    }

    private func handleKeyDown(keyCode: UInt16) {
        if fnDown && !latched {
            // Another key pressed while holding Fn (e.g. Fn+Delete, Fn+Arrow) -> not dictation
            fnComboUsed = true
            debounceTask?.cancel()
            debounceTask = nil
            if startedByCurrentHold && isRecording() {
                startedByCurrentHold = false
                onCancel()
            }
        }
    }

    private func handleFlags(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        let nowFn = flags.contains(.function)
        let hasShift = flags.contains(.shift)
        let hasOtherMod = flags.contains(.command) || flags.contains(.control) || flags.contains(.option)

        // Allow pressing Shift right after Fn (within first 250ms) to select Fn+Shift (cpp)
        if fnDown && nowFn && keyCode != UInt16(kVK_Function) {
            if let t = fnDownTime, Date().timeIntervalSince(t) < 0.25 && hasShift && currentHoldMode != "cpp" {
                currentHoldMode = "cpp"
                onModeChange("cpp")
            }
            return
        }

        // Only react to the actual Fn / Globe key transitions (arrow keys also set .function)
        guard keyCode == UInt16(kVK_Function) else { return }

        if nowFn && !fnDown {
            // Fn pressed
            if hasOtherMod { return }
            fnDown = true
            fnComboUsed = false
            fnDownTime = Date()
            currentHoldMode = hasShift ? "cpp" : "raw"

            if latched && isRecording() {
                latched = false
                startedByCurrentHold = false
                onStop()
                return
            }

            startedByCurrentHold = false
            debounceTask?.cancel()
            let mode = currentHoldMode
            debounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, !Task.isCancelled, self.fnDown, !self.fnComboUsed, !self.isRecording() else { return }
                self.startedByCurrentHold = true
                self.onStart(self.currentHoldMode)
            }
            _ = mode
        } else if !nowFn && fnDown {
            // Fn released
            fnDown = false
            let elapsed = fnDownTime.map { Date().timeIntervalSince($0) } ?? 0
            fnDownTime = nil
            debounceTask?.cancel()
            debounceTask = nil

            if fnComboUsed {
                fnComboUsed = false
                startedByCurrentHold = false
                return
            }

            if startedByCurrentHold && isRecording() {
                if elapsed >= 0.35 {
                    // Hold-to-talk release -> stop & paste
                    startedByCurrentHold = false
                    onStop()
                } else {
                    // Quick tap -> keep recording hands-free until next Fn press
                    startedByCurrentHold = false
                    latched = true
                }
            } else if !isRecording() && elapsed < 0.35 {
                // Ultra-quick tap (<120ms) -> start hands-free toggle immediately
                latched = true
                onStart(currentHoldMode)
            }
        }
    }
}

enum AutoPaster {
    @MainActor
    static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)

        // Without Accessibility, CGEvent Cmd+V is silently dropped by macOS —
        // keep the result on the clipboard instead of restoring the old clipboard.
        guard AXIsProcessTrusted() else { return }

        // Post Cmd+V
        let src = CGEventSource(stateID: .hidSystemState)
        let vKey: CGKeyCode = 9 // 'v'
        if let down = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: false) {
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }

        // Restore previous clipboard shortly after target app reads Cmd+V
        if let saved {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if pb.string(forType: .string) == text {
                    pb.clearContents()
                    pb.setString(saved, forType: .string)
                }
            }
        }
    }
}
