FROM golang:1.23-alpine AS b
WORKDIR /src
COPY <<'EOF' /src/main.go
package main
import ("encoding/json";"fmt";"io";"log";"net/http";"os";"strconv";"strings";"sync";"time")
type S struct {
	sync.RWMutex
	Ready, Done bool; Err string; Tot, Cur int64
}
func (s *S) snap() map[string]any {
	s.RLock(); defer s.RUnlock()
	pct := 0.0
	if s.Tot > 0 { pct = float64(s.Cur)*100/float64(s.Tot); if pct > 100 { pct = 100 } }
	return map[string]any{"ready":s.Ready,"downloading":!s.Done&&s.Err=="","error":s.Err,"bytes_done":s.Cur,"bytes_total":s.Tot,"percent":fmt.Sprintf("%.2f",pct)}
}
func dl(u, dst string, s *S) {
	tmp := dst + ".part"; _ = os.Remove(tmp)
	resp, err := (&http.Client{}).Get(u)
	if err != nil { s.Lock(); s.Err=err.Error(); s.Done=true; s.Unlock(); return }
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 { s.Lock(); s.Err=fmt.Sprintf("HTTP %d",resp.StatusCode); s.Done=true; s.Unlock(); return }
	s.Lock(); s.Tot=resp.ContentLength; s.Unlock()
	out, err := os.Create(tmp)
	if err != nil { s.Lock(); s.Err=err.Error(); s.Done=true; s.Unlock(); return }
	buf := make([]byte, 256*1024); last := time.Now(); var nTot int64
	for {
		n, rErr := resp.Body.Read(buf)
		if n > 0 {
			wn, wErr := out.Write(buf[:n])
			if wErr != nil { _=out.Close(); _=os.Remove(tmp); s.Lock(); s.Err=wErr.Error(); s.Done=true; s.Unlock(); return }
			nTot += int64(wn)
			s.Lock(); s.Cur=nTot; s.Unlock()
			if time.Since(last) >= 5*time.Second { last=time.Now(); log.Printf("dl %.1f MB", float64(nTot)/(1<<20)) }
		}
		if rErr == io.EOF { break }
		if rErr != nil { _=out.Close(); _=os.Remove(tmp); s.Lock(); s.Err=rErr.Error(); s.Done=true; s.Unlock(); return }
	}
	_=out.Close()
	if err := os.Rename(tmp, dst); err != nil { s.Lock(); s.Err=err.Error(); s.Done=true; s.Unlock(); return }
	s.Lock(); s.Ready=true; s.Done=true; s.Cur=nTot; s.Tot=nTot; s.Unlock()
	log.Printf("ready %.1f MB", float64(nTot)/(1<<20))
}
func rng(h string, sz int64) (int64, int64, bool) {
	if !strings.HasPrefix(h,"bytes=") || strings.Contains(h,",") { return 0,0,false }
	p := strings.SplitN(strings.TrimPrefix(h,"bytes="),"-",2)
	if len(p)!=2 { return 0,0,false }
	if p[0]=="" { l,err:=strconv.ParseInt(p[1],10,64); if err!=nil||l<=0 { return 0,0,false }; if l>sz { l=sz }; return sz-l,sz-1,true }
	a,err:=strconv.ParseInt(p[0],10,64); if err!=nil||a<0||a>=sz { return 0,0,false }
	if p[1]=="" { return a,sz-1,true }
	b,err:=strconv.ParseInt(p[1],10,64); if err!=nil||b<a { return 0,0,false }; if b>=sz { b=sz-1 }; return a,b,true
}
const ui = `<!doctype html><meta name=viewport content="width=device-width,initial-scale=1"><title>Stream Player</title>
<style>body{margin:0;padding:20px;background:#0b0f17;color:#eef2ff;font-family:system-ui,sans-serif}.w{max-width:960px;margin:auto}video{width:100%;max-height:70vh;background:#000;border-radius:12px}.box{margin-top:14px;padding:14px;background:#121826;border:1px solid #232d42;border-radius:12px;display:grid;gap:12px}.row{display:flex;flex-wrap:wrap;gap:8px;align-items:center}.lnk{flex:1;min-width:240px;padding:8px 10px;background:#0b0f17;border:1px solid #232d42;border-radius:8px;font-family:monospace;font-size:.85rem;overflow:auto;white-space:nowrap}button,a,label{padding:8px 12px;border-radius:8px;border:0;background:#38bdf8;color:#06101a;font-weight:600;cursor:pointer;text-decoration:none;font-size:.85rem}select,.sec{background:#1e293b;color:#eef2ff;border:1px solid #232d42}#st{font-size:.85rem;color:#f59e0b}#st.ok{color:#22c55e}</style>
<div class=w><video id=v controls preload=metadata playsinline crossorigin=anonymous><source src=/video.mkv type=video/x-matroska></video>
<div class=box><div id=st>Preparing...</div><div class=row><div id=lnk class=lnk></div><button onclick="navigator.clipboard?.writeText(u)">Copy Link</button><a class=sec href=/video.mkv target=_blank>Raw / VLC</a></div>
<div class=row><select id=sp onchange="v.playbackRate=+this.value"><option value=0.75>0.75x</option><option value=1 selected>1x</option><option value=1.25>1.25x</option><option value=1.5>1.5x</option><option value=2>2x</option></select>
<button class=sec onclick="document.pictureInPictureElement?document.exitPictureInPicture():v.requestPictureInPicture?.()">PiP</button>
<label class=sec>Sub (.vtt/.srt)<input type=file accept=.vtt,.srt hidden onchange="addSub(this.files[0])"></label></div></div></div>
<script>const u=location.origin+"/video.mkv";lnk.textContent=u;
async function addSub(f){if(!f)return;let t=await f.text();if(/\.srt$/i.test(f.name))t="WEBVTT\n\n"+t.replace(/\r+/g,"").split(/\n\s*\n/).map(b=>{const l=b.split("\n"),i=l[0].includes("-->")?0:1;return l[i]&&l[i].includes("-->")?l.slice(i).join("\n").replace(/(\d{2}:\d{2}:\d{2}),(\d{3})/g,"$1.$2"):""}).filter(Boolean).join("\n\n");const tr=document.createElement("track");tr.kind="subtitles";tr.label=f.name;tr.src=URL.createObjectURL(new Blob([t],{type:"text/vtt"}));tr.default=true;v.appendChild(tr);if(tr.track)tr.track.mode="showing"}
async function poll(){try{const s=await(await fetch("/status",{cache:"no-store"})).json();if(s.ready){st.textContent="Ready ("+(s.bytes_total/(1<<30)).toFixed(2)+" GB)";st.className="ok";return}if(s.error){st.textContent="Error: "+s.error;return}st.textContent="Caching "+s.percent+"% ("+(s.bytes_done/(1<<20)).toFixed(1)+" MB)"}catch{}setTimeout(poll,2500)}poll()</script>`
func main() {
	port := os.Getenv("PORT"); if port == "" { port = "8080" }
	src := os.Getenv("VIDEO_URL"); if src == "" { src = "https://tar.fjwkbqkjjqydama.workers.dev/a6dd08af73aad0719df1680b0fdee349/new10.gdflix.io/Avengers.Endgame.Encore.2026.720p.WEB-DL.DUAL.DDP5.1.H.265-Archie.mkv" }
	dst := os.Getenv("VIDEO_PATH"); if dst == "" { dst = "/tmp/video.mkv" }
	s := &S{}; go dl(src, dst, s)
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) { if r.URL.Path!="/" { http.NotFound(w,r); return }; w.Header().Set("Content-Type","text/html; charset=utf-8"); _,_=w.Write([]byte(ui)) })
	http.HandleFunc("/status", func(w http.ResponseWriter, r *http.Request) { w.Header().Set("Content-Type","application/json"); _=json.NewEncoder(w).Encode(s.snap()) })
	http.HandleFunc("/video.mkv", func(w http.ResponseWriter, r *http.Request) {
		if !s.snap()["ready"].(bool) { w.WriteHeader(503); _=json.NewEncoder(w).Encode(s.snap()); return }
		f, err := os.Open(dst); if err != nil { http.Error(w,"err",500); return }; defer f.Close()
		st, _ := f.Stat(); sz := st.Size(); buf := make([]byte, 128*1024)
		w.Header().Set("Content-Type","video/x-matroska"); w.Header().Set("Accept-Ranges","bytes")
		a, b, ok := rng(r.Header.Get("Range"), sz)
		if !ok { w.Header().Set("Content-Length",strconv.FormatInt(sz,10)); if r.Method!="HEAD" { _,_=io.CopyBuffer(w,f,buf) }; return }
		_,_=f.Seek(a,0); l:=b-a+1; w.Header().Set("Content-Range",fmt.Sprintf("bytes %d-%d/%d",a,b,sz)); w.Header().Set("Content-Length",strconv.FormatInt(l,10)); w.WriteHeader(206)
		if r.Method!="HEAD" { _,_=io.CopyBuffer(w,io.LimitReader(f,l),buf) }
	})
	log.Fatal(http.ListenAndServe("0.0.0.0:"+port, nil))
}
EOF
RUN CGO_ENABLED=0 GOOS=linux go build -ldflags="-s -w" -o /tmp/s main.go
FROM alpine:3.20
ENV PORT=8080
RUN apk add --no-cache ca-certificates && mkdir -p /app && chown -R 1000:1000 /app /tmp
COPY --from=b --chown=1000:1000 /tmp/s /app/s
USER 1000
EXPOSE 8080
CMD ["/app/s"]
