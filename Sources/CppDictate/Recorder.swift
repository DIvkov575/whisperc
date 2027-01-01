import AVFoundation
import Foundation

final class LocalAudioTranscriber: @unchecked Sendable {
    private var recorder: AVAudioRecorder?
    private var currentURL: URL?
    private var serverProc: Process?
    private let serverLock = NSLock()
    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 45
        return URLSession(configuration: cfg)
    }()

    static let whisperBin = "/opt/homebrew/bin/whisper-cli"
    static let whisperServerBin = "/opt/homebrew/bin/whisper-server"
    static let serverHost = "127.0.0.1"
    static let serverPort = 18181
    static let serverURL = URL(string: "http://127.0.0.1:18181/inference")!

    static let cppPrompt = "C++ code dictation: for int i = 0; i < n; ++i; std::vector<int> std::unordered_map std::unique_ptr std::cout std::endl nullptr constexpr noexcept auto& const auto& emplace emplace_back push_back snake_case camelCase pascal_case semicolon open paren close paren open brace close brace double amp double equals not equals arrow colon colon"
    static let rawPrompt = "Technical terms: unordered_map, map, vector, emplace, emplace_back, push_back, nullptr, constexpr, noexcept, string_view, unique_ptr, shared_ptr, cout, endl, lambda, mutex, coroutine, C++."

    static var modelPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let turbo = "\(home)/.local/share/cpp-dictate/models/ggml-large-v3-turbo-q5_0.bin"
        if FileManager.default.fileExists(atPath: turbo) { return turbo }
        return "\(home)/.local/share/cpp-dictate/models/ggml-small.en-q5_1.bin"
    }

    var isRecording: Bool { recorder?.isRecording ?? false }

    func startServer() {
        serverLock.lock()
        defer { serverLock.unlock() }
        if let p = serverProc, p.isRunning { return }
        let model = Self.modelPath
        guard FileManager.default.fileExists(atPath: Self.whisperServerBin),
              FileManager.default.fileExists(atPath: model) else {
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.whisperServerBin)
        proc.arguments = [
            "-m", model,
            "--host", Self.serverHost,
            "--port", "\(Self.serverPort)",
            "-l", "en",
            "-nt",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            serverProc = proc
            DictateLog.write("whisper_server started pid=\(proc.processIdentifier) model=\(URL(fileURLWithPath: model).lastPathComponent)")
        } catch {
            DictateLog.write("whisper_server start_error=\(error.localizedDescription)")
        }
    }

    func stopServer() {
        serverLock.lock()
        let proc = serverProc
        serverProc = nil
        serverLock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    func startRecording() throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpp-dictate-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let rec = try AVAudioRecorder(url: tmpURL, settings: settings)
        guard rec.record() else {
            throw NSError(domain: "Recorder", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to start microphone recording (check Microphone permission)"
            ])
        }
        self.recorder = rec
        self.currentURL = tmpURL
    }

    func cancelRecording() {
        recorder?.stop()
        recorder = nil
        if let url = currentURL {
            try? FileManager.default.removeItem(at: url)
            currentURL = nil
        }
    }

    private static func cleanTranscript(_ raw: String) -> String {
        let text = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        let noise = ["[inaudible]", "[blank_audio]", "[silence]", "[music]", "(silence)", "(inaudible)", "(blank audio)"]
        if noise.contains(lower) || (text.hasPrefix("[") && text.hasSuffix("]") && text.count < 24) {
            return ""
        }
        return text
    }

    private func transcribeViaServer(wavURL: URL, prompt: String) async throws -> String {
        let boundary = "Boundary-\(UUID().uuidString)"
        let wavData = try Data(contentsOf: wavURL)
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        addField("response_format", "json")
        addField("language", "en")
        addField("temperature", "0.0")
        addField("prompt", prompt)
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wavData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: Self.serverURL)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let (data, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "WhisperServer", code: (resp as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return Self.cleanTranscript((obj?["text"] as? String) ?? "")
    }

    private func transcribeViaCLI(wavURL: URL, prompt: String) throws -> String {
        let model = Self.modelPath
        guard FileManager.default.fileExists(atPath: Self.whisperBin) else {
            throw NSError(domain: "Whisper", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Missing \(Self.whisperBin) (brew install whisper-cpp)"
            ])
        }
        guard FileManager.default.fileExists(atPath: model) else {
            throw NSError(domain: "Whisper", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Missing model at \(model)"
            ])
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.whisperBin)
        proc.arguments = ["-m", model, "-f", wavURL.path, "-nt", "-np", "-l", "en", "--prompt", prompt]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0 else {
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "Whisper", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "whisper-cli failed: \(errStr)"
            ])
        }
        return Self.cleanTranscript(String(data: outData, encoding: .utf8) ?? "")
    }

    func stopAndTranscribe(cppPrompt useCppPrompt: Bool = false) async throws -> String {
        guard let rec = recorder, let wavURL = currentURL else {
            throw NSError(domain: "Recorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Not recording"])
        }
        rec.stop()
        self.recorder = nil
        self.currentURL = nil
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: wavURL.path)[.size] as? Int) ?? 0
        let prompt = useCppPrompt ? Self.cppPrompt : Self.rawPrompt
        let t0 = Date()

        // Prefer warm whisper-server (no Metal model reload); fall back to whisper-cli if unavailable
        startServer()
        if let text = try? await transcribeViaServer(wavURL: wavURL, prompt: prompt) {
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            DictateLog.write("audio_stopped bytes=\(fileSize) stt=server stt_ms=\(ms)")
            return text
        }
        let text = try await Task.detached(priority: .userInitiated) {
            try self.transcribeViaCLI(wavURL: wavURL, prompt: prompt)
        }.value
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        DictateLog.write("audio_stopped bytes=\(fileSize) stt=cli stt_ms=\(ms)")
        return text
    }
}
