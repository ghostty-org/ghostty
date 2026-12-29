# A Chrome tab whose page loads slowly, or loads while its session is not in front, must show
# its page when you come back to it (Calvin's Mac, 2026-12-29: the pane stayed Switchboard's dark
# canvas, document.visibilityState "hidden", though the page had loaded).
# On the M4, with the Chrome QA copy running (launch-cef.sh):
#   blankqa.py setup          two fake sessions "blank-a" and "blank-b", and a slow test server
#   blankqa.py vis            visibility of the front tab of each session
#   blankqa.py run            the checks: slow load, switch away and back during and after; a tab
#                             opened while its session is behind; pictures of the screen
# Pictures (the screen's real pixels, screencapture) go to /tmp/blankqa-*.png.
import os, sys, json, time, subprocess, threading, http.server, socketserver, urllib.request
D = os.path.expanduser("~/switchboard-qa")
C = f"{D}/cefqa"
api = json.load(open(f"{C}/api.json"))

def call(m, p, b=None, t=60):
    r = urllib.request.Request(f"http://127.0.0.1:{api['port']}{p}", method=m,
                               data=json.dumps(b).encode() if b is not None else None,
                               headers={"x-token": api["token"], "content-type": "application/json"})
    return json.load(urllib.request.urlopen(r, timeout=t))

def payload(): return call("GET", "/sb/payload", t=180)
def byname(n): return next((s for s in payload()["s"] if s.get("n") == n and s.get("o")), None)
def wait(f, n):
    end = time.time() + n
    while time.time() < end:
        try:
            v = f()
            if v: return v
        except Exception:
            pass
        time.sleep(0.5)
    return None

fails = []
def check(name, ok, extra=""):
    print(("PASS " if ok else "FAIL ") + name + (" · " + str(extra) if extra != "" else ""), flush=True)
    if not ok: fails.append(name)

# The slow server: /slow?d=25&c=2ecc71 answers after d seconds with a page of one color.
PORT = 8783
class H(http.server.BaseHTTPRequestHandler):
    def log_message(s, *a): pass
    def do_GET(s):
        q = dict(x.split("=", 1) for x in (s.path.split("?", 1)[1].split("&") if "?" in s.path else []) if "=" in x)
        if s.path.startswith("/link"):
            to = f"/slow?d={q.get('d', '20')}&c={q.get('c', '2ecc71')}&t={time.time():.0f}"
            body = (f"<!doctype html><meta charset='utf-8'><title>Bot</title><body style='margin:0;background:#3498db'>"
                    f"<a id='a' href='{to}' target='_blank' style='position:fixed;left:0;top:0;width:100vw;height:100vh;display:block'>open</a></body>").encode()
            s.send_response(200); s.send_header("Content-Type", "text/html; charset=utf-8")
            s.send_header("Content-Length", str(len(body))); s.end_headers(); s.wfile.write(body); return
        time.sleep(float(q.get("d", "0")))
        c = q.get("c", "2ecc71")
        body = (f"<!doctype html><meta charset='utf-8'><title>Slow {c}</title>"
                f"<body style='margin:0;background:#{c};height:100vh;font:40px -apple-system'><h1>Slow page {c}</h1>"
                "<script>window.raf=0;(function f(){raf++;requestAnimationFrame(f)})()</script></body>").encode()
        s.send_response(200); s.send_header("Content-Type", "text/html; charset=utf-8")
        s.send_header("Content-Length", str(len(body))); s.send_header("Cache-Control", "no-store"); s.end_headers()
        s.wfile.write(body)
