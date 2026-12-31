#!/usr/bin/env python3
"""TEMPORARY probe for try-wizard#483 (removed before merge)."""
import json, pathlib, subprocess, sys, time
DOMAIN = 'org.humanitylabs.wizard.mvp'
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]); out.mkdir(parents=True, exist_ok=True)
here = pathlib.Path(__file__).parent
srv = subprocess.Popen(['node', str(here / 'probe-483-server.cjs'), str(root / 'ux')], stdout=subprocess.PIPE, text=True)
URL = 'http://127.0.0.1:%s/' % srv.stdout.readline().strip()
lines = []
def say(*a):
    s = ' '.join(str(x) for x in a); lines.append(s); print(s, flush=True); (out / 'summary.txt').write_text('\n'.join(lines) + '\n')
def sh(*a): return subprocess.run(list(a), capture_output=True, text=True)
def osa(s): r = sh('osascript', '-e', s); return (r.stdout + r.stderr).strip()
def qa(c): sh(str(root / 'notify'), c)
def mouse(*a):
    r = sh(str(root / 'mouse'), *map(str, a)); time.sleep(0.7)
    if r.returncode: say('  mouse failed', r.stderr)
def ask(cmd, path, n=40):
    p = pathlib.Path(path); p.unlink(missing_ok=True); qa(cmd)
    for _ in range(n):
        if p.exists():
            time.sleep(0.05); return p.read_text()
        time.sleep(0.1)
    return ''
def js(e): return ask('eval ' + e, '/tmp/wizard-mvp-qa-eval.txt')
def state():
    try: return json.loads(ask('state', '/tmp/wizard-mvp-qa-state.json') or '{}')
    except ValueError: return {}
PID = ['']
def ax(s): return osa('tell application "System Events" to tell (first process whose unix id is %s) to %s' % (PID[0], s))
def nums(s):
    try: return [int(float(v)) for v in s.replace(' ', '').split(',')]
    except ValueError: return []
def frame(): return nums(ax('get {position, size} of window 1'))
def centres():
    """The button centres from the window's top left, in points."""
    f = frame()
    v = nums(ax('get {position, size} of (every button of window 1 whose subrole is "AXCloseButton" or subrole is "AXMinimizeButton" or subrole is "AXFullScreenButton" or subrole is "AXZoomButton")'))
    if len(f) != 4 or len(v) != 12: return ('?', f, v)
    return sorted((v[i * 2] + v[6 + i * 2] / 2 - f[0], v[i * 2 + 1] + v[7 + i * 2] / 2 - f[1]) for i in range(3))
BAR = "(function(){var b=document.querySelector('header#bar.bar'),s=document.documentElement.style;return (b?b.getBoundingClientRect().height:'no')+' left='+s.getPropertyValue('--wz-titlebar-left')+' top='+s.getPropertyValue('--wz-titlebar-top')+' fs='+innerWidth})()"
def shot(name, w=420, h=120):
    f = frame(); full = out / (name + '.png'); sh('screencapture', '-x', str(full))
    if len(f) != 4: return
    pw = int(sh('sips', '-g', 'pixelWidth', str(full)).stdout.split()[-1]); scale = 2 if pw > 2400 else 1
    w, h = min(w, f[2]), min(h, f[3])
    sh('sips', '-c', str(h * scale), str(w * scale), '--cropOffset', str(max(f[1], 1) * scale), str(max(f[0], 1) * scale), str(full))
def line(tag): say('  %-32s buttons=%s bar=%s' % (tag, centres(), js(BAR)))
def front(): osa('tell application "System Events" to set frontmost of (first process whose unix id is %s) to true' % PID[0]); time.sleep(0.8)
def zoom(item, n=1):
    for _ in range(n): ax('click menu item "%s" of menu "View" of menu bar item "View" of menu bar 1' % item); time.sleep(0.5)
def back():
    sh('/usr/bin/open', str(APP[0])); time.sleep(2); front()
APP = ['']
def use(tag):
    """Drag, double-click, the page's own control in the bar, then each window button at its lower edge."""
    f = frame(); c = centres(); h = float((js(BAR) or '44').split()[0]) * Z[0]
    if c[0] == '?': say('  ', tag, 'no buttons', c); return
    js("(function(){var b=document.querySelector('#bar'),t=document.getElementById('qa')||document.createElement('button');t.id='qa';t.textContent='QA';t.style.cssText='position:fixed;left:'+innerWidth*0.55+'px;top:4px;width:60px;height:30px;z-index:9999;pointer-events:auto';window.qaClicks=0;t.onclick=function(){qaClicks++};document.body.appendChild(t);window.dispatchEvent(new Event('resize'))})()")
    time.sleep(0.5)
    x = f[0] + f[2] * 0.55 + 20
    mouse('click', x, f[1] + 34 * Z[0] - 6); mouse('click', x, f[1] + 4 * Z[0] + 5)
    clicks = js('qaClicks'); js("document.getElementById('qa').remove()")
    spot = lambda: float(js("(function(){var b=document.querySelector('#bar').getBoundingClientRect(),best=0,run=0,at=0;for(var x=b.left+4;x<Math.min(b.right,innerWidth)-4;x+=4){var ok=document.elementsFromPoint(x,b.height/2).every(function(e){return !e.closest('button,a,input,[role=button],[tabindex]')});run=ok?run+1:0;if(run>best){best=run;at=x-run*2}}return at})()") or 300) * Z[0]
    bx = f[0] + spot()
    mouse('drag', bx, f[1] + h / 2, 60, 40); g = frame(); moved = (g[0] - f[0], g[1] - f[1])
    mouse('double', bx + 60, f[1] + 40 + h / 2); time.sleep(1); z = frame()
    mouse('double', z[0] + spot(), z[1] + h / 2); time.sleep(1); y = frame()
    say('  %s: page clicks=%s drag moved=%s double-click size %s -> %s -> %s' % (tag, clicks, moved, g[2:], z[2:], y[2:]))
    c = centres(); f = frame()
    mouse('move', f[0] + c[0][0], f[1] + c[0][1]); shot('%s-hover-%s' % (T[0], tag.replace(' ', '-')))
    say('    window', f, 'buttons', c); shot('%s-click-%s' % (T[0], tag.replace(' ', '-')), 2000, 2000)
    mouse('click', f[0] + c[1][0], f[1] + c[1][1] + 4); time.sleep(1.5); m = ax('get value of attribute "AXMinimized" of window 1'); back()
    ax('set value of attribute "AXMinimized" of window 1 to false'); time.sleep(1.5)
    after_min = centres(); f = frame()
    mouse('click', f[0] + c[0][0], f[1] + c[0][1] + 4); time.sleep(1.2); n = ax('count windows'); back()
    say('  %s: minimise click -> minimized=%s, back at %s; close click -> windows=%s, back at %s' % (tag, m, after_min, n, centres()))
