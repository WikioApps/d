FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HOME=/tmp \
    PORT=8080

WORKDIR /tmp/app

COPY <<'EOF' /tmp/app/server.py
import json
import os
import platform
import shutil
import socket
import subprocess
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8080"))


def human_bytes(num):
    if num is None:
        return None
    val = float(num)
    for unit in ["B", "KB", "MB", "GB", "TB"]:
        if abs(val) < 1024.0:
            return f"{val:.2f} {unit}"
        val /= 1024.0
    return f"{val:.2f} PB"


def human_duration(seconds):
    seconds = max(0, int(seconds))
    days, rem = divmod(seconds, 86400)
    hours, rem = divmod(rem, 3600)
    mins, secs = divmod(rem, 60)
    parts = []
    if days:
        parts.append(f"{days}d")
    if hours:
        parts.append(f"{hours}h")
    if mins:
        parts.append(f"{mins}m")
    parts.append(f"{secs}s")
    return " ".join(parts)


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return None


def parse_meminfo():
    info = {}
    raw = read_text("/proc/meminfo") or ""
    for line in raw.splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            parts = v.strip().split()
            if parts and parts[0].isdigit():
                info[k.strip()] = int(parts[0]) * 1024
    return info


def get_cgroup_memory():
    # cgroup v2
    v2_max = read_text("/sys/fs/cgroup/memory.max")
    v2_cur = read_text("/sys/fs/cgroup/memory.current")
    if v2_cur is not None or v2_max is not None:
        limit_bytes = None
        if v2_max and v2_max != "max" and v2_max.isdigit():
            limit_bytes = int(v2_max)
        used_bytes = int(v2_cur) if (v2_cur and v2_cur.isdigit()) else None
        return {
            "version": "v2",
            "limit_bytes": limit_bytes,
            "used_bytes": used_bytes,
            "free_bytes": (limit_bytes - used_bytes) if (limit_bytes is not None and used_bytes is not None) else None,
        }

    # cgroup v1
    v1_max = read_text("/sys/fs/cgroup/memory/memory.limit_in_bytes")
    v1_cur = read_text("/sys/fs/cgroup/memory/memory.usage_in_bytes")
    if v1_cur is not None or v1_max is not None:
        limit_bytes = None
        # Very large numbers (>= 1<<60) on cgroup v1 usually mean "unlimited"
        if v1_max and v1_max.isdigit() and int(v1_max) < (1 << 60):
            limit_bytes = int(v1_max)
        used_bytes = int(v1_cur) if (v1_cur and v1_cur.isdigit()) else None
        return {
            "version": "v1",
            "limit_bytes": limit_bytes,
            "used_bytes": used_bytes,
            "free_bytes": (limit_bytes - used_bytes) if (limit_bytes is not None and used_bytes is not None) else None,
        }

    return {"version": "none", "limit_bytes": None, "used_bytes": None, "free_bytes": None}


def get_cgroup_cpu():
    # cgroup v2 cpu.max format: "<quota> <period>" or "max <period>"
    v2_cpu = read_text("/sys/fs/cgroup/cpu.max")
    if v2_cpu:
        parts = v2_cpu.split()
        quota = None if parts[0] == "max" else int(parts[0])
        period = int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 100000
        effective_cores = round(quota / period, 2) if (quota is not None and period > 0) else None
        return {"version": "v2", "quota_us": quota, "period_us": period, "effective_cores": effective_cores}

    # cgroup v1
    quota_raw = read_text("/sys/fs/cgroup/cpu/cpu.cfs_quota_us")
    period_raw = read_text("/sys/fs/cgroup/cpu/cpu.cfs_period_us")
    if quota_raw is not None and period_raw is not None:
        quota = int(quota_raw) if quota_raw.lstrip("-").isdigit() else -1
        period = int(period_raw) if period_raw.isdigit() and int(period_raw) > 0 else 100000
        effective_cores = round(quota / period, 2) if quota > 0 else None
        return {"version": "v1", "quota_us": quota, "period_us": period, "effective_cores": effective_cores}

    return {"version": "none", "quota_us": None, "period_us": None, "effective_cores": None}


def get_cpu_details():
    model = None
    cores = 0
    raw = read_text("/proc/cpuinfo") or ""
    for line in raw.splitlines():
        if line.startswith("processor"):
            cores += 1
        elif not model and ("model name" in line or "Hardware" in line or "Processor" in line):
            _, val = line.split(":", 1)
            model = val.strip()

    load_1m, load_5m, load_15m = os.getloadavg()
    cg_cpu = get_cgroup_cpu()
    avail_cores = cg_cpu["effective_cores"] or (cores if cores > 0 else os.cpu_count())

    return {
        "model": model or platform.processor() or "Unknown",
        "architecture": platform.machine(),
        "visible_cores": cores or os.cpu_count(),
        "effective_container_cores": avail_cores,
        "cgroup_cpu": cg_cpu,
        "load_average": {
            "1m": round(load_1m, 2),
            "5m": round(load_5m, 2),
            "15m": round(load_15m, 2),
        },
    }