class TS(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True; allow_reuse_address = True
def serve():
    try: TS(("127.0.0.1", PORT), H).serve_forever()
    except OSError: pass
threading.Thread(target=serve, daemon=True).start()
def url(d, c): return f"http://127.0.0.1:{PORT}/slow?d={d}&c={c}&t={time.time():.0f}"

A, B = "blank-a", "blank-b"
_s = {}
def sf(n):
    if n not in _s: _s[n] = byname(n)["sf"]
    return _s[n]
def front(n): call("POST", "/focus", {"id": sf(n)}); time.sleep(1.0)
def activate(): return call("POST", "/sb/framecheck", {"activate": True})
def apphide(on): return call("POST", "/sb/cef", {"id": sf(A), "act": "apphide", "on": on})
def browser(n, **kw): kw["id"] = sf(n); return call("POST", "/sb/browser", kw)
def cef(n, act="state", **kw):
    kw.update({"id": sf(n), "act": act}); return call("POST", "/sb/cef", kw)
def js(n, expr):
    r = cef(n, "eval", js=expr)
    try: return r["result"]["result"]["value"]
    except Exception: return r.get("error") or r.get("result")
def vis(n):
    v = js(n, "JSON.stringify({v:document.visibilityState,raf:window.raf||0,t:document.title})")
    try: out = json.loads(v)
    except Exception: out = {"v": str(v)}
    r = cef(n).get("visibility") or {}
    w = r.get("window") or {}
    out["win"] = "".join(k[0] for k in ("visible", "key", "appkit_visible", "chromium_occluded", "child") if w.get(k)) or "-"
    out["hid"] = [c.get("hidden_up") for c in r.get("chain", [])].count(True)
    out["active"] = r.get("app_active")
    return out
def raf_moves(n):
    a = vis(n).get("raf", 0); time.sleep(1.0); b = vis(n).get("raf", 0)
    return b - a

def window_id():
    out = subprocess.run(["swift", "-e", "import CoreGraphics; let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]; for w in l where (w[\"kCGWindowLayer\"] as? Int ?? 1) == 0 { let b = w[\"kCGWindowBounds\"] as! [String: Any]; print(w[\"kCGWindowNumber\"]!, w[\"kCGWindowOwnerPID\"]!, b[\"Width\"]!, b[\"Height\"]!) }"],
                         capture_output=True, text=True, timeout=120).stdout
    pid = open(f"{C}/pid").read().strip()
    rows = [l.split() for l in out.splitlines() if len(l.split()) == 4 and l.split()[1] == pid]
    rows = [r for r in rows if float(r[2]) > 400 and float(r[3]) > 300]
    global WINW
    if rows: WINW = float(rows[0][2])
    return rows[0][0] if rows else None
WINW = 800

def pixels(name, n):
    """The screen's real pixels of the session window, and the share of the page area in the page's color."""
    wid = window_id()
    if not wid: return None, "no window on screen"
    p = f"/tmp/blankqa-{name}.png"
    subprocess.run(["screencapture", "-x", "-o", "-l", wid, p], capture_output=True, timeout=30)
    if not os.path.exists(p): return None, "screencapture refused (no Screen Recording for this shell)"
    # No PIL here: sips makes a BMP, read by hand.
    bmp = p[:-4] + ".bmp"
    subprocess.run(["sips", "-s", "format", "bmp", p, "--out", bmp], capture_output=True, timeout=60)
    data = open(bmp, "rb").read()
    off = int.from_bytes(data[10:14], "little"); W = int.from_bytes(data[18:22], "little", signed=True)
    Hs = int.from_bytes(data[22:26], "little", signed=True); bpp = int.from_bytes(data[28:30], "little")
    Hh = abs(Hs); bp = bpp // 8; row = ((W * bpp + 31) // 32) * 4
    def px(x, y):
        yy = y if Hs < 0 else Hh - 1 - y
        i = off + yy * row + x * bp
        return data[i + 2], data[i + 1], data[i]
    # The middle of the page's place in the window, sampled on a grid.
    f = browser(n).get("page_frame") or [0, 0, 0, 0]
    ww = WINW
    x0, x1 = (f[0] + 0.2 * f[2]) / ww, (f[0] + 0.8 * f[2]) / ww
    if f[2] < 50: x0, x1 = 0.72, 0.98
    hits = tot = 0
    for x in range(int(W * x0), int(W * x1), 8):
        for y in range(int(Hh * 0.35), int(Hh * 0.85), 8):
            r, g, b = px(x, y); tot += 1
            if abs(r - 0x2e) < 30 and abs(g - 0xcc) < 30 and abs(b - 0x71) < 30: hits += 1
            elif abs(r - 0x34) < 30 and abs(g - 0x98) < 30 and abs(b - 0xdb) < 30: hits += 1
    return p, round(hits / max(1, tot), 2)

def setup():
    for n in (A, B):
        if not byname(n):
            print(call("POST", "/sb/op", {"op": "new", "login": "~/.claude", "cwd": "~/switchboard-qa", "prompt": "hello",
                                          "name": n, "focus": False, "select": False})["message"])
    check("both sessions run", bool(wait(lambda: byname(A) and byname(B), 60)))
    for n in (A, B):
        front(n); browser(n, act="closeall")

def run():
    activate(); time.sleep(1)
    # 1. A slow page (25 s) in A; you go to B during the load, and come back after it loaded.
    front(A); browser(A, act="closeall"); time.sleep(0.5)
    browser(A, open=[url(25, "2ecc71")])
    time.sleep(4)
    print("  A while loading:", vis(A), cef(A).get("loading"))
    front(B); time.sleep(1)
    print("  A behind, loading:", vis(A))
    wait(lambda: not cef(A).get("loading") and cef(A).get("first_load_after", -1) > 0, 40)
    time.sleep(2)
    print("  A behind, loaded:", vis(A))
    front(A); time.sleep(2)
    v = vis(A)
    check("1 slow load, away during it, back: visible", v.get("v") == "visible", v)
    check("1 frames run (rAF moves)", raf_moves(A) > 5)
    p, share = pixels("1-slow-away-back", A)
    check("1 the screen shows the page", isinstance(share, float) and share > 0.5, (p, share))

    # 2. A slow page in A while you stay; then away and back.
    browser(A, act="closeall"); time.sleep(0.5)
    browser(A, open=[url(20, "3498db")])
    wait(lambda: cef(A).get("first_load_after", -1) > 0, 40); time.sleep(2)
    v = vis(A)
    check("2 slow load while in front: visible", v.get("v") == "visible", v)
    p, share = pixels("2-slow-front", A)
    check("2 the screen shows the page", isinstance(share, float) and share > 0.5, (p, share))
    front(B); front(A); time.sleep(2)
    v = vis(A)
    check("2 away and back: visible", v.get("v") == "visible", v)
    p, share = pixels("2-slow-front-back", A)
    check("2 the screen shows the page after away and back", isinstance(share, float) and share > 0.5, (p, share))

    # 3. A tab opened in A while B is in front (its page view never joined a shown window yet).
    browser(A, act="closeall"); time.sleep(0.5)
    front(B)
    browser(A, open=[url(3, "2ecc71")])
    wait(lambda: cef(A).get("first_load_after", -1) > 0, 30); time.sleep(2)
    print("  A behind, opened behind:", vis(A))
    front(A); time.sleep(2)
    v = vis(A)
    check("3 opened behind, back: visible", v.get("v") == "visible", v)
    check("3 frames run (rAF moves)", raf_moves(A) > 5)
    p, share = pixels("3-opened-behind", A)
    check("3 the screen shows the page", isinstance(share, float) and share > 0.5, (p, share))

    # 4. A second tab in A opened while A is in front, slow; the first tab was loaded before.
    browser(A, act="closeall"); time.sleep(0.5)
    browser(A, open=[url(0, "3498db")]); time.sleep(3)
    browser(A, open=[url(20, "2ecc71")]); time.sleep(3)
    front(B); time.sleep(20); front(A); time.sleep(2)
    v = vis(A)
    check("4 second slow tab, away during load, back: visible", v.get("v") == "visible", v)
    p, share = pixels("4-second-tab", A)
    check("4 the screen shows the page", isinstance(share, float) and share > 0.5, (p, share))

    print("FAILS:", fails if fails else "none")

cmd = sys.argv[1] if len(sys.argv) > 1 else "run"
if cmd == "setup": setup()
elif cmd == "vis":
    for n in (A, B): print(n, vis(n), {k: cef(n).get(k) for k in ("in_window", "loading", "view_frame", "url")})
elif cmd == "pix": print(pixels(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else A))
elif cmd == "stale":
    # Chromium's "occluded" mark on a window is stale (the app hid: its windows are not shown, so the
    # mark should be gone, but nothing made Chromium look again). The page's view moves out of the
    # window and back (another tab in front, then this one): does the page show again?
    activate(); time.sleep(1)
    front(A); browser(A, act="closeall"); time.sleep(0.5)
    browser(A, open=[url(0, "3498db")]); time.sleep(2)
    browser(A, open=[url(0, "2ecc71")]); wait(lambda: cef(A).get("first_load_after", -1) > 0, 30); time.sleep(2)
    # Once seen (app hidden: no window occluded), so Chromium takes the page's later states.
    front(B); apphide(True); time.sleep(1); front(A); time.sleep(2); apphide(False); time.sleep(1)
    front(B); time.sleep(2); front(A)
    print("A back (locked screen: occluded is right)", wait(lambda: (lambda v: v if v.get("v") == "hidden" else None)(vis(A)), 12) or vis(A))
    apphide(True); time.sleep(3)
    v = vis(A)
    print("app hidden (mark stale)", v)
    check("the page is hidden by a stale mark (the state to repair)", v.get("v") == "hidden" and "c" in v["win"], v)
    browser(A, act="front", tab=0); time.sleep(1.5); browser(A, act="front", tab=1); time.sleep(2)
    v = vis(A)
    print("other tab, then this one", v)
    check("stale mark: the page shows again after its view moved", v.get("v") == "visible" and "c" not in v["win"], v)
    apphide(False); time.sleep(1)
    print("FAILS:", fails if fails else "none")
elif cmd == "popup":
    # A link with target=_blank in the page opens the slow page as a new tab (CEF makes its browser
    # in a view that is in no window yet); stay, then away and back.
    activate(); time.sleep(1)
    front(A); browser(A, act="closeall"); time.sleep(0.5)
    browser(A, open=[f"http://127.0.0.1:{PORT}/link?d=20&c=2ecc71"]); time.sleep(4)
    cef(A, "click", at=[100, 100]); time.sleep(3)
    print("tabs", [t["title"] for t in browser(A)["tabs"]], "front", cef(A).get("url"))
    wait(lambda: cef(A).get("first_load_after", -1) > 0 and "Slow" in (cef(A).get("title") or ""), 40); time.sleep(3)
    v = vis(A); print("popup tab loaded, in front", v, cef(A).get("created_after"), cef(A).get("first_load_after"))
    check("P1 the popup tab in front is visible", v.get("v") == "visible", v)
    front(B); time.sleep(5); front(A); time.sleep(3)
    v = vis(A); check("P2 away and back: visible", v.get("v") == "visible", v)
    check("P3 frames run", raf_moves(A) > 5)
    print("FAILS:", fails if fails else "none")
elif cmd == "repair":
    # The page hidden by a stale mark (see "stale"), then another tab in front and this one again.
    activate(); time.sleep(1)
    if len(browser(A).get("tabs", [])) < 2:
        front(A); browser(A, act="closeall"); time.sleep(0.5)
        browser(A, open=[url(0, "3498db")]); time.sleep(2); browser(A, open=[url(0, "2ecc71")]); time.sleep(4)
    for _ in range(4):
        if vis(A).get("v") == "hidden": break
        front(B); time.sleep(2); front(A); time.sleep(3)
    v = vis(A); print("A in front, app shown on the locked screen:", v)
    apphide(True); time.sleep(3)
    v = vis(A); print("app hidden:", v)
    check("R1 hidden by a stale mark (the state to repair)", v.get("v") == "hidden" and "c" in v["win"], v)
    browser(A, act="front", tab=0); time.sleep(1.5); browser(A, act="front", tab=1); time.sleep(3)
    v = vis(A); print("other tab, then this one:", v)
    check("R2 the page is visible again", v.get("v") == "visible", v)
    check("R3 its frames run", raf_moves(A) > 5)
    apphide(False); time.sleep(2)
    print("FAILS:", fails if fails else "none")
elif cmd == "calvin":
    # Calvin's tab (2026-12-29): a second Chrome tab opened in the session in front, its server slow
    # (20 s to the first byte); away after it loaded, back later; a reload while away. Then the flips.
    activate(); time.sleep(1)
    front(A); browser(A, act="closeall"); time.sleep(0.5)
    browser(A, open=[url(0, "3498db")]); time.sleep(3)
    browser(A, open=[url(20, "2ecc71")])
    wait(lambda: cef(A).get("first_load_after", -1) > 0, 40); time.sleep(5)
    print("A front, loaded", vis(A))
    front(B); time.sleep(3); print("A behind", vis(A))
    cef(A, "reload"); time.sleep(25); print("A behind, reloaded", vis(A))
    front(A); time.sleep(3); print("A back", vis(A))
    sys.argv = [sys.argv[0], "flip"]; cmd = "flip"
if cmd == "flip":
    # The app hidden (its windows not shown: Chromium marks no window occluded, pages visible), then
    # shown on the M4's locked screen (every shown window occluded, pages hidden): each tab follows.
    for on in (True, False, True, False):
        apphide(on); time.sleep(2.5)
        print("app hidden" if on else "app shown ", {n: vis(n) for n in (A, B)})
elif cmd == "probe":
    front(A); browser(A, act="closeall"); time.sleep(0.5); browser(A, open=[url(0, "2ecc71")])
    wait(lambda: cef(A).get("first_load_after", -1) > 0, 30); time.sleep(2)
    print("A front:", vis(A), "raf/s", raf_moves(A), "window", window_id(), pixels("probe", A))
elif cmd == "run": run()
