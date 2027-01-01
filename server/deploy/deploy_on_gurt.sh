#!/usr/bin/env bash
set -euo pipefail

if [ ! -f /home/cig/chud/env/dictated.env ]; then
  ssh -o ConnectTimeout=10 cig@10.0.0.11 'cat /home/cig/chud-dictated/env/dictated.env' > /home/cig/chud/env/dictated.env
  chmod 600 /home/cig/chud/env/dictated.env
fi

[ -f /home/cig/chud/stack.yml.bak-pre-dictated ] || cp /home/cig/chud/stack.yml /home/cig/chud/stack.yml.bak-pre-dictated
[ -f /home/cig/chud/apps/gateway/gateway.toml.bak-pre-dictated ] || cp /home/cig/chud/apps/gateway/gateway.toml /home/cig/chud/apps/gateway/gateway.toml.bak-pre-dictated

python3 - <<'PY'
import pathlib

sy = pathlib.Path("/home/cig/chud/stack.yml")
text = sy.read_text()
if "\n  dictated:" not in text:
    svc = """  dictated:                      # dictate.chudinvestmentgroup.com  mutual-HMAC auth proxy for cpp-dictate on herb (10.0.0.11:8005)
    image: chud/dictated:latest
    user: "1000:1000"
    networks: [hostnet]
    env_file: /home/cig/chud/env/dictated.env
    command: ["--host","10.0.0.11","--port","8005","--ollama-url","http://127.0.0.1:11434","--model","cpp-dictate","--devices-file","/config/devices.json","--feedback-file","/data/examples.jsonl"]
    read_only: true
    cap_drop: [ALL]
    volumes:
      - /home/cig/chud-dictated/env/devices.json:/config/devices.json:ro
      - /home/cig/chud-dictated/data:/data
    healthcheck:
      test: ["CMD","python3","-c","import urllib.request as u; u.urlopen('http://10.0.0.11:8005/healthz', timeout=5)"]
      interval: 1m
      timeout: 10s
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
    deploy:
      replicas: 1
      placement: { constraints: ["node.hostname == herb"] }
      restart_policy: { condition: any }
      resources:
        limits: { memory: 256M }

"""
    marker = "\nconfigs:\n"
    assert marker in text, "configs: marker not found in stack.yml"
    sy.write_text(text.replace(marker, "\n" + svc + "configs:\n", 1))
    print("PATCHED stack.yml")
else:
    print("stack.yml already has dictated:")

gt = pathlib.Path("/home/cig/chud/apps/gateway/gateway.toml")
gtext = gt.read_text()
if "dictate.chudinvestmentgroup.com" not in gtext:
    route = """
[[route]]
host     = "dictate.chudinvestmentgroup.com"
upstream = "http://10.0.0.11:8005"
# Native desktop client authenticates directly via mutual HMAC-SHA256 handshake + signed session tokens.
public_prefixes = ["/v1/handshake", "/v1/auth", "/v1/format", "/v1/feedback", "/healthz"]
"""
    gt.write_text(gtext.rstrip() + "\n" + route)
    print("PATCHED gateway.toml")
else:
    print("gateway.toml already has dictate route")
PY

docker stack deploy --resolve-image never -c /home/cig/chud/stack.yml chud
docker service update --force chud_gateway >/dev/null
sleep 5
docker service ls | grep -E "NAME|dictated|gateway"
docker service ps chud_dictated --no-trunc | head -n 5
curl -sS -m 5 -H "Host: dictate.chudinvestmentgroup.com" http://127.0.0.1:8010/healthz
echo ""
