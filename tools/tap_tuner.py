#!/usr/bin/env python3
"""Tap settings screen for the Wha band over USB: http://127.0.0.1:8766 (this computer only).
/counter shows a simple tap counter."""
import glob, http.server, json, os, re, threading, time, urllib.parse, serial

KEYS = ["ths", "axes", "shock", "quiet", "min", "max", "confirm", "rejected"]
LIMITS = [(1, 31), (1, 7), (0, 3), (0, 3), (0, 300), (150, 1500), (200, 8000), (200, 8000)]
DEFAULTS = [7, 1, 0, 0, 100, 400, 900, 3000]
S = {"connected": False, "mode": "?", "board": None, "want": None, "try": True, "log": [], "seq": 0}
LOCK = threading.Lock()
seen_page = 0.0


# Guided recording of the raw acceleration, for tuning the detection rules.
FOLDER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "recordings", "taps")
STYLES = ["normal", "normal", "gently", "hard", "fast", "slowly"]
PLANS = {"double": (30, 3.0, "DOUBLE tap"), "triple": (20, 4.0, "TRIPLE tap"), "life": (1, 180.0, "DO NOT TAP")}
rec = None


def record_start(label):
    global rec
    record_stop()
    os.makedirs(FOLDER, exist_ok=True)
    path = os.path.join(FOLDER, time.strftime("%Y%m%d-%H%M%S-") + label + ".jsonl")
    rec = {"label": label, "file": open(path, "w"), "name": os.path.basename(path), "start": time.time() + 3,
           "step": -1, "samples": 0, "next": 0, "lost": 0}


def record_stop():
    global rec
    if rec:
        rec["file"].close()
        S["done"] = "%s: %d samples, %d lost" % (rec["name"], rec["samples"], rec["lost"])
        rec = None
    S["rec"] = None


def record_line(data):
    if rec:
        rec["file"].write(json.dumps(data) + "\n")


def record_tick():
    """Moves the instructions on; called often."""
    if not rec:
        return
    count, period, what = PLANS[rec["label"]]
    since = time.time() - rec["start"]
    if since < 0:
        S["rec"] = {"text": "Get ready…", "left": count, "samples": rec["samples"]}
        return
    step = int(since / period)
    if step >= count:
        return record_stop()
    style = "walk, type, put your hand down, clap" if rec["label"] == "life" else STYLES[step % len(STYLES)]
    if step != rec["step"]:
        rec["step"] = step
        record_line({"prompt": step, "style": style, "at": rec["samples"]})
    S["rec"] = {"text": what + " · " + style, "step": step, "samples": rec["samples"], "lost": rec["lost"],
                "left": int(period * count - since) if rec["label"] == "life" else count - step}


def raw(line):
    if not rec:
        return
    parts = line.split()
    if len(parts) != 3 or len(parts[2]) % 12:
        return
    first, text = int(parts[1]), parts[2]
    v = [int(text[i:i + 4], 16) for i in range(0, len(text), 4)]
    v = [x - 65536 if x > 32767 else x for x in v]
    samples = [v[i:i + 3] for i in range(0, len(v), 3)]
    if first > rec["next"]:
        rec["lost"] += first - rec["next"]
    rec["next"] = first + len(samples)
    rec["samples"] += len(samples)
    record_line({"i": first, "a": samples})


def event(kind, **more):
    S["seq"] += 1
    S["log"].append({"id": S["seq"], "t": time.strftime("%H:%M:%S"), "kind": kind, **more})
    record_line({"chip": kind, "at": rec["samples"] if rec else 0, **more})
    del S["log"][:-200]


def handle(line):
    if line.startswith("CFG "):
        v = [int(x) for x in line.split()[1:]]
        S["board"] = dict(zip(KEYS + ["try"], v))
        if S["want"] is None:
            S["want"] = dict(zip(KEYS, v))
    elif line.startswith("MODE "):
        S["mode"] = line.split()[1]
    elif line.startswith("TAP "):
        kv = dict(re.findall(r"(\w+)=(-?\d+)", line))
        event("tap", gap=int(kv["gap"]), n=int(kv["n"]), ignored=int(kv["ignored"]))
    elif line.startswith("SERIES "):
        event(line.split()[1])
    elif line.startswith("A "):
        raw(line)