Z = [1]; T = ['']
def scenario(tag):
    T[0] = tag; Z[0] = 1
    sh('defaults', 'delete', DOMAIN)
    backends = json.dumps([{'kind': 'remote', 'name': 'Probe', 'url': URL}])
    for key, *v in (('DataHome', '-string', str(root / ('data-' + tag))), ('QAHooks', '-bool', 'true'), ('QAWebStorage', '-bool', 'true'),
                    ('VoiceKeys', '-bool', 'false'), ('SUEnableAutomaticChecks', '-bool', 'false'), ('TitleBarDoubleClick', '-bool', 'true'),
                    ('WizardFilledScreenAfterSetup', '-bool', 'true'), ('backends', '-data', backends.encode().hex()), ('activeBackend', '-int', '0')):
        sh('defaults', 'write', DOMAIN, key, *v)
    APP[0] = root / 'apps' / tag / 'WizardOS.app'
    sh('/usr/bin/open', str(APP[0]))
    t0 = time.time(); seen = []
    while time.time() - t0 < 14:
        if not PID[0] or time.time() - t0 < 2: PID[0] = sh('pgrep', '-n', '-f', 'apps/%s/WizardOS.app/Contents/MacOS/Wizard$' % tag).stdout.strip()
        if PID[0]:
            c = centres()
            if c[0] != '?' and (not seen or seen[-1][1] != c): seen.append((round(time.time() - t0, 1), c))
        time.sleep(0.1)
    say(tag, 'pid', PID[0]); say('  first launch over time:', seen)
    front(); qa('window-size 1200x640'); time.sleep(1.5)
    st = state(); say('  url', st.get('url'), 'overlayHidden', st.get('overlayHidden'))
    line('actual size'); shot(tag + '-1-actual'); shot(tag + '-1-actual-full', 1200, 640)
    for size in ('1000x600', '700x600', '1200x640'):
        qa('window-size ' + size); time.sleep(1.2); line('resized ' + size)
    qa('reload'); t0 = time.time(); seen = []
    while time.time() - t0 < 7:
        c = centres()
        if not seen or seen[-1][1] != c: seen.append((round(time.time() - t0, 1), c))
    say('  reload over time:', seen)
    use('actual size')
    zoom('Zoom Out', 6)
    for z in (0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2):
        time.sleep(1); line('zoom %s' % z)
        if z in (0.5, 0.75, 1.5, 2): shot('%s-2-zoom-%s' % (tag, z))
        if z == 1.5: Z[0] = 1.5; use('zoom 1.5'); Z[0] = 1
        if z < 2: zoom('Zoom In')
    zoom('Actual Size'); time.sleep(1); line('actual size again')
    osa('tell application "Finder" to activate'); time.sleep(1); line('another app in front'); front(); line('in front again')
    ax('set visible to false'); time.sleep(1); ax('set visible to true'); front(); line('hidden and shown')
    ax('set value of attribute "AXFullScreen" of window 1 to true'); time.sleep(4); line('full screen'); shot(tag + '-3-fullscreen')
    ax('set value of attribute "AXFullScreen" of window 1 to false'); time.sleep(4); line('left full screen'); shot(tag + '-3-left-fullscreen')
    use('after full screen')
    qa('update-check'); time.sleep(1); n = 0
    while not (state().get('updateNotice') or {}).get('visible') and n < 240: n += 1; time.sleep(1)
    line('update card %s' % (state().get('updateNotice') or {}).get('visible')); shot(tag + '-4-update-card', 1200, 300)
    qa('connect ' + URL + 'plain.html'); time.sleep(5); line('page without a bar'); shot(tag + '-5-plain')
    qa('connect ' + URL); time.sleep(6); line('back on Wizard')
    qa('chooser-preview'); time.sleep(1.5); say('  chooser screen', centres(), state().get('title')); shot(tag + '-6-chooser')
    qa('reload'); time.sleep(6); line('back on Wizard')
    qa('connect http://127.0.0.1:48999/'); time.sleep(9); say("  can't reach", centres(), state().get('title')); shot(tag + '-7-cant-reach')
    qa('connect ' + URL); time.sleep(6); line('back on Wizard')
    qa('update-quit'); time.sleep(3); sh('kill', PID[0]); PID[0] = ''; time.sleep(2)
say(sh('sw_vers').stdout.replace('\n', ' '))
for tag in ('main', 'branch'):
    if (root / 'apps' / tag / 'WizardOS.app').exists():
        try: scenario(tag)
        except Exception as e: say(tag, 'failed: %r' % e)
srv.kill()
