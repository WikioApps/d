FROM node:22-alpine

ENV PORT=8080 \
    VIDEO_URL="https://tar.fjwkbqkjjqydama.workers.dev/a6dd08af73aad0719df1680b0fdee349/new10.gdflix.io/Avengers.Endgame.Encore.2026.720p.WEB-DL.DUAL.DDP5.1.H.265-Archie.mkv" \
    MEDIA_DIR="/tmp/media" \
    HLS_TIME="6"

RUN apk add --no-cache ffmpeg ca-certificates

WORKDIR /app

RUN cat <<'EOF' > /app/server.js
const fs = require("node:fs");
const path = require("node:path");
const http = require("node:http");
const https = require("node:https");
const { URL } = require("node:url");
const { spawn } = require("node:child_process");

const PORT = Number(process.env.PORT || 8080);
const VIDEO_URL =
  process.env.VIDEO_URL ||
  "https://tar.fjwkbqkjjqydama.workers.dev/a6dd08af73aad0719df1680b0fdee349/new10.gdflix.io/Avengers.Endgame.Encore.2026.720p.WEB-DL.DUAL.DDP5.1.H.265-Archie.mkv";
const MEDIA_DIR = process.env.MEDIA_DIR || "/tmp/media";
const HLS_TIME = String(process.env.HLS_TIME || "6");

const BACKUP_FILE = path.join(MEDIA_DIR, "source.mkv");
const PART_FILE = path.join(MEDIA_DIR, "source.mkv.part");
const HLS_DIR = path.join(MEDIA_DIR, "hls");
const PLAYLIST_FILE = path.join(HLS_DIR, "index.m3u8");

const state = {
  phase: "starting",
  ready: false,
  error: null,
  bytesDone: 0,
  bytesTotal: 0,
  segmentsCount: 0,
};

function log(level, msg) {
  console.log(`[${new Date().toISOString()}] [${level}] ${msg}`);
}

function setError(msg) {
  state.phase = "error";
  state.ready = false;
  state.error = msg;
  log("ERROR", msg);
}

function wipeMediaDir() {
  log("INFO", `Wiping ${MEDIA_DIR} before fresh build`);
  fs.rmSync(MEDIA_DIR, { recursive: true, force: true });
  fs.mkdirSync(HLS_DIR, { recursive: true });
}

function downloadBackup(urlStr = VIDEO_URL, redirects = 0) {
  return new Promise((resolve, reject) => {
    if (redirects > 5) return reject(new Error("Too many redirects"));
    state.phase = "downloading";
    state.bytesDone = 0;
    state.bytesTotal = 0;
    log("INFO", `Downloading source to backup ${BACKUP_FILE}`);

    let target;
    try {
      target = new URL(urlStr);
    } catch (err) {
      return reject(new Error(`Invalid VIDEO_URL: ${err.message}`));
    }

    const lib = target.protocol === "https:" ? https : http;
    let lastLog = Date.now();

    const req = lib.get(target, { headers: { "User-Agent": "Mozilla/5.0" } }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        const nextUrl = new URL(res.headers.location, target).toString();
        res.resume();
        return downloadBackup(nextUrl, redirects + 1).then(resolve, reject);
      }

      if (res.statusCode < 200 || res.statusCode >= 300) {
        res.resume();
        return reject(new Error(`Upstream status ${res.statusCode}`));
      }

      state.bytesTotal = Number(res.headers["content-length"] || 0);
      log("INFO", `Download started (${(state.bytesTotal / 1024 ** 3).toFixed(2)} GB)`);

      const out = fs.createWriteStream(PART_FILE, { highWaterMark: 256 * 1024 });

      res.on("data", (chunk) => {
        state.bytesDone += chunk.length;
        const now = Date.now();
        if (now - lastLog >= 4000) {
          const pct = state.bytesTotal > 0 ? ((state.bytesDone / state.bytesTotal) * 100).toFixed(1) : "?";
          log("PROGRESS", `Downloaded ${(state.bytesDone / 1024 ** 2).toFixed(1)} MB (${pct}%)`);
          lastLog = now;
        }
        if (!out.write(chunk)) {
          res.pause();
          out.once("drain", () => res.resume());
        }
      });

      res.on("end", () => {
        out.end(() => {
          try {
            fs.renameSync(PART_FILE, BACKUP_FILE);
            log("INFO", `Backup saved at ${BACKUP_FILE}`);
            resolve();
          } catch (err) {
            reject(err);
          }
        });
      });

      res.on("error", (err) => {
        out.destroy();
        reject(err);
      });
      out.on("error", (err) => {
        res.destroy();
        reject(err);
      });
    });

    req.on("error", reject);
  });
}

