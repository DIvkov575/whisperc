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