def talk(port):
    """Reads one port as long as it speaks; returns when it is silent or gone."""
    s = serial.Serial(port, 115200, timeout=0.05, write_timeout=1)
    s.dtr = True
    buf, heard, sent, last, rawed = b"", time.time(), 0.0, None, 0.0
    try:
        while time.time() - heard < 4:
            buf += s.read(max(1, s.in_waiting))
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                line = line.decode(errors="replace").strip()
                if line.startswith(("CFG", "MODE", "TAP", "SERIES", "MIC", "LINK", "A ")):
                    heard = time.time()
                    with LOCK:
                        S["connected"] = True
                        handle(line)
            with LOCK:
                record_tick()
                recording = rec is not None
            if recording and time.time() - rawed > 1:
                s.write(b"RAW\n")
                rawed = time.time()
            with LOCK:
                if S["want"] is None:
                    continue
                # Test mode only while the page is open: a closed page gives the band back.
                trying = int(rec is not None or (S["try"] and time.time() - seen_page < 3))
                message = "SET %s %d\n" % (" ".join(str(S["want"][k]) for k in KEYS), trying)
            if message != last or time.time() - sent > 1.5:
                s.write(message.encode())
                last, sent = message, time.time()
    finally:
        s.close()


def reader():
    while True:
        for port in sorted(glob.glob("/dev/cu.usbmodem*"), reverse=True):
            try:
                talk(port)
            except (OSError, serial.SerialException, ValueError, KeyError):
                pass
            with LOCK:
                S["connected"] = False
        time.sleep(1)


