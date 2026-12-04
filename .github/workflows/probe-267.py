#!/usr/bin/env python3
"""Probe for try-wizard#267 (temporary): drive the real Mac app against a loopback local-voice fixture."""
import http.server, json, subprocess as sp, sys, threading, time
from pathlib import Path

TMP, OUT = Path(sys.argv[1]), Path(sys.argv[2])
OUT.mkdir(parents=True, exist_ok=True)
DOMAIN = "org.humanitylabs.wizard.mvp"
T = 661191781
status = {"code": 200, "body": {}}
retries = []
PAGE = b"""<!doctype html><html><body style="margin:0;background:#15161a;color:#ddd;font:14px -apple-system;height:100vh;display:flex;flex-direction:column">
<div style="height:44px;border-bottom:1px solid #2a2b31;padding:12px 80px">Chats</div>
<div style="flex:1;padding:24px 80px">Hi! I'm your Wizard. Ask me anything.</div>
<div style="margin:0 24px 16px;border:1px solid #3a3b42;border-radius:14px;padding:14px;color:#888">Message your Wizard&hellip;</div>
</body></html>"""


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def send(self, code, body, ctype="application/json"):
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/api/voice/status"):
            return self.send(status["code"], json.dumps(status["body"]).encode())
        self.send(200, PAGE, "text/html")

    def do_POST(self):
        retries.append(self.path); self.send(202, b'{"accepted":true}')


srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
URL = f"http://127.0.0.1:{srv.server_address[1]}/"


def qa(cmd):
    sp.run([str(TMP / "qa-notify"), *cmd.split(" ")], timeout=10)


def state():
    p = Path("/tmp/wizard-mvp-qa-state.json"); p.unlink(missing_ok=True)
    qa("state")
    for _ in range(30):
        if p.exists():
            try: return json.loads(p.read_text())
            except ValueError: pass
        time.sleep(0.2)
    return {}


STATES = [
    ("1-installing", 200, {"state": "preparing", "stage": "Installing local voice", "downloaded": 0, "total": T}),
    ("2-downloading", 200, {"state": "preparing", "stage": "Downloading voice model", "downloaded": 643800000, "total": T}),
    ("3-loading", 200, {"state": "preparing", "stage": "Loading voice model", "downloaded": T, "total": T}),
    ("4-retrying", 200, {"state": "retrying", "stage": "Local voice will retry", "downloaded": 0, "total": 0}),
    ("5-unreachable", 503, {}),
    ("6-ready", 200, {"state": "ready", "stage": "Local voice ready", "downloaded": T, "total": T}),
]
report = {}
for tag in ["before", "after"]:
    app = TMP / "apps" / tag / "WizardOS.app"
    for k in ["backends", "activeBackend"]:
        sp.run(["defaults", "delete", DOMAIN, k], capture_output=True)
    for k, t, v in [("QAHooks", "-bool", "YES"), ("SUEnableAutomaticChecks", "-bool", "NO"), ("CapsLockRemap", "-bool", "NO"),
                    ("DataHome", "-string", str(TMP / f"data-{tag}"))]:
        sp.run(["defaults", "write", DOMAIN, k, t, v])
    status.update(code=200, body=STATES[0][2])
    sp.Popen(["open", str(app)])
    time.sleep(8)
    qa("voice-local-fixture " + URL)
    time.sleep(2)
    qa("window-size 820x560")
    report[tag] = {}
    for name, code, body in STATES:
        status.update(code=code, body=body)
        time.sleep(7)
        s = state().get("localVoice", {})
        report[tag][name] = s
        sp.run(["screencapture", "-x", str(OUT / f"{tag}-{name}.png")])
        print(tag, name, json.dumps({k: s.get(k) for k in ["visible", "summary", "height", "retryEnabled", "retryVisible", "progress"]}), flush=True)
        if name == "4-retrying" and tag == "after":
            n = len(retries); qa("voice-retry"); time.sleep(2)
            report[tag]["retry-posted"] = len(retries) - n
            print(tag, "retry POSTs:", len(retries) - n, flush=True)
    sp.run(["pkill", "-f", str(app) + "/Contents/MacOS/"])
    time.sleep(3)
(OUT / "report.json").write_text(json.dumps(report, indent=1))
