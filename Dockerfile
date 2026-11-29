FROM node:22-alpine

ENV PORT=8080 \
    VIDEO_URL="https://tar.fjwkbqkjjqydama.workers.dev/a6dd08af73aad0719df1680b0fdee349/new10.gdflix.io/Avengers.Endgame.Encore.2026.720p.WEB-DL.DUAL.DDP5.1.H.265-Archie.mkv"

WORKDIR /app

RUN cat <<'EOF' > /app/server.js
const fs = require("node:fs");
const path = require("node:path");
const http = require("node:http");
const https = require("node:https");
const { URL } = require("node:url");

const PORT = Number(process.env.PORT || 8080);
const VIDEO_URL =
  process.env.VIDEO_URL ||
  "https://tar.fjwkbqkjjqydama.workers.dev/a6dd08af73aad0719df1680b0fdee349/new10.gdflix.io/Avengers.Endgame.Encore.2026.720p.WEB-DL.DUAL.DDP5.1.H.265-Archie.mkv";
const CACHE_DIR = "/tmp/app_cache";

function cleanStart() {
  fs.rmSync(CACHE_DIR, { recursive: true, force: true });
  fs.mkdirSync(CACHE_DIR, { recursive: true });
}

function probe(targetUrl) {
  return new Promise((resolve) => {
    let u;
    try {
      u = new URL(targetUrl);
    } catch (e) {
      return resolve({ ok: false, error: e.message });
    }
    const lib = u.protocol === "https:" ? https : http;
    const req = lib.request(
      u,
      { method: "HEAD", headers: { "User-Agent": "Mozilla/5.0" }, timeout: 8000 },
      (res) => {
        res.resume();
        resolve({
          ok: res.statusCode >= 200 && res.statusCode < 400,
          status: res.statusCode,
          size: res.headers["content-length"] ? Number(res.headers["content-length"]) : null,
          ranges: res.headers["accept-ranges"] || "unknown",
        });
      }
    );
    req.on("timeout", () => { req.destroy(); resolve({ ok: false, error: "timeout" }); });
    req.on("error", (e) => resolve({ ok: false, error: e.message }));
    req.end();
  });
}

const server = http.createServer(async (req, res) => {
  const p = (req.url || "/").split("?")[0];
  const base = `https://${req.headers.host || "ddl-dd.shpyrd.app"}`;

  if (p === "/playlist.m3u8") {
    res.writeHead(200, { "Content-Type": "application/vnd.apple.mpegurl; charset=utf-8" });
    return res.end(`#EXTM3U\n#EXTINF:-1,Avengers Endgame Encore (2026) 720p\n${base}/play\n`);
  }

  if (p === "/play") {
    res.writeHead(302, { Location: VIDEO_URL, "Cache-Control": "no-store" });
    return res.end();
  }

  const info = await probe(VIDEO_URL);
  const gb = info.size ? (info.size / 1024 ** 3).toFixed(2) + " GB" : "Unknown";

  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
  res.end(`<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><title>Stream Hub</title>
<style>body{margin:0;padding:24px;background:#0b0f17;color:#eef2ff;font-family:system-ui,sans-serif}.c{max-width:720px;margin:auto;background:#121826;border:1px solid #232d42;border-radius:12px;padding:20px;display:grid;gap:10px}a{color:#38bdf8;word-break:break-all}.ok{color:#22c55e}.bad{color:#ef4444}</style>
<div class="c"><h3>Live Stream Status</h3>
<div>Status: <b class="${info.ok ? "ok" : "bad"}">${info.ok ? "LIVE (" + info.status + ")" : "OFFLINE (" + (info.error || "err") + ")"}</b></div>
<div>Size: <code>${gb}</code> | Ranges: <code>${info.ranges}</code></div>
<div>Play Link: <a href="${base}/play">${base}/play</a></div>
<div>M3U Link: <a href="${base}/playlist.m3u8">${base}/playlist.m3u8</a></div>
<div>Source CDN: <a href="${VIDEO_URL}">${VIDEO_URL}</a></div></div>`);
});

cleanStart();
server.listen(PORT, "0.0.0.0", () => {
  console.log(`Listening on 0.0.0.0:${PORT} as UID ${process.getuid()}`);
});
EOF

RUN chown -R 1000:1000 /app /tmp && chmod -R 755 /app

USER 1000

EXPOSE 8080
CMD ["node", "/app/server.js"]
