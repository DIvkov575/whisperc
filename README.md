# whisperc

macOS voice dictation + C++ formatter.

- `Fn` — raw dictation (local `whisper-cli`, Metal)
- `Fn+Shift` — C++ dictation (`server/dictated.py` → Ollama `qwen2.5-coder:3b`)
- `Esc` — cancel while recording

## Install (macOS)

```bash
./install.sh
```

## CLI

```bash
/Applications/CppDictate.app/Contents/MacOS/CppDictate --status
/Applications/CppDictate.app/Contents/MacOS/CppDictate --test "int snake case x equals 5 semicolon"
```

## Server

- `server/dictated.py` — mutual HMAC-SHA256 auth proxy (`10.0.0.11:8005` on `herb`)
- `server/deploy/` — Swarm deploy scripts (`chud_dictated`, `chud_dictated-edge` on `gurt:8015`)
- `server/Modelfile` — `cpp-dictate` Ollama model

```bash
python3 server/test_dictated.py
```
