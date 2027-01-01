#!/usr/bin/env bash
set -euo pipefail

mkdir -p /home/cig/chud/apps/dictated-edge
cat > /home/cig/chud/apps/dictated-edge/nginx.conf <<'NGINX'
worker_processes 1;
pid /tmp/nginx.pid;
events { worker_connections 128; }
http {
    client_body_temp_path /tmp/body;
    proxy_temp_path /tmp/proxy;
    fastcgi_temp_path /tmp/fcgi;
    uwsgi_temp_path /tmp/uwsgi;
    scgi_temp_path /tmp/scgi;
    access_log off;
    error_log /dev/stderr warn;
    client_max_body_size 64k;
    server {
        listen 100.122.37.56:8015;
        location / {
            proxy_pass http://10.0.0.11:8005;
            proxy_http_version 1.1;
            proxy_set_header Host dictate.chudinvestmentgroup.com;
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header Connection "";
            proxy_read_timeout 65s;
        }
    }
}
NGINX

python3 - <<'PY'
import pathlib
sy = pathlib.Path("/home/cig/chud/stack.yml")
text = sy.read_text()
if "\n  dictated-edge:" not in text:
    svc = """  dictated-edge:                 # Tailscale-only reverse proxy (100.122.37.56:8015 -> herb 10.0.0.11:8005); zero SSH tunnel
    image: nginx:alpine
    user: "101:101"
    networks: [hostnet]
    read_only: true
    cap_drop: [ALL]
    tmpfs: ["/tmp"]
    volumes:
      - /home/cig/chud/apps/dictated-edge/nginx.conf:/etc/nginx/nginx.conf:ro
    command: ["nginx", "-g", "daemon off;"]
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://100.122.37.56:8015/healthz"]
      interval: 1m
      timeout: 5s
    logging:
      driver: json-file
      options: { max-size: "5m", max-file: "2" }
    deploy:
      replicas: 1
      placement: { constraints: ["node.hostname == gurt"] }
      restart_policy: { condition: any }
      resources:
        limits: { memory: 32M }

"""
    marker = "\nconfigs:\n"
    assert marker in text
    sy.write_text(text.replace(marker, "\n" + svc + "configs:\n", 1))
    print("PATCHED stack.yml with dictated-edge")
else:
    print("stack.yml already has dictated-edge")
PY

docker stack deploy --resolve-image never -c /home/cig/chud/stack.yml chud
sleep 4
docker service ls | grep -E "NAME|dictated"
docker service ps chud_dictated-edge --no-trunc | head -n 4
curl -sS -m 5 http://100.122.37.56:8015/healthz
echo ""
