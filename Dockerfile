FROM node:22-alpine

ENV PORT=8080 \
    VIDEO_URL="https://tar.fjwkbqkjjqydama.workers.dev/a6dd08af73aad0719df1680b0fdee349/new10.gdflix.io/Avengers.Endgame.Encore.2026.720p.WEB-DL.DUAL.DDP5.1.H.265-Archie.mkv"

WORKDIR /app

RUN cat <<'EOF' > /app/server.js
const http = require("node:http");
const https = require("node:https");
const { URL } = require("node:url");

const PORT = Number(process.env.PORT || 8080);
const VIDEO_URL =
  process.env.VIDEO_URL ||
  "https://tar.fjwkbqkjjqydama.workers.dev/a6dd08af73aad0719df1680b0fdee349/new10.gdflix.io/Avengers.Endgame.Encore.2026.720p.WEB-DL.DUAL.DDP5.1.H.265-Archie.mkv";

let liveStats = {
  source: VIDEO_URL,
  reachable: null,
  statusCode: null,
  contentLength: null,
  acceptRanges: null,
  lastChecked: null,
  error: null,
  activeStreams: 0,
};

function probeSource() {
  return new Promise((resolve) => {
    let target;
    try {
      target = new URL(VIDEO_URL);
    } catch (err) {
      liveStats = { ...liveStats, reachable: false, error: err.message, lastChecked: new Date().toISOString() };
      return resolve(liveStats);
    }

    const lib = target.protocol === "https:" ? https : http;
    const req = lib.request(
      target,
      {
        method: "HEAD",
        headers: { "User-Agent": "Mozilla/5.0" },
        timeout: 10000,
      },
      (res) => {
        liveStats = {
          ...liveStats,
          reachable: res.statusCode >= 200 && res.statusCode < 400,
          statusCode: res.statusCode,
          contentLength: res.headers["content-length"] ? Number(res.headers["content-length"]) : null,
          acceptRanges: res.headers["accept-ranges"] || null,
          lastChecked: new Date().toISOString(),
          error: null,
        };
        res.resume();
        resolve(liveStats);
      }
    );

    req.on("timeout", () => {
      req.destroy();
      liveStats = { ...liveStats, reachable: false, error: "HEAD timeout", lastChecked: new Date().toISOString() };
      resolve(liveStats);
    });

    req.on("error", (err) => {
      liveStats = { ...liveStats, reachable: false, error: err.message, lastChecked: new Date().toISOString() };
      resolve(liveStats);
    });

    req.end();
  });
}

function streamVideo(req, res) {
  let target;
  try {
    target = new URL(VIDEO_URL);
  } catch {
    res.writeHead(400, { "Content-Type": "text/plain" });
    return res.end("Invalid VIDEO_URL");
  }

  const lib = target.protocol === "https:" ? https : http;
  const headers = {
    "User-Agent": "Mozilla/5.0",
    Connection: "keep-alive",
  };
  if (req.headers.range) {
    headers.Range = req.headers.range;
  }

  liveStats.activeStreams += 1;
  let decremented = false;
  const done = () => {
    if (!decremented) {
      decremented = true;
      liveStats.activeStreams = Math.max(0, liveStats.activeStreams - 1);
    }
  };

  const upstream = lib.request(
    target,
    {
      method: req.method === "HEAD" ? "HEAD" : "GET",
      headers,
    },
    (upRes) => {
      const outHeaders = {
        "Content-Type": "video/x-matroska",
        "Accept-Ranges": upRes.headers["accept-ranges"] || "bytes",
        "Cache-Control": "no-store",
      };
      if (upRes.headers["content-length"]) outHeaders["Content-Length"] = upRes.headers["content-length"];
      if (upRes.headers["content-range"]) outHeaders["Content-Range"] = upRes.headers["content-range"];

      res.writeHead(upRes.statusCode || 200, outHeaders);

      if (req.method === "HEAD") {
        upRes.resume();
        done();
        return res.end();
      }

      upRes.pipe(res);
      upRes.on("end", done);
      upRes.on("close", done);
      upRes.on("error", () => {
        done();
        if (!res.writableEnded) res.end();
      });
    }
  );

  upstream.on("error", (err) => {
    done();
    if (!res.headersSent) {
      res.writeHead(502, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Upstream stream error", detail: err.message }));
    } else if (!res.writableEnded) {
      res.end();
    }
  });

  req.on("close", () => {
    upstream.destroy();
    done();
  });

  upstream.end();
}

const server = http.createServer(async (req, res) => {
  const urlPath = (req.url || "/").split("?")[0];

  if (urlPath === "/video.mkv") {
    return streamVideo(req, res);
  }

  if (urlPath === "/status") {
    const info = await probeSource();
    res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
    return res.end(JSON.stringify(info, null, 2));
  }

  const info = await probeSource();
  const sizeGB = info.contentLength ? (info.contentLength / 1024 ** 3).toFixed(2) + " GB" : "Unknown";
  const streamUrl = `https://${req.headers.host || "ddl-dd.shpyrd.app"}/video.mkv`;

  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
  res.end(`<!doctype html>
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>CDN Live Status</title>
<style>
  body{margin:0;padding:24px;background:#0b0f17;color:#e5e7eb;font-family:system-ui,sans-serif}
  .box{max-width:720px;margin:auto;background:#121826;border:1px solid #243049;border-radius:12px;padding:20px;display:grid;gap:12px}
  .row{display:flex;justify-content:space-between;gap:12px;border-bottom:1px solid #1e293b;padding-bottom:8px;font-size:.92rem}
  .val{font-family:monospace;color:#38bdf8;word-break:break-all}
  .ok{color:#22c55e;font-weight:700}.err{color:#ef4444;font-weight:700}
</style>
<div class="box">
  <h2 style="margin:0">CDN Live Status</h2>
  <div class="row"><span>CDN Reachable</span><span class="${info.reachable ? "ok" : "err"}">${info.reachable ? "LIVE (" + info.statusCode + ")" : "OFFLINE / ERROR"}</span></div>
  <div class="row"><span>File Size</span><span class="val">${sizeGB}</span></div>
  <div class="row"><span>Byte Ranges</span><span class="val">${info.acceptRanges || "none"}</span></div>
  <div class="row"><span>Active Streams</span><span class="val">${info.activeStreams}</span></div>
  <div class="row"><span>Last Checked</span><span class="val">${info.lastChecked}</span></div>
  <div class="row"><span>Stream Endpoint</span><span class="val">${streamUrl}</span></div>
  <div class="row" style="border:0;padding:0"><span>Source URL</span><span class="val">${info.source}</span></div>
  ${info.error ? `<div style="color:#f87171;font-size:.85rem">Error: ${info.error}</div>` : ""}
</div>`);
});

server.listen(PORT, "0.0.0.0", () => {
  console.log(`Node video streamer listening on 0.0.0.0:${PORT} as UID ${process.getuid()}`);
  probeSource();
});
EOF

RUN chown -R 1000:1000 /app && chmod -R 755 /app

USER 1000

EXPOSE 8080
CMD ["node", "/app/server.js"]
