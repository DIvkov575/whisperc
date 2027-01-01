#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_PATH="/Applications/CppDictate.app"
MODEL_DIR="$HOME/.local/share/cpp-dictate/models"
MODEL_PATH="$MODEL_DIR/ggml-large-v3-turbo-q5_0.bin"
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin"
CRED_DIR="$HOME/.config/cpp-dictate"
CRED_FILE="$CRED_DIR/credentials.json"
ENDPOINT="${CPP_DICTATE_ENDPOINT:-http://100.122.37.56:8015}"
DEVICE_ID="${CPP_DICTATE_DEVICE_ID:-mac-primary}"
EDGE_HOST="${CPP_DICTATE_ATS_HOST:-100.122.37.56}"
INSTALL_LAUNCH_AGENT="${CPP_DICTATE_AUTOSTART:-1}"
PLIST_PATH="$HOME/Library/LaunchAgents/com.dmitriy.cpp-dictate.plist"

echo "==> dictate-cli installer"

# 1. Prerequisites
if ! command -v swift >/dev/null 2>&1; then
    echo "ERROR: Swift toolchain not found. Run: xcode-select --install" >&2
    exit 1
fi
if ! command -v whisper-cli >/dev/null 2>&1; then
    echo "==> Installing whisper-cpp via Homebrew..."
    command -v brew >/dev/null 2>&1 || { echo "ERROR: Homebrew required to install whisper-cpp" >&2; exit 1; }
    brew install whisper-cpp
fi

# 2. Local Whisper model (Metal)
if [ ! -f "$MODEL_PATH" ]; then
    echo "==> Downloading local Whisper model (ggml-large-v3-turbo-q5_0.bin, ~547 MB)..."
    mkdir -p "$MODEL_DIR"
    curl -fL -o "$MODEL_PATH" "$MODEL_URL"
else
    echo "==> Whisper model already present: $MODEL_PATH"
fi

# 3. Stop existing app & build clean release binary
echo "==> Building CppDictate.app (Swift 6 release)..."
pkill -f "$APP_PATH/Contents/MacOS/CppDictate" 2>/dev/null || true
rm -rf "$APP_PATH"
(cd "$REPO_DIR" && swift build -c release)

mkdir -p "$APP_PATH/Contents/MacOS"
cp "$REPO_DIR/.build/release/CppDictate" "$APP_PATH/Contents/MacOS/CppDictate"
cat > "$APP_PATH/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>CppDictate</string>
    <key>CFBundleIdentifier</key><string>com.dmitriy.cpp-dictate</string>
    <key>CFBundleName</key><string>CppDictate</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>CppDictate records speech locally on your Mac for C++ dictation.</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSExceptionDomains</key>
        <dict>
            <key>${EDGE_HOST}</key>
            <dict>
                <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
            </dict>
        </dict>
    </dict>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP_PATH"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_PATH" >/dev/null 2>&1 || true
mdimport -i "$APP_PATH" >/dev/null 2>&1 || true
echo "==> Installed $APP_PATH ($(du -sh "$APP_PATH" | cut -f1))"

# 4. Credentials (0600 file inside 0700 dir; avoids Keychain ACL prompts on ad-hoc rebuilds)
if [ ! -f "$CRED_FILE" ]; then
    echo "==> No credentials found at $CRED_FILE; attempting enrollment from herb via gurt..."
    python3 - "$ENDPOINT" "$DEVICE_ID" "$CRED_FILE" <<'PY'
import json, os, pathlib, subprocess, sys
endpoint, device_id, cred_file = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3])
raw = subprocess.check_output(
    ["ssh", "-o", "ConnectTimeout=15", "gurt",
     "ssh -o ConnectTimeout=15 cig@10.0.0.11 'cat /home/cig/chud-dictated/env/devices.json'"],
    text=True, timeout=30,
)
dev = next((d for d in json.loads(raw)["devices"] if d["device_id"] == device_id), None)
if dev is None:
    raise SystemExit(f"Device {device_id!r} not found in herb:/home/cig/chud-dictated/env/devices.json")
cred_file.parent.mkdir(parents=True, exist_ok=True)
os.chmod(cred_file.parent, 0o700)
cred_file.write_text(json.dumps({
    "endpoint": endpoint.rstrip("/"),
    "device_id": dev["device_id"],
    "secret_hex": dev["secret_hex"],
}, indent=2) + "\n")
os.chmod(cred_file, 0o600)
print(f"==> Wrote {cred_file} (0600)")
PY
else
    echo "==> Credentials already present: $CRED_FILE"
fi

# 5. Optional LaunchAgent so CppDictate starts automatically on login
if [ "$INSTALL_LAUNCH_AGENT" = "1" ]; then
    mkdir -p "$HOME/Library/LaunchAgents"
    cat > "$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.dmitriy.cpp-dictate</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-a</string>
        <string>/Applications/CppDictate.app</string>
    </array>
    <key>RunAtLoad</key><true/>
</dict>
</plist>
PLIST
    tccutil reset Accessibility com.dmitriy.cpp-dictate >/dev/null 2>&1 || true
    launchctl bootout "gui/$(id -u)/com.dmitriy.cpp-dictate" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
    echo "==> LaunchAgent installed & started ($PLIST_PATH)"
else
    open -a "$APP_PATH"
    echo "==> Launched $APP_PATH"
fi

# 6. Verify mutual HMAC handshake + formatting end-to-end
echo "==> Verifying /healthz + mutual HMAC handshake..."
"$APP_PATH/Contents/MacOS/CppDictate" --status
echo "==> Running end-to-end formatting smoke test..."
"$APP_PATH/Contents/MacOS/CppDictate" --test "int snake case my val equals 42 semicolon"
echo "==> Done. Menu bar icon '</>' is live. Hotkeys: Fn (raw), Fn+Shift (C++), Esc (cancel while recording)."