PAGE = r"""<!doctype html><meta charset=utf-8><title>Wha · tap settings</title><style>
body{font:15px -apple-system,sans-serif;background:#111;color:#eee;margin:20px auto;max-width:1040px;padding:0 16px}
.g{display:grid;grid-template-columns:1fr 1fr;gap:18px}@media(max-width:820px){.g{grid-template-columns:1fr}}
.box{background:#1c1c1e;border-radius:14px;padding:16px}h3{margin:0 0 10px;font-size:15px}
.s{margin:12px 0}.s b{float:right;font-family:ui-monospace,monospace}input[type=range]{width:100%}small{color:#8e8e93}
button{font:600 14px -apple-system;background:#2c2c2e;color:#eee;border:1px solid #444;border-radius:9px;padding:9px 13px;cursor:pointer;margin:0 6px 6px 0}
button.on{background:#0a84ff;border-color:#0a84ff}#big{font-size:56px;font-weight:800;text-align:center;padding:18px;border-radius:14px;background:#2c2c2e}
#st{padding:9px 14px;border-radius:10px;background:#2c2c2e;margin-bottom:14px}
#log{font:13px ui-monospace,monospace;height:190px;overflow:auto;margin-top:10px}
td,th{padding:3px 10px 3px 0;text-align:left;font:13px ui-monospace,monospace}#score{font-size:34px;font-weight:700;margin:6px 0}</style>
<h2>Tap settings</h2><div id=st></div>
<div class=box style="margin-bottom:18px"><h3>Recording to tune the rules <small>(band on your wrist, cable plugged in)</small></h3>
<button onclick="send('record=double')">1 · 30 doubles</button><button onclick="send('record=triple')">2 · 20 triples</button><button onclick="send('record=life')">3 · Normal activity (3 min)</button><button onclick="send('record=stop')">Stop</button>
<div id=order style="font-size:34px;font-weight:800;text-align:center;padding:12px;border-radius:12px;margin-top:8px"></div><small id=info></small></div>
<div class=g>
<div class=box><h3>Settings</h3>
<label><input type=checkbox id=try checked onchange="send('try='+(this.checked?1:0))"> <b>Test mode</b>: nothing is sent (no mark, no pause)</label>
<div id=sl></div>
<div class=s>Listened axes <small>(Z = perpendicular to the board)</small><br>
<label><input type=checkbox id=ax4 onchange=axes()> X</label> <label><input type=checkbox id=ax2 onchange=axes()> Y</label> <label><input type=checkbox id=ax1 onchange=axes()> Z</label></div>
<button onclick="send('reset=1')">Default values</button>
</div>
<div>
<div class=box><div id=big>·</div><div id=log></div></div>
<div class=box style="margin-top:18px"><h3>Scored trial</h3>
<button onclick="start('double')">20 double taps</button><button onclick="start('triple')">10 triples</button><button onclick="start('false')">False positives: move without tapping</button><button onclick=stop()>Finish</button>
<div id=score>-</div><table id=res></table></div>
</div></div>
<script>
const q=i=>document.getElementById(i);
const SL=[['ths','Minimum knock strength',1,31,1,v=>Math.round(v*62.5)+' mg ('+v+')','Higher: fewer false taps, but you must tap harder.'],
['min','Minimum time between two taps',0,300,10,v=>v+' ms','Closer than this: counted as the same knock (bounce).'],
['max','Maximum time between two taps',150,1500,10,v=>v+' ms','Further apart than this: the series is over.'],
['confirm','Wait after the 3rd tap (pause)',200,8000,100,v=>(v/1000).toFixed(1)+' s','A 4th tap during this time cancels everything.'],
['rejected','Lockout after 4 taps or more',200,8000,100,v=>(v/1000).toFixed(1)+' s','Guards against applause.']];
q('sl').innerHTML=SL.map(([k,n,a,b,st,_,h])=>`<div class=s>${n}<b id=v_${k}></b><br><input type=range id=${k} min=${a} max=${b} step=${st} oninput="show('${k}')" onchange="send('${k}='+this.value)"><small>${h}</small></div>`).join('');
function show(k){const s=SL.find(x=>x[0]==k);q('v_'+k).textContent=s[5](+q(k).value)}
function axes(){let v=[4,2,1].reduce((a,b)=>a+(q('ax'+b).checked?b:0),0);send('axes='+(v||1))}
async function send(p){await fetch('/set?'+p);tick()}
let last=null,test=null,results=[],want=null,ordered='';
const cfg=()=>want?`${Math.round(want.ths*62.5)}mg ${want.min}-${want.max}ms`:'';
function start(k){test={k,n:0,other:0,t:Date.now(),cfg:cfg()};score()}
function stop(){if(!test)return;results.unshift({...test,secs:Math.round((Date.now()-test.t)/1000)});test=null;score()}
function score(){q('score').textContent=!test?'-':test.k=='false'?test.n+' false series':test.n+(test.k=='double'?' / 20 doubles':' / 10 triples')+(test.other?'  ·  '+test.other+' other':'');
q('res').innerHTML=results.length?'<tr><th>setting<th>trial<th>detected<th>others<th>duration</tr>'+results.map(r=>`<tr><td>${r.cfg}<td>${r.k}<td>${r.n}<td>${r.other}<td>${r.secs}s</tr>`).join(''):''}
let flash;function big(t,c){q('big').textContent=t;q('big').style.background=c;clearTimeout(flash);flash=setTimeout(()=>q('big').style.background='#2c2c2e',900)}
async function tick(){let s;try{s=await(await fetch('/s')).json()}catch(e){q('st').textContent='Screen stopped.';return}
q('st').textContent=!s.connected?'Bracelet not detected: plug it in over USB. Your last settings stay on it until it restarts.':'Bracelet connected · mode '+s.mode+(s.board&&s.board.try?' · TEST MODE on':' · taps take real effect')+(s.mode=='STILL'?' · move it to wake it':'');
if(s.want){want=s.want;for(const[k]of SL)if(document.activeElement!==q(k)){q(k).value=s.want[k];show(k)}for(const b of[4,2,1])q('ax'+b).checked=!!(s.want.axes&b)}
q('try').checked=s.try;
const r=s.rec,key=r?r.step+r.text:'';if(r&&key!==ordered){q('order').style.background=r.text.startsWith('DO NOT')?'#7f1d1d':'#14532d';setTimeout(()=>q('order').style.background='#2c2c2e',700)}ordered=key;
q('order').textContent=r?r.text:'';q('info').textContent=r?`${r.left}${r.text.startsWith('DO NOT')?' s':''} left · ${r.samples} samples`+(r.lost?` · ${r.lost} lost`:''):(s.done||'Make one gesture at each green signal, as you would in real life.');
if(last===null)last=s.seq;
for(const e of s.log.filter(e=>e.id>last)){let line;
 if(e.kind=='tap'){line=e.ignored?`bounce ignored (${e.gap} ms)`:`tap ${e.n>3?'4+':e.n}`+(e.gap>=0?` · ${e.gap} ms later`:'');big(e.ignored?'bounce':e.n>3?'4+ rejected':'tap '+e.n,e.ignored?'#5c4300':e.n>3?'#7f1d1d':'#1e3a5f')}
 else{line=e.kind=='double'?'=> DOUBLE detected':'=> TRIPLE detected';big(e.kind=='double'?'DOUBLE':'TRIPLE','#14532d');
  if(test){if(test.k=='false'||test.k==e.kind)test.n++;else test.other++;score()}}
 q('log').insertAdjacentHTML('afterbegin',`<div>${e.t}  ${line}</div>`)}
last=s.seq}
setInterval(tick,250);tick()
</script>"""