function segmentToHls() {
  return new Promise((resolve, reject) => {
    state.phase = "segmenting";
    log("INFO", `Slicing ${BACKUP_FILE} into fMP4 HLS segments (${HLS_TIME}s, hvc1 copy)`);

    const args = [
      "-y",
      "-loglevel",
      "warning",
      "-i",
      BACKUP_FILE,
      "-map",
      "0:v:0",
      "-map",
      "0:a:0?",
      "-sn",
      "-dn",
      "-c",
      "copy",
      "-tag:v",
      "hvc1",
      "-f",
      "hls",
      "-hls_time",
      HLS_TIME,
      "-hls_playlist_type",
      "vod",
      "-hls_flags",
      "independent_segments",
      "-hls_segment_type",
      "fmp4",
      "-hls_fmp4_init_filename",
      "init.mp4",
      "-hls_base_url",
      "/hls/",
      "-hls_segment_filename",
      path.join(HLS_DIR, "seg_%05d.m4s"),
      PLAYLIST_FILE,
    ];

    const ff = spawn("ffmpeg", args, { stdio: ["ignore", "pipe", "pipe"] });
    ff.stderr.on("data", (d) => log("FFMPEG", d.toString().trim()));
    ff.on("error", reject);
    ff.on("close", (code) => {
      if (code !== 0) return reject(new Error(`ffmpeg exited with code ${code}`));
      const files = fs.readdirSync(HLS_DIR);
      state.segmentsCount = files.filter((f) => f.endsWith(".m4s")).length;
      log("INFO", `HLS complete: ${state.segmentsCount} fMP4 segments in ${HLS_DIR}`);
      resolve();
    });
  });
}

function cleanupExtraFiles() {
  state.phase = "cleanup";
  log("INFO", "Cleaning temporary files; keeping only source.mkv backup and HLS chunks");
  fs.rmSync(PART_FILE, { force: true });

  const allowedHls = new Set(
    fs.readdirSync(HLS_DIR).filter((f) => f === "index.m3u8" || f === "init.mp4" || /^seg_\d{5}\.m4s$/.test(f))
  );
  for (const f of fs.readdirSync(HLS_DIR)) {
    if (!allowedHls.has(f)) {
      fs.rmSync(path.join(HLS_DIR, f), { recursive: true, force: true });
      log("INFO", `Removed extra HLS item: ${f}`);
    }
  }

  for (const f of fs.readdirSync(MEDIA_DIR)) {
    if (f !== "source.mkv" && f !== "hls") {
      fs.rmSync(path.join(MEDIA_DIR, f), { recursive: true, force: true });
      log("INFO", `Removed extra media item: ${f}`);
    }
  }
}

async function runPipeline() {
  try {
    wipeMediaDir();
    await downloadBackup();
    await segmentToHls();
    cleanupExtraFiles();
    state.phase = "ready";
    state.ready = true;
    state.error = null;
    log("SUCCESS", "Pipeline finished. Serving HLS playlist and chunks.");
  } catch (err) {
    setError(err.message || String(err));
  }
}