def get_memory_details():
    mem = parse_meminfo()
    host_total = mem.get("MemTotal")
    host_avail = mem.get("MemAvailable")
    host_used = (host_total - host_avail) if (host_total is not None and host_avail is not None) else None
    swap_total = mem.get("SwapTotal", 0)
    swap_free = mem.get("SwapFree", 0)
    swap_used = swap_total - swap_free

    cg = get_cgroup_memory()
    # Effective memory limit available to this container
    candidates = [x for x in [cg["limit_bytes"], host_total] if x is not None and x > 0]
    effective_total = min(candidates) if candidates else None
    effective_used = cg["used_bytes"] if cg["used_bytes"] is not None else host_used
    effective_free = (
        (effective_total - effective_used)
        if (effective_total is not None and effective_used is not None)
        else None
    )

    return {
        "effective_container": {
            "total": human_bytes(effective_total),
            "used": human_bytes(effective_used),
            "free": human_bytes(effective_free),
            "total_bytes": effective_total,
            "used_bytes": effective_used,
            "free_bytes": effective_free,
        },
        "cgroup": {
            "version": cg["version"],
            "limit": human_bytes(cg["limit_bytes"]),
            "used": human_bytes(cg["used_bytes"]),
            "free": human_bytes(cg["free_bytes"]),
        },
        "host_proc_meminfo": {
            "total": human_bytes(host_total),
            "available": human_bytes(host_avail),
            "used": human_bytes(host_used),
            "swap_total": human_bytes(swap_total),
            "swap_used": human_bytes(swap_used),
            "swap_free": human_bytes(swap_free),
        },
    }


def get_disk_details():
    paths = ["/", "/tmp"]
    mounts = {}
    for p in paths:
        try:
            u = shutil.disk_usage(p)
            used = u.total - u.free
            pct = round((used / u.total) * 100, 2) if u.total > 0 else 0.0
            mounts[p] = {
                "total": human_bytes(u.total),
                "used": human_bytes(used),
                "free": human_bytes(u.free),
                "used_percent": pct,
                "total_bytes": u.total,
                "used_bytes": used,
                "free_bytes": u.free,
            }
        except OSError as exc:
            mounts[p] = {"error": str(exc)}
    return mounts


def get_network_details():
    hostname = socket.gethostname()
    local_ips = []
    try:
        for info in socket.getaddrinfo(hostname, None):
            ip = info[4][0]
            if not ip.startswith("127.") and ":" not in ip and ip not in local_ips:
                local_ips.append(ip)
    except OSError:
        pass

    interfaces = read_text("/proc/net/dev") or ""
    ifaces = []
    for line in interfaces.splitlines()[2:]:
        if ":" in line:
            name, rest = line.split(":", 1)
            cols = rest.split()
            if len(cols) >= 10:
                ifaces.append({
                    "interface": name.strip(),
                    "rx": human_bytes(int(cols[0])),
                    "tx": human_bytes(int(cols[8])),
                })

    return {
        "hostname": hostname,
        "local_ips": local_ips,
        "interfaces": ifaces,
    }


def collect_specs():
    uptime_raw = read_text("/proc/uptime")
    uptime_sec = float(uptime_raw.split()[0]) if uptime_raw else None
    cpu = get_cpu_details()
    mem = get_memory_details()
    disk = get_disk_details()
    net = get_network_details()

    eff_ram = mem["effective_container"]
    root_disk = disk.get("/", {})

    summary = (
        f"Running as UID {os.getuid()} ({platform.system()} {platform.release()}, {cpu['architecture']}) | "
        f"CPU: {cpu['effective_container_cores']} effective cores (load {cpu['load_average']['1m']}) | "
        f"RAM: {eff_ram['used']} used / {eff_ram['total']} total ({eff_ram['free']} free) | "
        f"Disk /: {root_disk.get('used')} used / {root_disk.get('total')} total ({root_disk.get('free')} free)"
    )

    return {
        "status": "ok",
        "summary": summary,
        "process": {
            "uid": os.getuid(),
            "gid": os.getgid(),
            "pid": os.getpid(),
            "cwd": os.getcwd(),
            "python_version": platform.python_version(),
        },
        "system": {
            "os": platform.system(),
            "kernel": platform.release(),
            "uptime": human_duration(uptime_sec) if uptime_sec is not None else None,
            "uptime_seconds": int(uptime_sec) if uptime_sec is not None else None,
        },
        "cpu": cpu,
        "memory": mem,
        "disk": disk,
        "network": net,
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
        path = self.path.split("?", 1)[0]
        if path in ("/", "/specs", "/info", "/health"):
            specs = collect_specs()
            print(specs["summary"], flush=True)
            self._send_json(200, specs)
            return
        self._send_json(404, {"error": "Not found. Use / or /specs"})

    def log_message(self, format, *args):
        print(f"[http] {self.address_string()} - {format % args}", flush=True)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"Specs server listening on 0.0.0.0:{PORT} as UID {os.getuid()}", flush=True)
    server.serve_forever()
EOF

RUN chown -R 1000:1000 /tmp/app && chmod -R 775 /tmp/app

USER 1000

EXPOSE 8080
CMD ["python", "/tmp/app/server.py"]
