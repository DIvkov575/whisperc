import AVFoundation
import Foundation

final class LocalAudioTranscriber: @unchecked Sendable {
    private var recorder: AVAudioRecorder?
    private var currentURL: URL?

    static let whisperBin = "/opt/homebrew/bin/whisper-cli"
    static let defaultModelPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.local/share/cpp-dictate/models/ggml-small.en-q5_1.bin"
    }()

    var isRecording: Bool { recorder?.isRecording ?? false }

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

    func stopAndTranscribe(cppPrompt: Bool = false) async throws -> String {
        guard let rec = recorder, let wavURL = currentURL else {
            throw NSError(domain: "Recorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Not recording"])
        }
        rec.stop()
        self.recorder = nil
        self.currentURL = nil
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: wavURL.path)[.size] as? Int) ?? 0
        DictateLog.write("audio_stopped bytes=\(fileSize)")

        guard FileManager.default.fileExists(atPath: Self.whisperBin) else {
            throw NSError(domain: "Whisper", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Missing \(Self.whisperBin) (brew install whisper-cpp)"
            ])
        }
        guard FileManager.default.fileExists(atPath: Self.defaultModelPath) else {
            throw NSError(domain: "Whisper", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Missing model at \(Self.defaultModelPath)"
            ])
        }

        let prompt = cppPrompt
            ? "C++ code dictation: for int i = 0; i < n; ++i; std::vector<int> std::unique_ptr nullptr constexpr noexcept auto& const auto& emplace_back push_back snake_case camelCase pascal_case semicolon open paren close paren open brace close brace double amp double equals not equals arrow colon colon"
            : nil

        return try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: Self.whisperBin)
            var args = [
                "-m", Self.defaultModelPath,
                "-f", wavURL.path,
                "-nt",
                "-np",
                "-l", "en",
            ]
            if let prompt {
                args.append(contentsOf: ["--prompt", prompt])
            }
            proc.arguments = args
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            var text = (String(data: outData, encoding: .utf8) ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard proc.terminationStatus == 0 else {
                let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw NSError(domain: "Whisper", code: Int(proc.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: "whisper-cli failed: \(errStr)"
                ])
            }
            // Drop Whisper non-speech placeholder tags so they never hit the LLM
            let lower = text.lowercased()
            let noise = ["[inaudible]", "[blank_audio]", "[silence]", "[music]", "(silence)", "(inaudible)", "(blank audio)"]
            if noise.contains(lower) || (text.hasPrefix("[") && text.hasSuffix("]") && text.count < 24) {
                text = ""
            }
            return text
        }.value
    }
}
