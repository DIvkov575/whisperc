# dictate-cli

Minimal native Swift 6 macOS menu bar app + CLI client for [`chud-dictated`](https://github.com/Chud-Investment-Group/chud-dictated).

Zero Electron, zero Tauri, zero WebView, zero third-party Swift packages (~`280 KB` release binary).

## Install

```bash
./install.sh
```

Idempotent installer that:
1. Installs `whisper-cpp` via Homebrew if missing.
2. Downloads `ggml-small.en-q5_1.bin` (`~181 MB`, runs locally on Apple Silicon Metal) if missing.
3. Builds & ad-hoc signs `/Applications/CppDictate.app` (scoped ATS exception for your Tailscale edge IP only).
4. Enrolls `mac-primary` from `herb` via `gurt` into `~/.config/cpp-dictate/credentials.json` (`0600` inside `0700`) if missing. *(Uses a `0600` file rather than Keychain so ad-hoc rebuilds never trigger ACL prompts; Keychain remains supported as fallback.)*
5. Registers a login LaunchAgent (`com.dmitriy.cpp-dictate`) and launches the menu bar app.
6. Verifies `--status` (mutual HMAC handshake) and `--test` end-to-end.

Override defaults with env vars: `CPP_DICTATE_ENDPOINT`, `CPP_DICTATE_DEVICE_ID`, `CPP_DICTATE_ATS_HOST`, `CPP_DICTATE_AUTOSTART=0`.

## Hotkeys

| Hotkey | Action |
|---|---|
| `Fn` | Raw dictation (hold-to-talk ≥350ms, or tap to toggle hands-free; local Whisper only) |
| `Fn+Shift` | C++ dictation (hold-to-talk ≥350ms, or tap to toggle; formatted via `chud-dictated`) |
| `Esc` | Cancel active recording (only captured while recording) |

Falls back to pasting raw transcript if the server or auth is unreachable.

## CLI

```bash
/Applications/CppDictate.app/Contents/MacOS/CppDictate --status
/Applications/CppDictate.app/Contents/MacOS/CppDictate --test "int snake case my val equals 42 semicolon"
/Applications/CppDictate.app/Contents/MacOS/CppDictate --enroll http://100.122.37.56:8015 mac-primary <secret_hex>
```
