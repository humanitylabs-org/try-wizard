#!/bin/bash
# fresh-guest.sh scenario (try-wizard#388): a fresh Mac installs exactly the Messenger release whose images its disk
# carries, and downloads no Messenger image after setup. This checkout's wizard-apps goes in (as the Mac's bundled
# code-only update puts it), then Messenger's install runs the way wizard-messenger.service runs it (install_messenger,
# then ensure_messenger_up). Pass: the installed Messenger commit equals the disk's cached one (messenger-images.json),
# and every image Messenger's install runs was already on the disk.
wait_up 2400
gsh <<'EOF'
systemctl stop wizard-messenger.path wizard-messenger.service 2>/dev/null
echo "--- the disk's cached releases"
python3 -c 'import json;d=json.load(open("/var/lib/wizard/messenger-images.json"));print([(a["id"],a["commit"][:12],a.get("source")) for a in d["apps"]])'
EOF
put_overlay opt/wizard/bin/wizard-apps
gsh <<'EOF' 2>&1 | tee "$W/messenger-pin.log"
cat > /var/tmp/pin.py <<'PY'
import importlib.machinery, importlib.util, json, subprocess
loader = importlib.machinery.SourceFileLoader("wa", "/opt/wizard/bin/wizard-apps")
spec = importlib.util.spec_from_loader("wa", loader); wa = importlib.util.module_from_spec(spec); loader.exec_module(wa)
c = wa.cli.Config()
wa.wam_env()
if wa.MESSENGER in wa.installed(c):
    print("messenger was installed before the check (the disk's own code got there first): installing it again")
    subprocess.run([str(wa.WAM), "uninstall", wa.MESSENGER, "--force"], capture_output=True, timeout=900)
try:
    store = wa.release_of(c, wa.MESSENGER_REPO)["commit"]
except Exception as e:  # noqa: BLE001
    store = f"? ({type(e).__name__})"
cached = [a for a in json.load(open(wa.MESSENGER_IMAGES))["apps"] if a["id"] == wa.MESSENGER][0]["commit"]
before = set(subprocess.run(["sudo", "docker", "images", "-q", "--no-trunc"], capture_output=True, text=True).stdout.split())
used = wa.install_messenger(c)
wa.ensure_messenger_up(c)
after = set(subprocess.run(["sudo", "docker", "images", "-q", "--no-trunc"], capture_output=True, text=True).stdout.split())
new = sorted(after - before)
size = sum(int(subprocess.run(["sudo", "docker", "image", "inspect", "-f", "{{.Size}}", i], capture_output=True,
                              text=True).stdout.strip() or 0) for i in new)
live = c.runtipi_root / "apps" / wa.cli.STORE / wa.MESSENGER
got = (live / ".wizard-commit").read_text().strip()
src = json.loads((live / ".wizard-source").read_text())
pin = c.runtipi_root / "repos" / wa.cli.STORE / "apps" / wa.MESSENGER / ".wizard-selection"
print(json.dumps({"used": used, "cached": cached, "installed": got, "store_now": store, "source": src.get("source"),
                  "pin_left": pin.exists(), "new_images": len(new), "new_bytes": size}))
PY
chmod 644 /var/tmp/pin.py
sudo -iu wizard env XDG_RUNTIME_DIR=/run/user/1000 python3 /var/tmp/pin.py 2>&1 | tail -25
echo "--- messenger containers"
docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -i messenger
EOF
echo "--- result"
python3 - "$W/messenger-pin.log" <<'PY'
import json, sys
t = open(sys.argv[1], errors="replace").read()
doc = next((json.loads(l) for l in t.splitlines() if l.startswith('{"used"')), {})
ok = doc.get("used") == "cached" and doc.get("installed") == doc.get("cached") and doc.get("new_images") == 0
print(f"MESSENGER_PIN_{'OK' if ok else 'FAIL'}: installed {doc.get('installed', '?')[:12]}, disk cached "
      f"{doc.get('cached', '?')[:12]}, Store now {str(doc.get('store_now', '?'))[:12]}; images pulled after setup: "
      f"{doc.get('new_images', '?')} ({doc.get('new_bytes', 0) / 1e9:.2f} GB); pin left: {doc.get('pin_left')}")
sys.exit(0 if ok else 1)
PY