COUNTER = r"""<!doctype html><meta charset=utf-8><title>Wha · tap counter</title><style>
body{font:16px -apple-system,sans-serif;background:#111;color:#eee;margin:0;padding:20px;text-align:center}
.g{display:flex;gap:14px}.c{flex:1;background:#1c1c1e;border-radius:18px;padding:16px;transition:background .15s}.c.hit{background:#14532d}
.c b{display:block;font-size:110px;line-height:1.05}.c span{color:#8e8e93;font-size:13px;text-transform:uppercase}
#st{margin:0 0 14px;color:#ff9f0a;min-height:20px}#last{font:700 30px -apple-system;margin:18px 0 6px;min-height:36px}
#gaps,#p{color:#8e8e93;font:13px ui-monospace,monospace;min-height:18px}button{font:600 16px -apple-system;background:#2c2c2e;color:#eee;border:1px solid #444;border-radius:10px;padding:12px 22px;cursor:pointer;margin-top:16px}</style>
<div id=st></div><div class=g><div class=c id=cd><span>doubles</span><b id=nd>0</b></div><div class=c id=ct><span>triples</span><b id=nt>0</b></div></div>
<div id=last></div><div id=gaps></div><button onclick=reset()>Reset</button><div style="margin-top:14px" id=r></div><div id=p></div>
<script>const q=i=>document.getElementById(i);let last=null,nd=0,nt=0,nr=0,rej=false,gaps=[];
function show(){q('nd').textContent=nd;q('nt').textContent=nt;q('r').textContent=nr?nr+' series of 4 taps or more rejected':''}
function reset(){nd=nt=nr=0;gaps=[];q('last').textContent=q('gaps').textContent='';show()}
function flash(i){q(i).classList.add('hit');setTimeout(()=>q(i).classList.remove('hit'),500)}
async function tick(){let s;try{s=await(await fetch('/s')).json()}catch(e){q('st').textContent='Program stopped.';return}
q('st').textContent=!s.connected?'Plug the bracelet in over USB.':s.mode!='LISTEN'?'Mode '+s.mode+': move the bracelet to wake it.':s.board&&!s.board.try?'Warning: test mode is off, taps take real effect.':'';
const w=s.want;if(w)q('p').textContent=`threshold ${Math.round(w.ths*62.5)} mg · deaf ${w.min} ms · max gap ${w.max} ms · after the 3rd ${(w.confirm/1000).toFixed(1)} s · lockout ${(w.rejected/1000).toFixed(1)} s`;
if(last===null||s.seq<last)last=s.seq;
for(const e of s.log.filter(e=>e.id>last)){
 if(e.kind=='tap'){if(e.ignored)continue;if(e.n==1){gaps=[];rej=false}else gaps.push(e.gap);
  if(e.n>=4&&!rej){rej=true;nr++;q('last').textContent='4 taps or more: rejected'}else if(!rej)q('last').textContent='•'.repeat(e.n)}
 else{if(e.kind=='double'){nd++;flash('cd')}else{nt++;flash('ct')}q('last').textContent=e.kind.toUpperCase()}
 q('gaps').textContent=gaps.length?'gaps: '+gaps.join(' · ')+' ms':''}
last=s.seq;show()}
setInterval(tick,150);tick()</script>"""


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        global seen_page
        # Refuses other web pages trying to reach this local screen.
        if self.headers.get("Host", "").split(":")[0] not in ("127.0.0.1", "localhost") or \
                self.headers.get("Sec-Fetch-Site") == "cross-site":
            return self.send_error(403)
        url = urllib.parse.urlparse(self.path)
        with LOCK:
            if url.path in ("/", "/counter"):
                body, kind = (PAGE if url.path == "/" else COUNTER).encode(), "text/html; charset=utf-8"
            elif url.path in ("/s", "/set"):
                if url.path == "/s":
                    seen_page = time.time()
                for key, value in urllib.parse.parse_qsl(url.query):
                    if key == "try":
                        S["try"] = value == "1"
                    elif key == "record" and value in PLANS:
                        record_start(value)
                    elif key == "record":
                        record_stop()
                    elif key == "reset":
                        S["want"] = dict(zip(KEYS, DEFAULTS))
                    elif key in KEYS and value.isdigit() and S["want"]:
                        low, high = LIMITS[KEYS.index(key)]
                        S["want"][key] = min(high, max(low, int(value)))
                body, kind = json.dumps(S).encode(), "application/json"
            else:
                return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 8766), Handler)
    threading.Thread(target=reader, daemon=True).start()
    server.serve_forever()