const server = http.createServer((req, res) => {
  res.setHeader("Access-Control-Allow-Origin", "*");
  res.setHeader("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS");
  if (req.method === "OPTIONS") {
    res.writeHead(204);
    return res.end();
  }

  const cleanUrl = (req.url || "/").split("?")[0];

  if (cleanUrl === "/source.mkv" || cleanUrl.endsWith("/source.mkv")) {
    res.writeHead(403, { "Content-Type": "text/plain" });
    return res.end("Backup file is not served directly.");
  }

  if (cleanUrl === "/status") {
    res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
    return res.end(JSON.stringify(state, null, 2));
  }

  if (cleanUrl === "/playlist.m3u8" || cleanUrl === "/hls/index.m3u8") {
    if (!state.ready || !fs.existsSync(PLAYLIST_FILE)) {
      res.writeHead(503, { "Content-Type": "application/json" });
      return res.end(JSON.stringify({ error: "HLS not ready", state }));
    }
    res.writeHead(200, {
      "Content-Type": "application/vnd.apple.mpegurl; charset=utf-8",
      "Cache-Control": "no-cache",
    });
    return fs.createReadStream(PLAYLIST_FILE).pipe(res);
  }

  if (cleanUrl.startsWith("/hls/")) {
    const fileName = path.basename(cleanUrl);
    const isInit = fileName === "init.mp4";
    const isSeg = /^seg_\d{5}\.m4s$/.test(fileName);
    if (!isInit && !isSeg) {
      res.writeHead(404, { "Content-Type": "text/plain" });
      return res.end("Not found");
    }
    const segPath = path.join(HLS_DIR, fileName);
    if (!fs.existsSync(segPath)) {
      res.writeHead(404, { "Content-Type": "text/plain" });
      return res.end("Segment not found");
    }
    const stat = fs.statSync(segPath);
    res.writeHead(200, {
      "Content-Type": isInit ? "video/mp4" : "video/iso.segment",
      "Content-Length": stat.size,
      "Cache-Control": "public, max-age=86400",
    });
    return fs.createReadStream(segPath).pipe(res);
  }

  const proto = req.headers["x-forwarded-proto"] || "https";
  const host = req.headers["host"] || "ddl-dd.shpyrd.app";
  const m3u8Url = `${proto}://${host}/playlist.m3u8`;

  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
  res.end(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>HLS Stream Status</title>
<style>
  body{margin:0;padding:24px;background:#0f1115;color:#f3f4f6;font-family:system-ui,-apple-system,sans-serif}
  .box{max-width:760px;margin:auto;background:#171a21;border:1px solid #262b36;border-radius:10px;padding:20px;display:grid;gap:12px}
  .row{display:flex;justify-content:space-between;gap:12px;border-bottom:1px solid #232834;padding-bottom:8px;font-size:.9rem}
  code,a{color:#60a5fa;word-break:break-all;font-family:ui-monospace,monospace}
  .ok{color:#4ade80;font-weight:700}.wait{color:#fbbf24;font-weight:700}.err{color:#f87171;font-weight:700}
</style>
</head>
<body>
<div class="box">
  <h2 style="margin:0">HLS fMP4 Streamer</h2>
  <div class="row"><span>Pipeline Phase</span><span id="ph" class="wait">${state.phase.toUpperCase()}</span></div>
  <div class="row"><span>fMP4 Segments</span><span id="seg">${state.segmentsCount}</span></div>
  <div class="row"><span>Master M3U8</span><a href="${m3u8Url}">${m3u8Url}</a></div>
  <div class="row" style="border:0;padding:0"><span>Backup File</span><code>/tmp/media/source.mkv (not served)</code></div>
</div>
<script>
async function poll(){
  try{
    const s = await (await fetch("/status",{cache:"no-store"})).json();
    const el = document.getElementById("ph");
    el.textContent = String(s.phase||"").toUpperCase();
    el.className = s.ready ? "ok" : (s.error ? "err" : "wait");
    document.getElementById("seg").textContent = s.segmentsCount || 0;
  }catch(_){}
  setTimeout(poll, 2500);
}
poll();
</script>
</body>
</html>`);
});

server.listen(PORT, "0.0.0.0", () => {
  log("INFO", `Server listening on 0.0.0.0:${PORT} as UID ${process.getuid()}`);
  runPipeline();
});
EOF

RUN chown -R 1000:1000 /app /tmp && chmod -R 755 /app

USER 1000

EXPOSE 8080
CMD ["node", "/app/server.js"]
