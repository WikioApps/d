FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HOME=/tmp \
    PORT=8080

WORKDIR /tmp/app

RUN python - <<'EOF'
import os, platform, tarfile, urllib.request

arch = platform.machine()
st_arch = {"x86_64": "x86_64", "aarch64": "aarch64"}.get(arch)
if not st_arch:
    raise SystemExit(f"Unsupported arch: {arch}")

url = f"https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-{st_arch}.tgz"
tgz_path = "/tmp/speedtest.tgz"
urllib.request.urlretrieve(url, tgz_path)

with tarfile.open(tgz_path, "r:gz") as tf:
    member = tf.getmember("speedtest")
    member.name = "speedtest"
    tf.extract(member, path="/usr/local/bin")

os.chmod("/usr/local/bin/speedtest", 0o755)
os.remove(tgz_path)
EOF

COPY <<'EOF' /tmp/app/server.py
import json
import os
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8080"))
LATEST_RESULT = {"status": "idle", "message": "Visit /run or /speedtest to run a test."}


def run_speedtest():
    cmd = [
        "/usr/local/bin/speedtest",
        "--accept-license",
        "--accept-gdpr",
        "--format=json",
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip() or proc.stdout.strip() or "speedtest failed")

    raw = json.loads(proc.stdout)
    dl_mbps = round((raw.get("download", {}).get("bandwidth", 0) * 8) / 1_000_000, 2)
    ul_mbps = round((raw.get("upload", {}).get("bandwidth", 0) * 8) / 1_000_000, 2)

    return {
        "isp": raw.get("isp"),
        "interface": raw.get("interface", {}),
        "server": raw.get("server", {}),
        "ping": raw.get("ping", {}),
        "download_mbps": dl_mbps,
        "upload_mbps": ul_mbps,
        "packet_loss": raw.get("packetLoss"),
        "result_url": raw.get("result", {}).get("url"),
        "raw": raw,
    }


class Handler(BaseHTTPRequestHandler):
    def _send_json(self, code, payload):
        body = json.dumps(payload, indent=2).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        global LATEST_RESULT
        path = self.path.split("?", 1)[0]

        if path in ("/", "/health"):
            self._send_json(200, {"status": "ok", "latest": LATEST_RESULT})
            return

        if path in ("/run", "/speedtest"):
            try:
                data = run_speedtest()
                LATEST_RESULT = {"status": "ok", "data": data}
                print(json.dumps(data, indent=2), flush=True)
                self._send_json(200, LATEST_RESULT)
            except Exception as exc:
                err = {"status": "error", "error": str(exc)}
                LATEST_RESULT = err
                print(json.dumps(err), flush=True)
                self._send_json(500, err)
            return

        self._send_json(404, {"error": "Not found. Use /health or /run"})

    def log_message(self, format, *args):
        print(f"[http] {self.address_string()} - {format % args}", flush=True)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"Listening on 0.0.0.0:{PORT} as UID {os.getuid()}", flush=True)
    server.serve_forever()
EOF

RUN chown -R 1000:1000 /tmp/app && chmod -R 775 /tmp/app

USER 1000

EXPOSE 8080
CMD ["python", "/tmp/app/server.py"]
