#!/usr/bin/env python3
"""TEMPORARY probe for try-wizard#319 (removed before merge).

Runs the real WizardOS app (origin/main and this branch) against a stand-in Wizard page on 127.0.0.1 and reads what
the page gets: --wz-titlebar-left / --wz-titlebar-top on <html>, at 100%, zoomed in, zoomed out, in macOS full
screen and after leaving it. The stand-in draws a full-window layer with an x button placed below
var(--wz-titlebar-top) (what wizard-ux#2512 does with it), so the screenshots show whether it clears the buttons.
"""
import http.server, json, os, pathlib, subprocess, sys, threading, time

DOMAIN = 'org.humanitylabs.wizard.mvp'
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)
notify = str(root / 'notify')
PAGE = b'''<!doctype html><html data-shell="probe-319"><meta charset=utf-8><title>probe</title>
<script>window.__wux = {voice: "idle"};</script>
<style>
html,body{margin:0;height:100%;background:#20232b;color:#eee;font:15px -apple-system}
.layer{position:fixed;inset:0;background:#111}
.x{position:absolute;left:12px;top:calc(var(--wz-titlebar-top, 0px) + 4px);width:36px;height:36px;border-radius:18px;
   background:#e33;color:#fff;font:bold 22px/36px sans-serif;text-align:center}
.mark{position:absolute;left:0;top:0;width:var(--wz-titlebar-left,0px);height:var(--wz-titlebar-top,0px);outline:2px dashed #4af}
.v{position:absolute;left:70px;top:calc(var(--wz-titlebar-top, 0px) + 10px)}
</style>
<div class=layer><div class=mark></div><div class=x>&times;</div><div class=v id=v></div></div>
<script>
function show(){const s=getComputedStyle(document.documentElement);
document.getElementById('v').textContent='left='+(s.getPropertyValue('--wz-titlebar-left')||'unset')+'  top='+(s.getPropertyValue('--wz-titlebar-top')||'unset');}
setInterval(show,200);
</script></html>'''


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header('Content-Type', 'text/html'); self.end_headers(); self.wfile.write(PAGE)
    def log_message(self, *a):
        pass


srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
URL = 'http://127.0.0.1:%d/' % port
READ = ("(function(){var s=document.documentElement.style;return JSON.stringify({left:s.getPropertyValue('--wz-titlebar-left'),"
        "top:s.getPropertyValue('--wz-titlebar-top'),w:innerWidth,url:location.href})})()")
summary = []


def sh(*a, **k):
    return subprocess.run(list(a), capture_output=True, text=True, **k)


def osa(script):
    r = sh('osascript', '-e', script)
    return (r.stdout + r.stderr).strip()


def qa(cmd):
    sh(notify, cmd)


def read():
    p = pathlib.Path('/tmp/wizard-mvp-qa-eval.txt')
    p.unlink(missing_ok=True)
    qa('eval ' + READ)
    for _ in range(30):
        if p.exists():
            return p.read_text()
        time.sleep(0.2)
    return 'no answer'


def pid_of(tag):
    r = sh('pgrep', '-n', '-f', 'apps/%s/WizardOS.app/Contents/MacOS/Wizard$' % tag)
    return r.stdout.strip()


def proc(pid):
    return 'first process whose unix id is %s' % pid


def shot(pid, name):
    b = osa('tell application "System Events" to tell %s to get {position, size} of window 1' % proc(pid))
    full = out / (name + '-screen.png')
    sh('screencapture', '-x', str(full))
    try:
        x, y, w, h = [int(float(v)) for v in b.replace(' ', '').split(',')]
        crop = out / (name + '.png')
        sh('cp', str(full), str(crop))
        # Retina screens capture at 2x; sips crop takes pixels.
        scale = 2 if int(sh('sips', '-g', 'pixelWidth', str(full)).stdout.split()[-1]) > 2000 else 1
        sh('sips', '-c', str(min(h, 300) * scale), str(min(w, 520) * scale), '--cropOffset', str(y * scale), str(x * scale), str(crop))
    except Exception as e:
        summary.append('  shot %s: %s (%s)' % (name, e, b))


def scenario(tag, double_click):
    name = '%s-%s' % (tag, 'dblclick-on' if double_click else 'default')
    sh('defaults', 'delete', DOMAIN)
    data = root / ('data-' + name)
    backends = json.dumps([{'kind': 'remote', 'name': 'Probe', 'url': URL}])
    for key, *v in (('DataHome', '-string', str(data)), ('QAHooks', '-bool', 'true'), ('QAWebStorage', '-bool', 'true'),
                    ('VoiceKeys', '-bool', 'false'), ('SUEnableAutomaticChecks', '-bool', 'false'),
                    ('backends', '-data', backends.encode().hex()), ('activeBackend', '-int', '0')):
        sh('defaults', 'write', DOMAIN, key, *v)
    if double_click:
        sh('defaults', 'write', DOMAIN, 'TitleBarDoubleClick', '-bool', 'true')
    sh('/usr/bin/open', '-n', str(root / 'apps' / tag / 'WizardOS.app'))
    time.sleep(15)
    pid = pid_of(tag)
    summary.append('%s (pid %s, TitleBarDoubleClick %s)' % (name, pid, 'on' if double_click else 'unset'))
    osa('tell application "System Events" to set frontmost of %s to true' % proc(pid))
    time.sleep(1)
    summary.append('  100%%:          %s' % read())
    shot(pid, name + '-100')
    menu = 'tell application "System Events" to tell %s to click menu item "%%s" of menu "View" of menu bar item "View" of menu bar 1' % proc(pid)
    print(osa(menu % 'Zoom In')); time.sleep(1.5)
    summary.append('  zoom in (110%%): %s' % read())
    print(osa(menu % 'Zoom In')); time.sleep(1.5)
    summary.append('  zoom in (125%%): %s' % read())
    shot(pid, name + '-125')
    print(osa(menu % 'Actual Size')); print(osa(menu % 'Zoom Out')); print(osa(menu % 'Zoom Out')); time.sleep(1.5)
    summary.append('  zoom out (80%%): %s' % read())
    print(osa(menu % 'Actual Size')); time.sleep(1.5)
    summary.append('  actual size:    %s' % read())
    r = osa('tell application "System Events" to tell %s to set value of attribute "AXFullScreen" of window 1 to true' % proc(pid))
    time.sleep(4)
    summary.append('  full screen:    %s %s' % (read(), r))
    shot(pid, name + '-fullscreen')
    r = osa('tell application "System Events" to tell %s to set value of attribute "AXFullScreen" of window 1 to false' % proc(pid))
    time.sleep(4)
    summary.append('  left full scr.: %s %s' % (read(), r))
    qa('window-size 820x560'); time.sleep(1.5)
    summary.append('  resized 820x560:%s' % read())
    qa('update-quit'); time.sleep(3)
    sh('kill', pid) if pid else None
    time.sleep(2)


for tag, dbl in (('main', False), ('main', True), ('branch', False)):
    if (root / 'apps' / tag / 'WizardOS.app').exists():
        try:
            scenario(tag, dbl)
        except Exception as e:
            summary.append('%s failed: %r' % (tag, e))
(out / 'summary.txt').write_text('\n'.join(summary) + '\n')
