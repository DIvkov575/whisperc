import AppKit
import ApplicationServices
import AVFoundation
import Carbon.HIToolbox
import Foundation

enum DictateLog {
    static let url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/cpp-dictate.log")

    static func write(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path),
           let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: url)
        }
    }
}

@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let hotkeys = GlobalHotkeys()
    private var fnMonitor: FnHotkeyMonitor?
    private let transcriber = LocalAudioTranscriber()
    private var client: DictateAuthClient?
    private var activeMode: String = "cpp"
    private var busy = false

    private let statusLine = NSMenuItem(title: "Status: Ready", action: nil, keyEquivalent: "")
    private let permsLine = NSMenuItem(title: "Permissions: checking...", action: #selector(openAccessibility), keyEquivalent: "")
    private let lastLine = NSMenuItem(title: "Last: —", action: nil, keyEquivalent: "")
    private let serverLine = NSMenuItem(title: "Server: —", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let creds = Credentials.load() {
            client = DictateAuthClient(creds: creds)
            serverLine.title = "Server: \(creds.endpoint.host ?? creds.endpoint.absoluteString)"
        } else {
            serverLine.title = "Server: NOT ENROLLED"
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon("chevron.left.forwardslash.chevron.right", tint: nil)

        let menu = NSMenu()
        menu.delegate = self
        statusLine.isEnabled = false
        lastLine.isEnabled = false
        serverLine.isEnabled = false
        permsLine.target = self
        menu.addItem(statusLine)
        menu.addItem(permsLine)
        menu.addItem(serverLine)
        menu.addItem(lastLine)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Raw Dictate: Fn (hold or tap)", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "C++ Dictate: Fn+Shift (hold or tap)", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        let testItem = NSMenuItem(title: "Test Mutual Handshake", action: #selector(testHandshake), keyEquivalent: "t")
        testItem.target = self
        menu.addItem(testItem)
        let quitItem = NSMenuItem(title: "Quit CppDictate", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu
        refreshPermsLine()
        DictateLog.write("launched ax=\(AXIsProcessTrusted()) mic=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) default_mic=\(AVCaptureDevice.default(for: .audio)?.localizedName ?? "none")")

        // Warm local whisper-server + pre-warm mutual HMAC session on launch
        transcriber.startServer()
        if let client {
            Task.detached {
                if let s = try? await client.handshake() {
                    DictateLog.write("session_prewarmed model=\(s.model)")
                }
            }
        }

        // Request mic permission politely on first launch (Swift 6 safe)
        Task.detached {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            DictateLog.write("mic_request granted=\(granted)")
        }

        // Trigger the native macOS Accessibility prompt if not yet trusted
        if !AXIsProcessTrusted() {
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }

        // Fn = Raw Dictate, Fn+Shift = C++ Dictate (hold-to-talk >=350ms, or tap to toggle)
        let monitor = FnHotkeyMonitor(
            isRecording: { [weak self] in self?.transcriber.isRecording ?? false },
            onStart: { [weak self] mode in self?.startRecording(mode: mode) },
            onStop: { [weak self] in self?.stopAndProcess() },
            onCancel: { [weak self] in self?.cancelRecording() },
            onModeChange: { [weak self] mode in
                guard let self else { return }
                self.activeMode = mode
                if self.transcriber.isRecording {
                    self.statusLine.title = mode == "cpp" ? "Status: Recording (C++)..." : "Status: Recording (raw)..."
                }
            }
        )
        monitor.start()
        self.fnMonitor = monitor
        // NOTE: Esc (id: 3) is ONLY registered while recording is active so it never swallows Esc globally.
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshPermsLine()
    }

    private func refreshPermsLine() {
        let micOk = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let axOk = AXIsProcessTrusted()
        let mic = micOk ? "OK" : "MISSING"
        let ax = axOk ? "OK" : "MISSING"
        permsLine.title = "Mic: \(mic) | Paste(AX): \(ax)"
        permsLine.isEnabled = !axOk
    }

    @objc private func openAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func enableEscapeCancel() {
        hotkeys.register(id: 3, keyCode: UInt32(kVK_Escape), modifiers: 0) { [weak self] in
            self?.cancelRecording()
        }
    }

    private func disableEscapeCancel() {
        hotkeys.unregister(id: 3)
    }

    private func cancelRecording() {
        disableEscapeCancel()
        fnMonitor?.resetLatched()
        guard transcriber.isRecording else { return }
        transcriber.cancelRecording()
        statusLine.title = "Status: Cancelled"
        setIcon("chevron.left.forwardslash.chevron.right", tint: nil)
    }

    private func setIcon(_ symbol: String, tint: NSColor?) {
        guard let btn = statusItem?.button else { return }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "CppDictate")
        img?.isTemplate = (tint == nil)
        btn.image = img
        btn.contentTintColor = tint
    }

    private func startRecording(mode: String) {
        if busy || transcriber.isRecording { return }
        activeMode = mode
        do {
            try transcriber.startRecording()
            enableEscapeCancel()
            statusLine.title = mode == "cpp" ? "Status: Recording (C++)..." : "Status: Recording (raw)..."
            setIcon("mic.fill", tint: .systemRed)
        } catch {
            disableEscapeCancel()
            fnMonitor?.resetLatched()
            DictateLog.write("mic_start_error=\(error.localizedDescription)")
            statusLine.title = "Status: Mic error"
        }
    }

    private func stopAndProcess() {
        if busy || !transcriber.isRecording { return }
        disableEscapeCancel()
        fnMonitor?.resetLatched()
        busy = true
        let modeToUse = activeMode
        statusLine.title = "Status: Transcribing..."
        setIcon("waveform", tint: .systemOrange)
        Task {
            defer {
                self.busy = false
                self.setIcon("chevron.left.forwardslash.chevron.right", tint: nil)
            }
            do {
                let rawText = try await transcriber.stopAndTranscribe(cppPrompt: modeToUse == "cpp")
                DictateLog.write("transcribed mode=\(modeToUse) len=\(rawText.count) raw=\(rawText.debugDescription)")
                guard !rawText.isEmpty else {
                    statusLine.title = "Status: Empty audio"
                    return
                }
                let axOk = AXIsProcessTrusted()
                if modeToUse == "raw" || client == nil {
                    AutoPaster.paste(rawText)
                    DictateLog.write("pasted raw ax=\(axOk)")
                    lastLine.title = "Last (raw): \(rawText.prefix(40))"
                    statusLine.title = !axOk ? "Status: Copied (grant Accessibility to paste)" : (client == nil ? "Status: Ready (not enrolled)" : "Status: Ready")
                    return
                }
                statusLine.title = "Status: Formatting..."
                do {
                    let res = try await client!.format(text: rawText, mode: "cpp")
                    AutoPaster.paste(res.output)
                    DictateLog.write("formatted ms=\(Int(res.latencyMs)) ax=\(axOk) out=\(res.output.debugDescription)")
                    lastLine.title = "Last (\(Int(res.latencyMs))ms): \(res.output.prefix(40))"
                    statusLine.title = axOk ? "Status: Ready" : "Status: Copied (grant Accessibility to paste)"
                } catch {
                    // Safe fallback: paste raw transcript if server/auth unavailable
                    AutoPaster.paste(rawText)
                    DictateLog.write("format_error=\(error.localizedDescription) ax=\(axOk)")
                    lastLine.title = "Last (fallback): \(rawText.prefix(36))"
                    statusLine.title = "Status: Server error (\(error.localizedDescription.prefix(32)))"
                }
            } catch {
                DictateLog.write("transcribe_error=\(error.localizedDescription)")
                statusLine.title = "Status: Error (\(error.localizedDescription.prefix(36)))"
            }
        }
    }

    @objc private func testHandshake() {
        guard let client else {
            statusLine.title = "Status: Not enrolled"
            return
        }
        statusLine.title = "Status: Handshaking..."
        Task {
            do {
                let s = try await client.handshake()
                statusLine.title = "Status: Verified (\(s.model))"
            } catch {
                statusLine.title = "Status: Auth failed"
            }
        }
    }

    @objc private func quitApp() {
        transcriber.stopServer()
        fnMonitor?.stop()
        hotkeys.unregisterAll()
        NSApp.terminate(nil)
    }
}

@main
struct CppDictateMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if let first = args.first, first.hasPrefix("--") {
            Task.detached {
                do {
                    try await runCLI(args)
                    exit(0)
                } catch {
                    fputs("ERROR: \(error.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            dispatchMain()
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = MenuBarController()
            app.delegate = delegate
            withExtendedLifetime(delegate) {
                app.run()
            }
        }
    }

    static func runCLI(_ args: [String]) async throws {
        switch args[0] {
        case "--enroll":
            guard args.count == 4 else {
                fputs("Usage: CppDictate --enroll <endpoint_url> <device_id> <secret_hex>\n", stderr)
                exit(2)
            }
            try Credentials.save(endpoint: args[1], deviceID: args[2], secretHex: args[3])
            print("Saved credentials to macOS Keychain (service: \(KeychainStore.service)).")
        case "--status":
            guard let creds = Credentials.load() else {
                print("NOT ENROLLED")
                exit(1)
            }
            let client = DictateAuthClient(creds: creds)
            let ok = try await client.checkHealth()
            let sess = try await client.handshake()
            print("OK endpoint=\(creds.endpoint) device=\(creds.deviceID) health=\(ok) model=\(sess.model) session=\(sess.sessionID)")
        case "--test":
            guard let creds = Credentials.load() else {
                throw AuthError.missingCredentials
            }
            let text = args.count > 1
                ? args.dropFirst().joined(separator: " ")
                : "if ptr not equals null ptr double amp ptr arrow value double equals 42 open brace return true semicolon close brace"
            let client = DictateAuthClient(creds: creds)
            let t0 = Date()
            let res = try await client.format(text: text, mode: "cpp")
            let totalMs = Date().timeIntervalSince(t0) * 1000
            print("MODEL: \(res.model) | SERVER: \(Int(res.latencyMs))ms | TOTAL (incl handshake): \(Int(totalMs))ms")
            print(res.output)
        default:
            print("""
            CppDictate — minimal native macOS voice-to-C++ client
              (no args)                                 Launch menu bar app
              --enroll <url> <device_id> <secret_hex>   Store credentials in Keychain
              --status                                  Check /healthz + mutual HMAC handshake
              --test [spoken text]                      Handshake + format test clip
            """)
        }
    }
}
