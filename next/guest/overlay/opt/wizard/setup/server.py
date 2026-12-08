#!/usr/bin/env python3
"""Wizard for Mac front door + first-run onboarding (WizardOS 0.2 stack).

Runs on the WizardOS VM host as the `wizard` user (docker group). Everything else is a Runtipi app installed by
os.sh: Hermes Agent (`hermes-agent`), the Wizard shell with the Agent Service and Wizard UX (`wizard-shell`), Files,
Transcriber, and so on. The Mac window always opens this server first:

* onboarding incomplete -> the onboarding page (name, brain, wake-up check, first chat)
* onboarding complete   -> redirect into the Wizard UX served by the wizard-shell app

Brains (applied inside the hermes-agent engine container with stock Hermes code, see hermes_brain.py):
* claude -> a Claude subscription sign-in, the same one the wizard-claude app runs (Claude Code's one-year
            `setup-token`): the claude.ai sign-in page opens in the Mac's browser and the owner pastes back the code
            it shows (try-wizard#251)
* chatgpt-> Hermes' own OpenAI Codex device-code login; the sign-in page opens in the Mac's browser
* apikey -> Anthropic or OpenRouter key saved to Hermes' .env
Start free (the Nous free-tier starter brain) is no longer offered (try-wizard#208, James, 30 Nov 2026): WizardOS
doesn't use Nous in its install path. An owner can still add Nous later in Wizard; setup answers `free` with FREE_GONE.

Private first (try-wizard#134, wizard-os DECISIONS #115, spec/AGENTS.md section 10), off by default: on when the Mac
asks for it (Mac apps before 0.8.11 open this page with `?private_first=1`; since try-wizard#171 the Mac doesn't),
when env WIZARD_PRIVATE_FIRST=1,
or when the box's own `wizard/private-first-setup` switch is on (the Agent Service's GET /wizard/v1/private-first).
WIZARD_PRIVATE_FIRST=0 forces it off. With it on, the brain step leads with Tinfoil and this server runs none of the
brains above: Continue switches the box's `wizard/private-first-setup` on (the owner's Look file, the same switch the
Linux install uses) and gives the owner's Tinfoil key to the wizard-tinfoil app on the box, whose hand-off has the
Agent Service make the private agent the default. Setup is done only once that agent has answered the owner's first
chat, opened through the Agent Service (try-wizard#303; it used to hand over to the Wizard UX Welcome before the agent
existed). Claude or ChatGPT are added later as a separate standard agent.

Tinfoil is always offered (try-wizard#227, James 30 Nov: private mode is standard; setup offers Claude, ChatGPT and
Tinfoil), unless WIZARD_PRIVATE_FIRST=0. Choosing it is the ask above. The 0.4.0 Mac disk runs an Agent Service
without the private-first route (and a UX without that Welcome), so there setup connects Tinfoil itself: the owner
pastes a Tinfoil API key, setup saves it where the guest's agent runtime reads it (runtime-secrets/tinfoil-key, 0600)
and creates the private agent through the Agent Service (/wizard/v1/agents, Private preset, Tinfoil's model; the
runtime runs it with Tinfoil's attestation proxy). The wake-up check and the first chat then go to that agent, and
the front door opens its Chats (`?agent=<id>`).
"""

from __future__ import annotations

import asyncio
import base64
import errno
import hashlib
import json
import os
import secrets
import socket
import stat
import re
import subprocess
import threading
import time
import traceback
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any
from urllib.parse import quote, urlsplit

import aiohttp
from aiohttp import web

ROOT = Path(os.environ.get("WIZARD_ROOT", "/var/lib/wizard"))
STATE_PATH = ROOT / "setup.json"
PORTRAIT_PATH = ROOT / "portrait"
STATIC = Path(__file__).resolve().parent / "static"
BRAIN_SCRIPT = (Path(__file__).resolve().parent / "hermes_brain.py").read_text()
HOST = os.environ.get("WIZARD_SETUP_HOST", "127.0.0.1")
PORT = int(os.environ.get("WIZARD_SETUP_PORT", "8930"))
RUNTIPI = Path(os.environ.get("RUNTIPI_ROOT", "/home/wizard/runtipi"))
# The wizard-shell app (Agent Service + Wizard UX) on the VM's loopback.
SHELL_ORIGIN = os.environ.get("WIZARD_SHELL_ORIGIN", "http://127.0.0.1:8924")
# The Mac app reaches the shell through a vsock bridge on this loopback port.
PUBLIC_UX_ORIGIN = os.environ.get("WIZARD_PUBLIC_UX_ORIGIN", "http://127.0.0.1:48023")
UX_PATH = "/wizard-os-home/"
OPEN_URL_CMD = os.environ.get("WIZARD_OPEN_URL_CMD", "/opt/wizard/bin/wizard-open-url")
CODEX_DEVICE_URL = "https://auth.openai.com/codex/device"
# The Claude subscription sign-in link, exactly as the wizard-claude app's Claude Code builds it for `setup-token`
# (claude.ai sign-in, inference only, paste-the-code redirect). hermes_brain.py `claude` finishes it with the same client.
CLAUDE_AUTHORIZE_URL = "https://claude.com/cai/oauth/authorize"
CLAUDE_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
CLAUDE_REDIRECT_URI = "https://platform.claude.com/oauth/code/callback"
CLAUDE_SCOPE = "user:inference"

# One onboarding on two devices (try-wizard#342). While setup isn't done this page is also on the Wizard's own
# private address at SETUP_PATH (Tailscale Serve, the owner's tailnet login only), and Wizard UX on the owner's phone
# opens it instead of starting a Welcome of its own. Marker in /api/state so Wizard UX knows it is this page.
SETUP_KIND = "wizard-mac-setup/1"
SETUP_PATH = "/wizard-setup"
SETUP_STEPS = {"1", "2", "3", "bring", "4", "5"}

_state_lock = threading.Lock()
_codex: dict[str, Any] = {"status": "idle"}
_codex_lock = threading.RLock()
_codex_lifecycle = asyncio.Lock()
# The one Claude sign-in in progress: {attempt, verifier, state, url}. Memory only (the verifier must never be stored).
_claude: dict[str, Any] = {}
_voice_retry_lock = asyncio.Lock()
_voice_retry_at = -float("inf")
VOICE_PATH = ROOT / "voice.json"

# The CLI's death does NOT stop `docker exec` inside the container. Keep the stock
# auth script intact, but fence its process with an attempt-scoped lock/kill handshake.
# A cancellation marker also covers cancel arriving before exec actually starts.
_CODEX_RUN = r'''
import fcntl, os, pathlib, sys
attempt = sys.argv[2]
base = pathlib.Path('/tmp/wizard-codex-' + attempt)
with open(str(base) + '.lock', 'w') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    if pathlib.Path(str(base) + '.cancel').exists():
        sys.exit(0)
    pathlib.Path(str(base) + '.pid').write_text(str(os.getpid()))
    if pathlib.Path(str(base) + '.cancel').exists():
        sys.exit(0)
    source = sys.argv[3]
    sys.argv = ['hermes_brain.py', 'codex', attempt]
    exec(compile(source, 'hermes_brain.py', 'exec'), {'__name__': '__main__'})
'''
_CODEX_CANCEL = r'''
import fcntl, os, pathlib, signal, sys, time
base = pathlib.Path('/tmp/wizard-codex-' + sys.argv[1])
pathlib.Path(str(base) + '.cancel').touch()
with open(str(base) + '.lock', 'a') as lock:
    deadline = time.monotonic() + 6
    while True:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            try:
                pid = int(pathlib.Path(str(base) + '.pid').read_text())
                # Never kill a reused PID belonging to something else.
                args = pathlib.Path('/proc/%s/cmdline' % pid).read_bytes().split(b'\0')
                if sys.argv[1].encode() in args:
                    os.kill(pid, signal.SIGKILL)
            except (FileNotFoundError, ProcessLookupError, ValueError):
                pass
            if time.monotonic() > deadline:
                raise RuntimeError('Previous ChatGPT attempt did not stop')
            time.sleep(.05)
'''


# ── state ──────────────────────────────────────────────────────────────────


def load_state() -> dict[str, Any]:
    try:
        return json.loads(STATE_PATH.read_text())
    except (OSError, ValueError):
        return {}


def save_state(**changes: Any) -> dict[str, Any]:
    with _state_lock:
        state = load_state()
        state.update(changes)
        ROOT.mkdir(parents=True, exist_ok=True)
        tmp = STATE_PATH.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, indent=2))
        os.chmod(tmp, 0o600)
        tmp.replace(STATE_PATH)
        return state


def public_state() -> dict[str, Any]:
    state = load_state()
    return {
        "name": state.get("name", ""),
        "hasPortrait": PORTRAIT_PATH.exists(),
        "brain": state.get("brain"),
        "verified": bool(state.get("verified")),
        "done": bool(state.get("done")),
        "firstSessionId": state.get("firstSessionId"),
        "uxOrigin": PUBLIC_UX_ORIGIN,
        "bring": state.get("bring"),
        # One onboarding on two devices (try-wizard#342): the step the owner is on, which device moved it there, and
        # whether the owner's phone has opened this Wizard. The Mac and the phone both follow these.
        "setup": SETUP_KIND,
        "step": state.get("step"),
        "stepBy": state.get("stepBy"),
        "stepAt": state.get("stepAt"),
        "verifyReply": state.get("verifyReply") if state.get("verified") else None,
        "phoneSeen": bool(state.get("phoneSeenAt") or state.get("phoneOpened")),
    }


# ── the installed apps ─────────────────────────────────────────────────────


def app_dir(app_id: str) -> Path | None:
    for d in sorted(RUNTIPI.glob(f"app-data/*/{app_id}")):
        return d
    return None


def app_env(app_id: str) -> dict[str, str]:
    d = app_dir(app_id)
    out: dict[str, str] = {}
    try:
        for line in (d / "app.env").read_text().splitlines() if d else []:
            if "=" in line and not line.startswith("#"):
                k, v = line.split("=", 1)
                out[k.strip()] = v.strip().strip("'\"")
    except OSError:
        pass
    return out


def docker(*args: str, stdin: str | None = None, timeout: float = 60) -> subprocess.CompletedProcess:
    return subprocess.run(["docker", *args], input=stdin, capture_output=True, text=True, timeout=timeout)


def engine() -> str:
    """The container running Hermes itself (the hermes-agent app's engine service)."""
    r = docker("ps", "--filter", "label=com.docker.compose.service=hermes-agent-engine", "--format", "{{.Names}}")
    name = r.stdout.strip().splitlines()[0] if r.stdout.strip() else ""
    if not name:
        raise RuntimeError("Hermes Agent isn't running yet. Give it a moment and try again.")
    return name


def hermes_origin() -> str:
    r = docker("inspect", engine(), "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}")
    ips = r.stdout.split()
    if not ips:
        raise RuntimeError("Hermes Agent has no network address yet.")
    return f"http://{ips[0]}:8642"


def hermes_key() -> str:
    return app_env("hermes-agent").get("HERMES_API_KEY", "")


def brain_exec(command: str, payload: dict | None = None, timeout: float = 120) -> dict[str, Any]:
    """Run hermes_brain.py inside the Hermes container; return its last JSON line."""
    r = docker("exec", "-i", "-u", "hermes", engine(), "/opt/hermes/.venv/bin/python", "-c", BRAIN_SCRIPT, command,
               stdin=json.dumps(payload or {}), timeout=timeout)
    lines = [l for l in r.stdout.splitlines() if l.startswith("{")]
    result = json.loads(lines[-1]) if lines else {"error": (r.stderr or r.stdout)[-400:] or f"exit {r.returncode}"}
    if result.get("error"):
        raise RuntimeError(result["error"])
    return result


def open_on_mac(url: str) -> bool:
    try:
        return subprocess.run([OPEN_URL_CMD, url], timeout=8).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def write_shell_settings(name: str) -> None:
    """The Agent Service's settings.json (agent name), read by Wizard UX through /wizard/v1/bootstrap."""
    d = app_dir("wizard-shell")
    if not d:
        return
    path = d / "data" / "wizard-os" / "settings.json"
    try:
        settings = json.loads(path.read_text())
    except (OSError, ValueError):
        settings = {"schema": 1}
    settings.setdefault("agent", {})["name"] = name
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(settings, indent=1) + "\n")
    tmp.replace(path)


async def apply_shell_name(name: str) -> None:
    """Give the Agent Service the Wizard's name, where every device's Wizard UX reads it (try-wizard#342).

    The 0.4.0 disk runs the Service as the `wizard-shell` app, which reads its settings.json file. Today's boxes run it
    as the `wizard-agent-service` app, which keeps that file in its own data folder, so the file write never reached it
    and a phone paired during setup opened at "Name your Wizard". There the name goes through the Service's own settings
    API, as Wizard UX's Name your Wizard does (GET, then PUT the agent block back with the new name). Raises when the
    name did not get there."""
    if app_dir("wizard-shell") is not None:
        await asyncio.to_thread(write_shell_settings, name)
        return
    status, current = await shell("GET", "/wizard/v1/settings", timeout=6)
    if status != 200 or not isinstance(current, dict):
        raise RuntimeError(f"the Agent Service settings answered {status}")
    settings: Any = current.get("settings")
    agent: Any = settings.get("agent") if isinstance(settings, dict) else None
    agent = agent if isinstance(agent, dict) else {}
    status, saved = await shell("PUT", "/wizard/v1/settings", {"agent": {**agent, "name": name}}, timeout=10,
                                headers={"Origin": PUBLIC_UX_ORIGIN})
    got = ((saved.get("settings") or {}).get("agent") or {}).get("name") if isinstance(saved, dict) else None
    if status >= 300 or got not in (None, name):
        raise RuntimeError(f"the Agent Service did not take the name ({status})")


async def restart_hermes() -> None:
    global _stopped_turn
    await asyncio.to_thread(docker, "restart", "-t", "20", engine(), timeout=120)
    _stopped_turn = False   # a wake-up turn setup stopped waiting for ends with the engine (try-wizard#307)
    await wait_hermes_ready(timeout=120)


async def wait_hermes_ready(timeout: float = 60) -> bool:
    deadline = time.monotonic() + timeout
    async with aiohttp.ClientSession() as session:
        while time.monotonic() < deadline:
            try:
                origin = await asyncio.to_thread(hermes_origin)
                async with session.get(f"{origin}/health", headers={"Authorization": f"Bearer {hermes_key()}"},
                                       timeout=aiohttp.ClientTimeout(total=3)) as resp:
                    if resp.status == 200:
                        return True
            except (aiohttp.ClientError, asyncio.TimeoutError, RuntimeError, subprocess.SubprocessError):
                pass
            await asyncio.sleep(1)
    return False


async def hermes(method: str, path: str, body: Any = None, *, timeout: float = 240,
                 headers: dict[str, str] | None = None, target: tuple[str, str] | None = None) -> tuple[int, Any]:
    """The main Hermes, or with `target` = (origin, key) another agent's own Hermes (the private agent)."""
    origin, key = target if target else (None, hermes_key())
    all_headers = {"Authorization": f"Bearer {key}", "Content-Type": "application/json"}
    all_headers.update(headers or {})
    if origin is None:
        origin = await asyncio.to_thread(hermes_origin)
    return await _request(method, f"{origin}{path}", body, all_headers, timeout)


# wizard-os#133: with the browser boundary on (`wam browser-boundary on`), every owner call needs the box's shell
# token. The setup page is a program on the box (the owner there, wizard-os spec/OWNER_PROOF.md), so it reads the same
# file the App Manager's own owner-API clients read (wam/browser_boundary.py owner_headers). No file: no header.
SHELL_TOKEN_FILE = Path(os.environ.get("WIZARD_OS_HOME", str(Path.home() / ".wizard-os"))).expanduser() \
    / "browser-boundary" / "shell-token"


def shell_token_headers() -> dict[str, str]:
    try:
        got = SHELL_TOKEN_FILE.read_text(encoding="utf-8").strip()
    except (OSError, UnicodeError):
        return {}
    return {"X-Wizard-Shell-Token": got} if re.fullmatch(r"[0-9a-f]{64}", got) else {}


async def shell(method: str, path: str, body: Any = None, *, timeout: float = 60,
                headers: dict[str, str] | None = None) -> tuple[int, Any]:
    """The Agent Service API (what Wizard UX itself calls), on the VM's loopback."""
    all_headers = {"Content-Type": "application/json", "Host": urlsplit(PUBLIC_UX_ORIGIN).netloc,
                   **shell_token_headers(), **(headers or {})}
    return await _request(method, f"{SHELL_ORIGIN}{path}", body, all_headers, timeout)


async def _request(method: str, url: str, body: Any, headers: dict[str, str], timeout: float) -> tuple[int, Any]:
    async with aiohttp.ClientSession() as session:
        async with session.request(method, url, headers=headers, data=None if body is None else json.dumps(body),
                                   timeout=aiohttp.ClientTimeout(total=timeout)) as resp:
            text = await resp.text()
            try:
                return resp.status, json.loads(text)
            except ValueError:
                return resp.status, text


# ── private first (try-wizard#134) ─────────────────────────────────────────
PRIVATE_FIRST_SWITCH = "wizard/private-first-setup"
PRIVATE_FIRST_STATE = "/wizard/v1/private-first"
LOOK_FILE = "/wizard/v1/pages/wizard-look/look.json"
PRIVATE_FIRST_REFUSAL = ("Private first is on: connect Tinfoil first. Claude or ChatGPT can be added after that "
                         "as a separate second agent.")


def private_first_forced() -> bool | None:
    """Env WIZARD_PRIVATE_FIRST: '1' forces it on, '0' off, anything else follows the Mac and the box switch."""
    value = os.environ.get("WIZARD_PRIVATE_FIRST", "")
    return True if value == "1" else False if value == "0" else None


async def private_first() -> dict[str, Any]:
    """Whether this setup runs private first. Only an Agent Service that serves the private-first route can."""
    forced = private_first_forced()
    try:
        status, answer = await shell("GET", PRIVATE_FIRST_STATE, timeout=8)
    except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
        status, answer = 0, None
    reply: dict[str, Any] = answer if isinstance(answer, dict) else {}
    supported = status == 200 and isinstance(reply.get("on"), bool)
    asked = load_state().get("privateFirst") is True
    on = supported and forced is not False and (forced is True or asked or reply.get("on") is True)
    agent = reply.get("private_agent") if supported else None
    # Tinfoil is offered at setup on every box (try-wizard#227) unless WIZARD_PRIVATE_FIRST=0; without the route
    # (`supported` false) setup connects it itself (connect_private_agent).
    return {"on": bool(on), "supported": supported, "privateAgent": agent if isinstance(agent, str) else None,
            "offered": forced is not False}


def _look_stamps(look: dict[str, Any]) -> list[float]:
    stamps: list[float] = []
    for group in ("tweaks", "defaults", "views"):
        for choice in (look.get(group) or {}).values() if isinstance(look.get(group), dict) else ():
            if isinstance(choice, dict) and isinstance(choice.get("at"), (int, float)):
                stamps.append(choice["at"])
    for key in ("skin", "desktopBackdrop"):
        if isinstance(look.get(key), dict) and isinstance(look[key].get("at"), (int, float)):
            stamps.append(look[key]["at"])
    return stamps


def look_with_private_first(text: str | None) -> dict[str, Any] | None:
    """The owner's Look file (wizard-ux core/look-sync.js) with the private-first switch on; None = already on.

    A new revision (`at` above every one seen) so every device's look sync keeps it. Never overwrites a file it can't
    read: that would drop the owner's skin and switches."""
    if text is None:
        look: dict[str, Any] = {"version": 1, "skin": None, "tweaks": {}}
    else:
        try:
            look = json.loads(text)
        except ValueError:
            look = None  # type: ignore[assignment]
        if not isinstance(look, dict) or look.get("version") != 1:
            raise RuntimeError("look file unreadable")
    tweaks = look.get("tweaks") if isinstance(look.get("tweaks"), dict) else {}
    if isinstance(tweaks.get(PRIVATE_FIRST_SWITCH), dict) and tweaks[PRIVATE_FIRST_SWITCH].get("on") is True:
        return None
    tweaks[PRIVATE_FIRST_SWITCH] = {"on": True, "at": int(max(_look_stamps(look), default=0)) + 1}
    look["tweaks"] = tweaks
    return look


async def switch_private_first_on() -> None:
    """Turn the box's `wizard/private-first-setup` switch on through the Agent Service Pages file API (as Wizard UX's
    look sync does), so the Agent Service and the Welcome both run private first. A stale save (409) is retried."""
    for _ in range(3):
        status, found = await shell("GET", LOOK_FILE, timeout=15)
        if status == 200 and isinstance(found, dict) and isinstance(found.get("text"), str):
            text, version = found["text"], found.get("version")
        elif status == 404:
            text, version = None, None
        else:
            raise RuntimeError(f"look file read failed ({status})")
        look = look_with_private_first(text)
        if look is None:
            return
        status, _ = await shell("PUT", LOOK_FILE, {"text": json.dumps(look, indent=1) + "\n", "version": version},
                                timeout=15)
        if status == 200:
            return
        if status != 409:
            raise RuntimeError(f"look file save failed ({status})")
    raise RuntimeError("look file kept changing")


PRIVATE_FIRST_SETTLE_S = 8.0   # the Agent Service caches the Look switch for 3 s (channels-switch ttlMs)


async def wait_until_private_first_reads_on(limit: float | None = None) -> bool:
    """After the switch is saved, wait until the Agent Service itself answers on:true before handing over. Its switch
    read is cached for a few seconds, and the Welcome reads it once at boot: handing over too early showed Claude
    first in Connect your AI (try-wizard#134 tester). Gives up after `limit` seconds; the hand-over still happens."""
    end = time.monotonic() + (PRIVATE_FIRST_SETTLE_S if limit is None else limit)
    while True:
        try:
            status, answer = await shell("GET", PRIVATE_FIRST_STATE, timeout=4)
        except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
            status, answer = 0, None
        if status == 200 and isinstance(answer, dict) and answer.get("on") is True:
            return True
        if time.monotonic() >= end:
            return False
        await asyncio.sleep(0.5)


async def refuse_if_private_first() -> web.Response | None:
    """With private first on, this server runs no brain of its own (one implementation: the connection apps)."""
    if (await private_first())["on"]:
        return json_error(PRIVATE_FIRST_REFUSAL, 409)
    return None


# ── Tinfoil on a box without the private-first route (try-wizard#227) ───────
# The guest's agent runtime (wizard-agent-runtime.service, `--tinfoil-key-file`) reads the owner's Tinfoil key from
# this file when it starts a Tinfoil agent, and runs it with Tinfoil's attestation proxy; the Agent Service never
# holds the key. Setup writes it (0600, the `wizard` user owns runtime-secrets) and never sends it anywhere else.
TINFOIL_KEY_FILE = Path(os.environ.get("WIZARD_TINFOIL_KEY_FILE",
                                       str(RUNTIPI / "app-data/wizard-os/runtime-secrets/tinfoil-key")))
AGENTS_DIR = Path(os.environ.get("WIZARD_AGENTS_DIR", str(RUNTIPI / "app-data/wizard-os/agents")))
TINFOIL_MODEL = "glm-5-3"   # the Agent Service's Tinfoil model; agent-options names the one it takes
PRIVATE_AGENT_IDEMPOTENCY = "wizard-setup-private-agent"
PRIVATE_AGENT_CREATE_S = 1200.0   # creating it pulls Tinfoil's proxy image and installs the agent app
PRIVATE_AGENT_START_S = 600.0
# The guest's agent runtime (wizard-agent-runtime.service, ops/agent-runtime/agent_runtime.py) installs and starts the
# private agent; the Agent Service calls it once when the agent is made. A failed first install (Runtipi still starting
# right after boot: `GET /marketplace/all -> 404`) is never tried again by the Agent Service, and its start route
# can't install, so setup asks the runtime again itself, with the token the runtime and the Agent Service share
# (try-wizard#254).
AGENT_RUNTIME_URL = os.environ.get("WIZARD_AGENT_RUNTIME_URL", "http://127.0.0.1:7795")
AGENT_RUNTIME_TOKEN_FILE = Path(os.environ.get("WIZARD_AGENT_RUNTIME_TOKEN_FILE",
                                               str(RUNTIPI / "app-data/wizard-os/runtime-secrets/runtime-token")))
PRIVATE_AGENT_RETRY_S = 20.0
PRIVATE_UNAVAILABLE = "This Wizard can't run a private Tinfoil agent yet. Sign in with ChatGPT or use an API key."
TINFOIL_KEY_SHAPE = re.compile(r"[\x21-\x7e]{20,512}")


def private_brain(state: dict[str, Any] | None = None) -> dict[str, Any] | None:
    """The private agent setup connected (brain kind `private` with an agent id), or None."""
    brain = (state if state is not None else load_state()).get("brain")
    if isinstance(brain, dict) and brain.get("kind") == "private" and isinstance(brain.get("agent"), str) \
            and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", brain["agent"]):
        return brain
    return None


def write_tinfoil_key(key: str) -> bool:
    """Save the key for the agent runtime; True when it changed. Never follows a link, never leaves it readable."""
    folder = TINFOIL_KEY_FILE.parent
    if not folder.is_dir():
        raise FileNotFoundError(str(folder))
    try:
        if TINFOIL_KEY_FILE.read_text().strip() == key:
            os.chmod(TINFOIL_KEY_FILE, 0o600)
            return False
    except OSError:
        pass
    if TINFOIL_KEY_FILE.is_symlink():
        raise RuntimeError("tinfoil key file is a link")
    tmp = folder / f".tinfoil-key.{secrets.token_hex(6)}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(key + "\n")
        tmp.replace(TINFOIL_KEY_FILE)
    finally:
        tmp.unlink(missing_ok=True)
    return True


def _agent_error(answer: Any, status: int) -> str:
    detail = answer.get("error") if isinstance(answer, dict) else None
    return str(detail or f"error {status}")[:120]


async def tinfoil_offer() -> tuple[str, str] | None:
    """(model, preset) when this box's Agent Service can make a private Tinfoil agent (agent-options), else None."""
    try:
        status, options = await shell("GET", "/wizard/v1/agent-options", timeout=20)
    except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
        return None
    if status != 200 or not isinstance(options, dict):
        return None
    providers = [p for p in options.get("providers") or [] if isinstance(p, dict) and p.get("id") == "tinfoil"]
    presets = [p for p in options.get("presets") or [] if isinstance(p, dict) and p.get("id") == "private"]
    if not providers or not presets:
        return None
    models = [str(m["id"]) for m in providers[0].get("models") or [] if isinstance(m, dict) and isinstance(m.get("id"), str)]
    if not models:
        return None
    return (TINFOIL_MODEL if TINFOIL_MODEL in models else models[0]), "private"


async def existing_private_agent() -> dict[str, Any] | None:
    status, answer = await shell("GET", "/wizard/v1/agents", timeout=30)
    agents = answer.get("agents") if status == 200 and isinstance(answer, dict) else None
    for agent in agents or []:
        if isinstance(agent, dict) and agent.get("privacy") == "private" \
                and (agent.get("model") or {}).get("provider") == "tinfoil" and isinstance(agent.get("id"), str):
            return agent
    return None


async def connect_private_agent(body: Any) -> web.Response:
    """Tinfoil without the private-first route: save the owner's key and make (or restart) the private agent."""
    key = str(body.get("key", "") if isinstance(body, dict) else "").strip()
    if not key:
        return json_error("Paste your Tinfoil API key. You make one at dash.tinfoil.sh, under API Keys.")
    if not TINFOIL_KEY_SHAPE.fullmatch(key):
        return json_error("That key doesn't look right. Paste the whole Tinfoil API key.")
    offer = await tinfoil_offer()
    if not offer or not TINFOIL_KEY_FILE.parent.is_dir():
        return json_error(PRIVATE_UNAVAILABLE, 409)
    model, preset = offer
    try:
        changed = await asyncio.to_thread(write_tinfoil_key, key)
    except Exception:
        log_failure("Saving the Tinfoil key")
        return json_error("Your Wizard could not save the Tinfoil key. Try again.", 500)
    state = load_state()
    name = state.get("name") or "Wizard"
    agent = await existing_private_agent()
    if agent:
        # The runtime adds the key when it starts the agent: a new key needs a restart to reach it.
        if changed and agent.get("status") in ("running", "starting"):
            await shell("POST", f"/wizard/v1/agents/{agent['id']}/stop", {}, timeout=PRIVATE_AGENT_START_S)
        status, answer = await shell("POST", f"/wizard/v1/agents/{agent['id']}/start", {}, timeout=PRIVATE_AGENT_START_S)
        if status >= 300:
            return json_error(f"Your private agent could not start ({_agent_error(answer, status)}). Try again.", 502)
    else:
        request = {"label": name, "harness": "hermes", "model": {"provider": "tinfoil", "model": model},
                   "permissions": {"preset": preset}}
        try:
            status, answer = await shell("POST", "/wizard/v1/agents", request, timeout=PRIVATE_AGENT_CREATE_S,
                                         headers={"Idempotency-Key": PRIVATE_AGENT_IDEMPOTENCY})
        except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
            log_failure("Creating the private agent")
            status, answer = 0, None
        agent = answer.get("agent") if isinstance(answer, dict) else None
        if status >= 300 or not isinstance(agent, dict) or not isinstance(agent.get("id"), str):
            # A slow create can still finish in the Agent Service: a retry finds it (existing_private_agent).
            return json_error(f"Your Wizard could not make its private agent ({_agent_error(answer, status)}). "
                              "Try again.", 502)
    save_state(brain={"kind": "private", "provider": "tinfoil", "model": model, "agent": agent["id"],
                      "label": "Tinfoil (private)"}, verified=False)
    return web.json_response({**public_state(), "privateFirst": await private_first(),
                              "bringOffered": await bring_offered()})


# ── Tinfoil on a box with the private-first route (try-wizard#303) ──────────
# Setup used to hand over to the Wizard UX Welcome here, before Tinfoil was even signed in, and marked itself done
# with no agent. The window then read its agent list before the private agent existed and kept the switched-off
# standard agent ("Default model", every message "Not sent"), and the first chat hit the private agent while it was
# still starting (503 agent_unavailable). Now setup signs in to Tinfoil itself, through the Tinfoil app on the box
# (its own /api/connect, the call its sign-in page makes; Tinfoil then hands off to the Agent Service, which makes
# the private agent the box's default), waits until that agent runs, and opens the owner's first chat through the
# Agent Service (the route the window uses), retrying while it still answers 503, until the agent replies. Only then
# is setup done, and the window opens on that agent.
WIZARD_OS_HOME = Path(os.environ.get("WIZARD_OS_HOME", str(Path.home() / ".wizard-os"))).expanduser()
TINFOIL_APP = "wizard-tinfoil"
TINFOIL_DEFAULT_ORIGIN = "http://127.0.0.1:18804"
# Tinfoil's Connect checks the key with Tinfoil, then waits for the Agent Service's hand-off (its own wait: 260 s).
TINFOIL_CONNECT_S = 330.0
FIRST_CHAT_RETRY_S = 300.0   # the private agent answers 503 agent_unavailable until its Hermes is up
FIRST_REPLY_S = 300.0        # a first turn on a just-started agent (Tinfoil's attestation, cold model)
VIA_PRIVATE_FIRST = "private-first"
# Tinfoil took the key but its hand-off didn't land (e.g. "agent not reachable"): it tries again by itself after
# 2 minutes, so the agent may still come; after this long the owner gets Tinfoil's words and Connect again.
HANDOFF_GRACE_S = 300.0


def tinfoil_origin() -> str:
    """The Tinfoil app's own loopback address (apps.json `view.url`), which it trusts as Host and Origin."""
    forced = os.environ.get("WIZARD_TINFOIL_URL", "").strip()
    if forced:
        return forced.rstrip("/")
    try:
        listed = json.loads((WIZARD_OS_HOME / "apps.json").read_text())
    except (OSError, ValueError):
        listed = None
    apps = listed.get("apps") if isinstance(listed, dict) else listed
    for app in apps if isinstance(apps, list) else []:
        if isinstance(app, dict) and app.get("id") == TINFOIL_APP:
            url = (app.get("view") or {}).get("url") if isinstance(app.get("view"), dict) else None
            parts = urlsplit(url) if isinstance(url, str) else None
            if parts and parts.scheme == "http" and parts.hostname in ("127.0.0.1", "localhost") and parts.port:
                return f"http://{parts.hostname}:{parts.port}"
    return TINFOIL_DEFAULT_ORIGIN


async def tinfoil_connect(key: str) -> tuple[web.Response | None, str]:
    """Give the owner's key to the Tinfoil app: (its refusal or None, what it said about the hand-off when that
    didn't land; '' when it handed the key to the private agent or is still handing off)."""
    origin = await asyncio.to_thread(tinfoil_origin)
    headers = {"Content-Type": "application/json", "Origin": origin, "X-Wizard-Request": "1"}
    try:
        status, answer = await _request("POST", f"{origin}/api/connect", {"apiKey": key}, headers, TINFOIL_CONNECT_S)
    except asyncio.TimeoutError:
        # Tinfoil saved the key and is still waiting for the Agent Service: the agent comes; wait_private_first_agent.
        print("setup: Tinfoil's Connect is still handing off to the Agent Service; waiting for the agent", flush=True)
        return None, ""
    except (aiohttp.ClientError, OSError):
        log_failure("Connecting Tinfoil")
        return json_error("Your Wizard couldn't reach its Tinfoil app. Try again in a moment.", 502), ""
    said = answer.get("error") if isinstance(answer, dict) and isinstance(answer.get("error"), str) else ""
    if status == 400:
        return json_error(said or "Tinfoil didn't accept this key. Check it and try again.", 400), ""
    if status >= 300:
        print(f"setup: Tinfoil's Connect answered {status}: {said[:200]}", flush=True)
        return json_error(f"Tinfoil couldn't connect ({said[:120] or f'error {status}'}). Try again.", 502), ""
    if isinstance(answer, dict) and answer.get("chatIntegration") == "private_agent":
        return None, ""
    print(f"setup: Tinfoil took the key; its hand-off didn't land yet: {said[:200]}", flush=True)
    return None, said[:300] or "Tinfoil couldn't hand your key to the private agent yet."


async def wait_private_first_agent(limit: float | None = None) -> str | None:
    """The private agent the Agent Service made the box's default (its private-first state), once it names one."""
    end = time.monotonic() + (PRIVATE_AGENT_CREATE_S if limit is None else limit)
    while True:
        try:
            status, answer = await shell("GET", PRIVATE_FIRST_STATE, timeout=15)
        except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
            status, answer = 0, None
        agent = answer.get("private_agent") if status == 200 and isinstance(answer, dict) else None
        if isinstance(agent, str) and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", agent):
            return agent
        if time.monotonic() >= end:
            return None
        await asyncio.sleep(2)


async def wait_service_agent(agent_id: str, limit: float | None = None) -> str | None:
    """None once the Agent Service lists the agent running (its Hermes answers), else why not."""
    end, why = time.monotonic() + (PRIVATE_AGENT_START_S if limit is None else limit), "starting"
    while True:
        try:
            status, answer = await shell("GET", f"/wizard/v1/agents/{agent_id}", timeout=15)
        except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
            status, answer = 0, None
        agent = answer.get("agent") if status == 200 and isinstance(answer, dict) else None
        if status == 404:
            return "it is gone"
        if isinstance(agent, dict):
            if agent.get("status") == "running":
                return None
            why = str(agent.get("status_detail") or agent.get("status") or "starting")[:120]
        if time.monotonic() >= end:
            return why
        await asyncio.sleep(2)


async def shell_retrying(method: str, path: str, body: Any, limit: float, **kwargs: Any) -> tuple[int, Any]:
    """A call the agent may still refuse while it starts (503 agent_unavailable): asked again until `limit`."""
    end = time.monotonic() + limit
    while True:
        try:
            status, answer = await shell(method, path, body, **kwargs)
        except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
            status, answer = 0, None
        if status not in (0, 502, 503, 504) or time.monotonic() >= end:
            return status, answer
        await asyncio.sleep(3)


def _message_text(message: Any) -> str:
    content = message.get("content") if isinstance(message, dict) else None
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(part.get("text", "") for part in content if isinstance(part, dict)
                       and isinstance(part.get("text"), str))
    return ""


async def first_reply(session_id: str, agent_id: str, limit: float | None = None) -> str:
    """The agent's first answer in the owner's first chat (read through the Agent Service), or '' after `limit`."""
    end = time.monotonic() + (FIRST_REPLY_S if limit is None else limit)
    while True:
        try:
            status, answer = await shell("GET", f"/wizard/hermes/api/sessions/{session_id}/messages?agent={agent_id}",
                                         timeout=15)
        except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
            status, answer = 0, None
        rows = (answer.get("messages") or answer.get("data")) if status == 200 and isinstance(answer, dict) else None
        for message in rows if isinstance(rows, list) else []:
            if isinstance(message, dict) and message.get("role") == "assistant" and _message_text(message).strip():
                return _message_text(message).strip()
        if time.monotonic() >= end:
            return ""
        await asyncio.sleep(2)


async def first_chat_via_service(state: dict[str, Any], private: dict[str, Any]) -> web.Response:
    """The wake-up check for a private-first box: the owner's first chat, opened through the Agent Service on the
    private agent, answered by it. Its reply is the Wizard's first words; the chat stays in its Chats."""
    agent_id, name = private["agent"], str(state.get("name") or "Wizard")
    why = await wait_service_agent(agent_id)
    if why:
        return json_error(f"Your private agent hasn't started yet ({why}). Try again in a moment.", 503)
    pin = {"agent": agent_id}
    session_id = state.get("firstSessionId") if isinstance(state.get("firstSessionId"), str) else None
    asked = False
    if not session_id:
        session_id = f"wizard_{int(time.time() * 1000)}_{uuid.uuid4().hex[:12]}"
        status, _ = await shell_retrying("POST", "/wizard/hermes/api/sessions",
                                         {"source": "wizard-mobile", "id": session_id, **pin}, FIRST_CHAT_RETRY_S)
        if status >= 300 or status == 0:
            return json_error(f"Your private agent isn't taking chats yet ({status or 'no answer'}). "
                              "Try again in a moment.", 503)
        await shell("PATCH", f"/wizard/hermes/api/sessions/{session_id}", {"title": f"Meet {name}", **pin})
        save_state(firstSessionId=session_id, firstSessionOpened=True)
    elif await first_reply(session_id, agent_id, limit=0):
        asked = True   # answered already (an earlier check timed out just before the reply)
    if not asked:
        status, _ = await shell_retrying("POST", "/wizard/hermes/v1/runs", {
            "session_id": session_id, "input": FIRST_TASK.format(name=name), **pin}, FIRST_CHAT_RETRY_S,
            headers={"Idempotency-Key": uuid.uuid4().hex})
        if status >= 300 or status == 0:
            return json_error(f"Your private agent didn't take its first message ({status or 'no answer'}). "
                              "Try again in a moment.", 503)
    reply = await first_reply(session_id, agent_id)
    if not reply or _REFUSED.search(reply) and re.search(r"Provider said:", reply, re.IGNORECASE):
        return wake_up_failure(state, reply, None if reply else "no reply in time")
    save_state(verified=True, verifyReply=reply)
    return web.json_response({"reply": reply, **public_state()})


async def private_agent_containers(agent_id: str) -> list[str]:
    """The private agent's running Hermes container(s), by compose service, else by name."""
    r = await asyncio.to_thread(docker, "ps", "--filter", f"label=com.docker.compose.service=agent-{agent_id}",
                                "--format", "{{.Names}}")
    names = r.stdout.split()
    if not names:   # an app runner that renames services: the agent's container is still named after its app id
        r = await asyncio.to_thread(docker, "ps", "--filter", f"name=agent-{agent_id}", "--format", "{{.Names}}")
        names = [n for n in r.stdout.split() if "tinfoil" not in n]
    return names


async def needs_install(agent_id: str) -> bool:
    """True when no container of the agent runs, so nothing is starting that an install would restart (the Agent
    Service keeps its old error until the agent's Hermes answers, e.g. on a second Try again)."""
    try:
        return not await private_agent_containers(agent_id)
    except (OSError, subprocess.SubprocessError, RuntimeError):
        return False


async def private_agent_target(agent_id: str) -> tuple[str, str]:
    """(origin, key) of the private agent's own Hermes API: its container on the runtime network, and the API key
    the Agent Service wrote for it (agents/<id>/runtime.key, also its home/.env API_SERVER_KEY)."""
    names = await private_agent_containers(agent_id)
    if not names:
        raise RuntimeError("not running")
    r = await asyncio.to_thread(docker, "inspect", names[0], "--format",
                                "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}")
    ips = r.stdout.split()
    key = (AGENTS_DIR / agent_id / "runtime.key").read_text().strip()
    if not ips or not key:
        raise RuntimeError("no address")
    return f"http://{ips[0]}:8642", key


async def apply_private_agent(session: aiohttp.ClientSession, agent_id: str, limit: float) -> str | None:
    """Ask the guest's agent runtime to install (or restart) the private agent now; None when it did, else its error
    code. The runtime answers when the install is done (pulling Tinfoil's proxy image can take minutes)."""
    try:
        token = AGENT_RUNTIME_TOKEN_FILE.read_text().strip()
    except OSError:
        token = ""
    if not token:
        return "runtime_unavailable"
    try:
        async with session.post(f"{AGENT_RUNTIME_URL}/agents/{agent_id}/apply", json={},
                                headers={"Authorization": f"Bearer {token}"},
                                timeout=aiohttp.ClientTimeout(total=max(limit, 5.0))) as resp:
            if resp.status < 300:
                return None
            try:
                answer = await resp.json(content_type=None)
            except ValueError:
                answer = None
    except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
        return "runtime_unreachable"
    code = answer.get("error") if isinstance(answer, dict) else None
    return str(code)[:80] if isinstance(code, str) and re.fullmatch(r"[a-z0-9_.:-]{1,80}", code, re.I) \
        else f"runtime_http_{resp.status}"


async def wait_private_agent(agent_id: str, limit: float = PRIVATE_AGENT_START_S) -> tuple[str, str] | str:
    """Wait until the Agent Service says the private agent runs and its Hermes answers; the target, or why not.
    An agent whose install or start failed (status `error`, and no container of it runs) is installed again every
    PRIVATE_AGENT_RETRY_S (try-wizard#254); one whose container runs but doesn't answer yet is left to start."""
    end, why = time.monotonic() + limit, "starting"
    next_apply, applied, failed = time.monotonic(), False, None
    async with aiohttp.ClientSession() as session:
        while True:
            try:
                status, answer = await shell("GET", f"/wizard/v1/agents/{agent_id}", timeout=15)
            except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
                status, answer = 0, None
            agent = answer.get("agent") if status == 200 and isinstance(answer, dict) else None
            if status == 404:
                return "it is gone"
            if isinstance(agent, dict):
                # After setup's own install worked, the Agent Service still shows its old error until the agent's
                # Hermes answers: the agent is starting, not failed.
                # A failed install of its own says the runtime's reason, not the Agent Service's first one.
                if agent.get("status") != "error" or not (applied or failed):
                    why = str(agent.get("status_detail") or agent.get("status") or "starting")[:120]
                if agent.get("status") == "running":
                    try:
                        origin, key = await private_agent_target(agent_id)
                        async with session.get(f"{origin}/health", headers={"Authorization": f"Bearer {key}"},
                                               timeout=aiohttp.ClientTimeout(total=3)) as resp:
                            if resp.status == 200:
                                return origin, key
                    except (aiohttp.ClientError, asyncio.TimeoutError, RuntimeError, OSError,
                            subprocess.SubprocessError):
                        pass
                elif agent.get("status") == "error" and agent.get("status_detail") != "not_responding" \
                        and not applied and time.monotonic() < end and time.monotonic() >= next_apply \
                        and AGENT_RUNTIME_TOKEN_FILE.is_file():   # without it only the Agent Service starts agents
                    if not await needs_install(agent_id):
                        # Its container runs (an earlier install worked): it is starting, not failed.
                        applied, why = True, "starting"
                        continue
                    failed = await apply_private_agent(session, agent_id, end - time.monotonic())
                    next_apply = time.monotonic() + PRIVATE_AGENT_RETRY_S
                    if failed:
                        why = failed
                        print(f"setup: installing the private agent {agent_id} again failed: {failed}", flush=True)
                    else:
                        applied, why = True, "starting"
                    continue
            if time.monotonic() >= end:
                return why
            await asyncio.sleep(2)


# ── brain: ChatGPT (Codex device login, inside the Hermes container) ─────


def _codex_current(attempt: str) -> bool:
    return _codex.get("attempt") == attempt and _codex.get("status") not in ("idle", "cancelling")


def _codex_worker(attempt: str) -> None:
    proc = None
    try:
        container = engine()
        with _codex_lock:
            if not _codex_current(attempt):
                return
            proc = subprocess.Popen(["docker", "exec", "-i", "-u", "hermes", container,
                                     "/opt/hermes/.venv/bin/python", "-c", _CODEX_RUN, "codex", attempt, BRAIN_SCRIPT],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, text=True)
            _codex.update(proc=proc, container=container)
        for line in proc.stdout:  # type: ignore[union-attr]
            if not line.startswith("{"):
                continue
            msg = json.loads(line)
            with _codex_lock:
                if not _codex_current(attempt):
                    return
                if msg.get("error"):
                    raise RuntimeError("ChatGPT sign-in failed. Try again.")
                if msg.get("status") == "waiting":
                    _codex.update(status="waiting", userCode=msg["userCode"], url=CODEX_DEVICE_URL,
                                  openedOnMac=False)
                elif msg.get("status") == "signed-in":
                    save_state(brain=msg["brain"], verified=False)
                    _codex.update(status="signed-in", brain=msg["brain"])
        proc.wait()
        with _codex_lock:
            if _codex_current(attempt) and _codex.get("status") != "signed-in":
                raise RuntimeError("ChatGPT sign-in stopped. Try again.")
    except Exception:
        with _codex_lock:
            if _codex_current(attempt):
                _codex.update(status="error", error="ChatGPT sign-in failed. Try again.")
    finally:
        if proc:
            # Normal completion is reaped here; cancellation reaps after its remote
            # handshake. Never kill only docker exec and leave stock auth orphaned.
            try:
                proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
            if proc.stdout:
                proc.stdout.close()


async def _cancel_codex(attempt: str) -> None:
    """Caller owns lifecycle lock. Fail closed if remote termination isn't proven."""
    with _codex_lock:
        if _codex.get("attempt") != attempt or _codex.get("status") == "idle":
            return
        _codex["status"] = "cancelling"
        container, proc = _codex.get("container"), _codex.get("proc")
    if container:
        result = await asyncio.to_thread(docker, "exec", "-u", "hermes", container,
                                         "/opt/hermes/.venv/bin/python", "-c", _CODEX_CANCEL, attempt, timeout=10)
        if result.returncode != 0:
            raise RuntimeError("Could not stop the previous sign-in. Retry cancellation before starting again.")
    if proc:
        try:
            await asyncio.to_thread(proc.wait, timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()  # remote auth has already been proven stopped above
            await asyncio.to_thread(proc.wait, timeout=2)
    with _codex_lock:
        _codex.clear()
        _codex.update(status="idle", attempt=attempt)


def voice_status() -> dict[str, Any]:
    """Read only bounded public progress, never arbitrary producer fields/logs."""
    try:
        fd = os.open(VOICE_PATH, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError("not a regular file")
            raw = stream.read(65537)
        if len(raw) > 65536:
            raise ValueError("status too large")
        value = json.loads(raw)
        if not isinstance(value, dict):
            raise ValueError("invalid status")
    except FileNotFoundError:
        return {"state": "preparing", "stage": "Waiting for local voice preparation", "downloaded": 0, "total": 0}
    except (OSError, ValueError):
        return {"state": "error", "stage": "Local voice status unavailable", "downloaded": 0, "total": 0}
    state = value.get("state")
    if state == "downloading":  # older image's producer
        state = "preparing"
    if state not in ("preparing", "ready", "retrying", "error"):
        state = "error"
    # Stage labels are allowlisted summaries: producer detail may contain signed
    # download URLs or exception text and must not cross the public boundary.
    detail = str(value.get("stage") or value.get("detail") or "").lower()[:1024]
    stage = {"preparing": "Preparing local voice", "ready": "Local voice ready",
             "retrying": "Local voice will retry", "error": "Local voice needs attention"}[state]
    if state == "preparing":
        for token, label in (("wheel", "Installing voice dependencies"), ("download", "Downloading voice model"),
                             ("loading", "Loading voice model"), ("install", "Installing local voice"),
                             ("starting", "Starting voice engine")):
            if token in detail:
                stage = label
                break
    def byte_count(key: str) -> int:
        n = value.get(key, 0)
        return n if type(n) is int and 0 <= n <= 2**53 else 0
    return {"state": state, "stage": stage, "downloaded": byte_count("downloaded"), "total": byte_count("total")}


async def get_voice_status(_: web.Request) -> web.Response:
    return web.json_response(await asyncio.to_thread(voice_status), headers={"Cache-Control": "no-store"})


async def post_voice_retry(_: web.Request) -> web.Response:
    global _voice_retry_at
    # A single command in flight plus a short admission window; systemd itself
    # coalesces starts while the unit is running. It remains the sole JSON writer.
    if _voice_retry_lock.locked() or time.monotonic() - _voice_retry_at < 5:
        return web.json_response({"accepted": True, "alreadyRequested": True}, status=202)
    async with _voice_retry_lock:
        _voice_retry_at = time.monotonic()
        try:
            result = await asyncio.to_thread(subprocess.run,
                ["sudo", "-n", "systemctl", "--no-block", "start", "wizard-voice"],
                capture_output=True, text=True, timeout=5)
            if result.returncode != 0:
                raise RuntimeError("start rejected")
        except (OSError, RuntimeError, subprocess.SubprocessError):
            _voice_retry_at = -float("inf")
            return json_error("Could not request local voice preparation. Try again.", 503)
    return web.json_response({"accepted": True}, status=202)


@web.middleware
async def same_origin_mutations(request: web.Request, handler):
    if request.method not in ("GET", "HEAD", "OPTIONS"):
        origin = request.headers.get("Origin")
        # Over the tailnet (try-wizard#342) Serve ends https and passes plain http on: the page's own origin is https.
        own = {f"{request.scheme}://{request.host}"} | ({f"https://{request.host}"} if via_serve(request) else set())
        if ((origin is not None and origin not in own)
                or request.headers.get("Sec-Fetch-Site") == "cross-site"):
            return json_error("Cross-origin mutations are not allowed.", 403)
    return await handler(request)


@web.middleware
async def json_api_errors(request: web.Request, handler):
    """Never answer an /api/ call with aiohttp's plain-text 500: the page would show "Request failed (500)"."""
    try:
        return await handler(request)
    except web.HTTPException:
        raise
    except Exception as error:
        if not request.path.startswith("/api/"):
            raise
        log_failure(f"{request.method} {request.path}")
        return json_error(storage_problem(error) or "Something went wrong on your Wizard. Try again.", 500)


# ── one onboarding on two devices (try-wizard#342) ─────────────────────────
# Mac setup is this Wizard's one onboarding, and its state is here (setup.json): name, brain, the step the owner is
# on, done. The owner's phone gets the same page on the Wizard's own private address: while setup isn't done this
# server publishes itself on the shell's Tailscale Serve port at SETUP_PATH (the same way `wam links` publishes the
# Store's paths; Serve strips the path before it reaches here), and Wizard UX on the phone opens it instead of a
# Welcome of its own. Either device moves the step on (POST /api/step) and the other follows by polling /api/state.
# Over Serve only the owner's own tailnet login gets in, and only the onboarding itself (SERVE_ROUTES), never the
# Mac-only parts (packing for Bring, the Importer, the Hermes import, backups). Once setup is done the route stays,
# but answers only where to go (GET / redirects into the Wizard, GET /api/state says done and the first chat), so a
# phone that is on this page, reopens it later or pairs after setup always lands in the Wizard, never on a dead page.
SERVE_ROUTES = (("GET", "/"), ("GET", "/healthz"), ("GET", "/api/state"), ("POST", "/api/step"), ("POST", "/api/draft"),
                ("GET", "/api/bring"), ("POST", "/api/bring/done"),
                ("POST", "/api/name"), ("POST", "/api/portrait"), ("GET", "/api/portrait"), ("POST", "/api/brain"),
                ("POST", "/api/brain/private"), ("POST", "/api/brain/chatgpt/start"), ("GET", "/api/brain/chatgpt"),
                ("POST", "/api/brain/chatgpt/open"), ("POST", "/api/brain/chatgpt/cancel"),
                ("POST", "/api/brain/claude/start"), ("POST", "/api/brain/claude/open"), ("POST", "/api/brain/claude"),
                ("POST", "/api/verify"), ("POST", "/api/finish"), ("GET", "/api/phone"), ("GET", "/api/voice/status"),
                ("POST", "/api/private-first"))
SERVE_DONE_ROUTES = (("GET", "/"), ("GET", "/healthz"), ("GET", "/api/state"))
# How often the page is (re)published while setup runs: soon after the Wizard's address is up, so the phone that scans
# the code already finds it (a phone that came before it would start its own Welcome). The phone step also kicks it.
SERVE_ROUTE_EVERY_S = float(os.environ.get("WIZARD_SETUP_ROUTE_EVERY_S", "5"))
# Typed answers shown live on the other device (try-wizard#342, Miguel 8 Dec: "typing on one shows on the other").
# Only plain answers (the name, which brain card is open, the first message), never a key, code or token; kept in
# memory only.
DRAFT_FIELDS = {"name": 40, "brain": 16, "message": 2000}
_draft: dict[str, Any] = {}
_finish_locks: dict[str, Any] = {}
_owner: dict[str, Any] = {"login": None, "at": -float("inf")}
_LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1", "[::1]"}


def via_serve(request: web.Request) -> bool:
    """True for a request that came over the tailnet (Tailscale Serve), not from the Mac's own window.

    The Mac reaches this server on its loopback bridge (127.0.0.1:48030, no proxy headers). Serve always adds
    X-Forwarded-For and keeps the tailnet Host; it also adds Tailscale-User-Login for a tailnet user."""
    host = urlsplit("//" + (request.host or "")).hostname or ""
    return bool(request.headers.get("X-Forwarded-For") or request.headers.get("Tailscale-User-Login")
                or host.lower() not in _LOOPBACK_HOSTS)


def owner_login() -> str | None:
    """The tailnet login this Wizard's own Tailscale is signed in as (the owner), cached for 30 s."""
    now = time.monotonic()
    if now - _owner["at"] < 30:
        return _owner["login"]
    login = None
    st = _box_tailscale_json("status")
    if st and st.get("BackendState") == "Running":
        uid = (st.get("Self") or {}).get("UserID")
        user = (st.get("User") or {}).get(str(uid)) if uid is not None else None
        login = str((user or {}).get("LoginName") or "").strip().lower() or None
    _owner.update(login=login, at=now)
    return login


def done_target(state: dict[str, Any], request: web.Request | None = None) -> str:
    """Where a device lands once setup is done: its first chat (or the private agent's Chats). The Mac opens the
    Wizard on its own window address; the phone stays on the Wizard's private address it came in on."""
    base = UX_PATH if request is not None and via_serve(request) else f"{PUBLIC_UX_ORIGIN}{UX_PATH}"
    private = private_brain(state)
    if private:
        return f"{base}?agent={private['agent']}"
    session_id = state.get("firstSessionId")
    return f"{base}?session={session_id}" if session_id else base


def finish_lock(app: web.Application | None) -> asyncio.Lock:
    """One Finish at a time, per app (a module-level lock would bind to the first event loop that used it)."""
    lock = app.get("finish_lock") if app is not None else None
    if lock is None:   # an app built without its startup hook (tests): one lock per running loop
        loop = asyncio.get_running_loop()
        if _finish_locks.get("loop") is not loop:
            _finish_locks.update(loop=loop, lock=asyncio.Lock())
        lock = _finish_locks["lock"]
    return lock


def note_phone(request: web.Request) -> None:
    """The owner's phone opened this page over the tailnet: that is the phone step done (the Mac moves on by itself)."""
    if via_serve(request) and not load_state().get("phoneSeenAt"):
        save_state(phoneSeenAt=time.time())


@web.middleware
async def serve_owner_only(request: web.Request, handler):
    """Over the tailnet: the onboarding only, for the owner only; once setup is done, only where to go."""
    if not via_serve(request):
        return await handler(request)
    done = bool(load_state().get("done"))
    allowed = SERVE_DONE_ROUTES if done else SERVE_ROUTES
    if (request.method, request.path) not in allowed and (done or not request.path.startswith("/static/")):
        return json_error("Not found.", 404)
    who = str(request.headers.get("Tailscale-User-Login") or "").strip().lower()
    owner = await asyncio.to_thread(owner_login)
    if not who or not owner or who != owner:
        return json_error("Only this Wizard's owner can open its setup.", 403)
    if not done and (request.path.startswith("/api/") or request.path == "/"):
        note_phone(request)
    return await handler(request)


async def post_step(request: web.Request) -> web.Response:
    """The step this device just showed, so the other device follows (try-wizard#342). `by` names the page."""
    try:
        body = await request.json()
    except ValueError:
        body = None
    step = str(body.get("step")) if isinstance(body, dict) else ""
    by = str(body.get("by") or "")[:40] if isinstance(body, dict) else ""
    if step not in SETUP_STEPS:
        return json_error("Unknown step.")
    if not load_state().get("done"):
        save_state(step=step, stepBy=by, stepAt=time.time())
    return web.json_response(public_state())


async def post_draft(request: web.Request) -> web.Response:
    """What the owner is typing or choosing on one device, so the other shows it as it happens (try-wizard#342)."""
    try:
        body = await request.json()
    except ValueError:
        body = None
    if not isinstance(body, dict) or load_state().get("done"):
        return json_error("Nothing to share.")
    by = str(body.get("by") or "")[:40]
    for field, limit in DRAFT_FIELDS.items():
        if field in body:
            bad = r"[\x00-\x09\x0b-\x1f\x7f<>]" if field == "message" else r"[\x00-\x1f\x7f<>]"
            value = re.sub(bad, " ", str(body.get(field) or ""))[:limit]
            _draft[field] = {"value": value, "by": by, "at": time.time()}
    return web.json_response({"draft": draft_view()})


def draft_view() -> dict[str, Any]:
    return {k: dict(v) for k, v in _draft.items() if k in DRAFT_FIELDS and isinstance(v, dict)}


_route_kick: dict[str, Any] = {"at": 0.0, "task": None}


# Mac setup has no phone step any more (Miguel, 8 Dec 2026): the phone comes after setup, from the chat's "Get Wizard on
# your phone" banner, so this page is no longer published on the private address for a phone to follow (try-wizard#342
# two-device setup). WIZARD_SETUP_SERVE_ROUTE=1 brings it back; a route left by an older version is taken off.
SERVE_SETUP_ROUTE = os.environ.get("WIZARD_SETUP_SERVE_ROUTE", "0") == "1"


def kick_setup_route() -> None:
    """Publish the page now (at most every few seconds): the phone step is showing, a phone is about to come."""
    if not SERVE_SETUP_ROUTE or load_state().get("done"):
        return
    now = time.monotonic()
    task = _route_kick.get("task")
    if (task is not None and not task.done()) or now - _route_kick["at"] < 3:
        return
    _route_kick["at"] = now
    try:
        _route_kick["task"] = asyncio.get_running_loop().create_task(asyncio.to_thread(serve_setup_route, True))
    except RuntimeError:
        pass


def serve_setup_route(on: bool) -> bool | None:
    """Publish (on) or take off this page at SETUP_PATH on the shell's Serve port. None: no Serve to use here."""
    st = _box_tailscale_json("status")
    if not st or st.get("BackendState") != "Running":
        return None
    host = str((st.get("Self") or {}).get("DNSName") or "").rstrip(".")
    port = _shell_port()
    serve = _box_tailscale_json("serve", "status")
    if not host or not _served_origin(serve, host, port):
        return None   # the shell isn't on the tailnet yet (`wam links`): nothing to sit next to
    handlers = (((serve or {}).get("Web") or {}).get(f"{host}:{port}") or {}).get("Handlers") or {}
    mine = [p for p in handlers if p.rstrip("/") == SETUP_PATH] if isinstance(handlers, dict) else []
    if on and not mine:
        p = _run_quiet(_as_root([TAILSCALE, "serve", "--bg", f"--https={port}", f"--set-path={SETUP_PATH}",
                                 f"http://127.0.0.1:{PORT}"]), 60)
        return bool(p is not None and p.returncode == 0)
    if not on and mine:
        p = _run_quiet(_as_root([TAILSCALE, "serve", f"--https={port}", f"--set-path={SETUP_PATH}", "off"]), 60)
        return bool(p is not None and p.returncode == 0)
    return on


async def settle_done_setup() -> bool:
    """After setup: for a Wizard whose Mac setup finished before this version, the name the Agent Service never got on
    today's boxes (a phone paired now would ask Name your Wizard). Once; a name changed since in Wizard is kept.
    False: the Service didn't answer, try later. The page stays on the private address (it only says where to go).

    The Agent Service's first run is never marked seen here (that removed the private AI offer, #346/#352): Wizard UX
    still offers private AI over the first chat, and a device paired later skips its own Welcome because the Wizard
    already has that chat (wizard-ux welcome.js, #342)."""
    state = load_state()
    if not state.get("name") or state.get("nameSynced"):
        return True
    try:
        status, current = await shell("GET", "/wizard/v1/settings", timeout=10)
        if status != 200 or not isinstance(current, dict):
            return False
        settings: Any = current.get("settings")
        agent: Any = settings.get("agent") if isinstance(settings, dict) else None
        now = str(agent.get("name") or "").strip() if isinstance(agent, dict) else ""
        if not now or now.lower() == "wizard":
            await apply_shell_name(state["name"])
        save_state(nameSynced=True)
        return True
    except Exception:
        log_failure("Giving the Agent Service the Wizard's name")
        return False


async def keep_setup_route(_: web.Application) -> None:
    """While setup runs, keep the page on the private address (Tailscale may be signed in at any step); then give the
    Agent Service the name. Without SERVE_SETUP_ROUTE only the name, and an older version's route is taken off once."""
    unpublished = SERVE_SETUP_ROUTE
    while True:
        await asyncio.sleep(SERVE_ROUTE_EVERY_S)
        try:
            state = load_state()
            done = bool(state.get("done"))
            if not unpublished:
                unpublished = await asyncio.to_thread(serve_setup_route, False) is not False
            if done and await settle_done_setup():
                return
            if done or not SERVE_SETUP_ROUTE:
                continue
            await asyncio.to_thread(serve_setup_route, True)
        except asyncio.CancelledError:
            raise
        except Exception:
            log_failure("Publishing the setup page on the private address")


async def start_route_keeper(app: web.Application) -> None:
    app["finish_lock"] = asyncio.Lock()
    app["route_keeper"] = asyncio.create_task(keep_setup_route(app))


async def stop_route_keeper(app: web.Application) -> None:
    task = app.get("route_keeper")
    if task:
        task.cancel()


# ── HTTP ───────────────────────────────────────────────────────────────────


def json_error(message: str, status: int = 400) -> web.Response:
    return web.json_response({"error": message}, status=status)


def log_failure(what: str) -> None:
    """The traceback goes to the journal (and the Mac's console.log); the page only gets a plain reason."""
    print(f"{what} failed:\n{traceback.format_exc()}", flush=True)


def storage_problem(error: BaseException) -> str | None:
    """A plain-words reason for a disk problem, or None when the error is something else."""
    if not isinstance(error, OSError):
        return None
    if error.errno in (errno.ENOSPC, errno.EDQUOT):
        return "Your Wizard's disk is full, so it could not save this. Free up space, then try again."
    if error.errno in (errno.EACCES, errno.EPERM, errno.EROFS):
        return ("Your Wizard is not allowed to save its setup on its disk (permission denied). "
                "Restart WizardOS and try again.")
    return "Your Wizard could not save this to its disk. Try again."


async def index(request: web.Request) -> web.StreamResponse:
    state = load_state()
    if state.get("done") and via_serve(request):
        raise web.HTTPFound(done_target(state, request))   # the phone, after setup (try-wizard#342)
    if state.get("done") and request.query.get("setup") != "1":
        session_id = state.get("firstSessionId")
        target = f"{PUBLIC_UX_ORIGIN}{UX_PATH}"
        private = private_brain(state)
        if private:
            # The private agent is this Wizard's brain (try-wizard#227); the main agent has none, so the window
            # opens the private agent's own Chats, where its first chat is.
            target += f"?agent={private['agent']}"
        elif session_id and not state.get("firstSessionOpened"):
            save_state(firstSessionOpened=True)
            target += f"?session={session_id}"
        raise web.HTTPFound(target)
    return web.FileResponse(STATIC / "index.html", headers={"Cache-Control": "no-store"})


async def healthz(_: web.Request) -> web.Response:
    return web.Response(text="ok", headers={"Access-Control-Allow-Origin": "*"})


async def get_state(request: web.Request) -> web.Response:
    state = load_state()
    # The device asking: the phone (over the tailnet) or the Mac; when setup is done, where this device lands (#342).
    extra = {"viaPhone": via_serve(request), "target": done_target(state, request) if state.get("done") else None}
    if state.get("done") and via_serve(request):
        # After setup the private address only says where to go: the first chat (try-wizard#342).
        return web.json_response({"setup": SETUP_KIND, "done": True, "firstSessionId": state.get("firstSessionId"), **extra})
    extra["draft"] = draft_view()
    return web.json_response({**public_state(), **extra, "privateFirst": await private_first(),
                              "bringOffered": await bring_offered()})


async def post_private_first(request: web.Request) -> web.Response:
    """The Mac asked for private first (`?private_first=1`, sent by Mac apps before #171). Only before setup ends,
    and never against WIZARD_PRIVATE_FIRST=0; whether it runs still needs an Agent Service with the route."""
    try:
        body = await request.json()
    except ValueError:
        body = None
    state = load_state()
    if isinstance(body, dict) and body.get("ask") is True and not state.get("done") and private_first_forced() is not False:
        save_state(privateFirst=True)
    return web.json_response({**public_state(), "privateFirst": await private_first(),
                              "bringOffered": await bring_offered()})


async def post_brain_private(request: web.Request) -> web.Response:
    """Tinfoil at the brain step (try-wizard#227: offered on every box unless WIZARD_PRIVATE_FIRST=0).

    The owner pastes a Tinfoil API key here on every box. Without the Agent Service's private-first route (the
    0.4.0 disk) setup makes the private agent itself (connect_private_agent). With it (try-wizard#303), choosing it is
    the ask: setup switches the box's private-first switch on and gives the key to the Tinfoil app, whose hand-off has
    the Agent Service make the private agent the box's default; setup waits until the Agent Service names it. The
    wake-up check that follows is the owner's first chat on that agent (first_chat_via_service), so setup is done only
    once the private agent has answered."""
    try:
        body = await request.json()
    except ValueError:
        body = None
    if private_first_forced() is False:
        return json_error("Tinfoil isn't offered on this Wizard. Pick another brain.", 409)
    with _codex_lock:
        if _codex.get("status") != "idle":
            return json_error("Cancel ChatGPT sign-in before changing brains.", 409)
    if load_state().get("done"):
        return json_error("Setup is already finished.", 409)
    pf = await private_first()
    if not pf["supported"]:
        return await connect_private_agent(body)
    key = str(body.get("key", "") if isinstance(body, dict) else "").strip()
    if not key:
        return json_error("Paste your Tinfoil API key. You make one at dash.tinfoil.sh, under API Keys.")
    if not TINFOIL_KEY_SHAPE.fullmatch(key):
        return json_error("That key doesn't look right. Paste the whole Tinfoil API key.")
    if not pf["on"]:
        save_state(privateFirst=True)
        pf = await private_first()
    if not pf["on"]:
        return json_error("Private first isn't available on this Wizard yet. Pick another brain.", 409)
    try:
        await switch_private_first_on()
    except Exception:
        log_failure("Switching private first on")
        return json_error("Your Wizard could not switch private first on. Try again.", 502)
    if not await wait_until_private_first_reads_on():
        print("setup: the Agent Service did not read private first on yet; connecting Tinfoil anyway", flush=True)
    refused, unhanded = await tinfoil_connect(key)
    if refused is not None:
        return refused
    agent = await wait_private_first_agent(HANDOFF_GRACE_S if unhanded else PRIVATE_AGENT_CREATE_S)
    if not agent:
        if unhanded:
            again = "" if re.search(r"try again", unhanded, re.IGNORECASE) else " Press Connect to try again."
            return json_error(f"{unhanded}{again}", 502)
        return json_error("Your Wizard is still making its private agent. Press Connect again in a minute.", 503)
    save_state(privateFirst=True, verified=False, brain={
        "kind": "private", "provider": "tinfoil", "model": TINFOIL_MODEL, "agent": agent,
        "label": "Tinfoil (private)", "via": VIA_PRIVATE_FIRST})
    return web.json_response({**public_state(), "privateFirst": await private_first(),
                              "bringOffered": await bring_offered()})


async def post_name(request: web.Request) -> web.Response:
    try:
        body = await request.json()
    except ValueError:
        body = None
    if not isinstance(body, dict):
        return json_error("That name did not arrive. Tap Continue to try again.")
    name = " ".join(str(body.get("name", "")).split())[:40]
    if not name:
        return json_error("Give your Wizard a name.")
    try:
        save_state(name=name)
    except OSError as error:
        log_failure("Saving the name")
        status = 507 if error.errno in (errno.ENOSPC, errno.EDQUOT) else 500
        return json_error(storage_problem(error) or "Your Wizard could not save the name. Try again.", status)
    try:  # best effort like SOUL.md below: the name is saved, finish applies the shell settings again
        await apply_shell_name(name)
    except Exception:
        log_failure("Writing the shell settings")
        try:
            save_state(shellSettingsPending=True)
        except OSError:
            log_failure("Marking the shell settings pending")
    else:
        if load_state().get("shellSettingsPending"):
            try:
                save_state(shellSettingsPending=False)
            except OSError:
                log_failure("Clearing the shell settings mark")
    try:
        await asyncio.to_thread(brain_exec, "soul", {"name": name})
    except Exception as error:  # Hermes still starting: the name is saved; SOUL.md is written again at finish
        save_state(soulPending=True)
        print(f"SOUL.md not written yet: {error}", flush=True)
    return web.json_response(public_state())


async def post_portrait(request: web.Request) -> web.Response:
    data = await request.read()
    if not data:
        PORTRAIT_PATH.unlink(missing_ok=True)
        return web.json_response(public_state())
    if len(data) > 6 * 1024 * 1024:
        return json_error("Pick an image under 6 MB.")
    if not (data[:3] == b"\xff\xd8\xff" or data[:8] == b"\x89PNG\r\n\x1a\n" or data[8:12] == b"WEBP"
            or data[:6] in (b"GIF87a", b"GIF89a")):
        return json_error("Use a PNG, JPEG, WebP, or GIF image.")
    PORTRAIT_PATH.write_bytes(data)
    return web.json_response(public_state())


async def get_portrait(_: web.Request) -> web.StreamResponse:
    if not PORTRAIT_PATH.exists():
        raise web.HTTPNotFound()
    return web.FileResponse(PORTRAIT_PATH, headers={"Cache-Control": "no-store"})


FREE_GONE = ("Start free is no longer part of setup. Sign in with Claude or ChatGPT, or use a Claude (Anthropic) "
             "or OpenRouter key.")


async def post_brain(request: web.Request) -> web.Response:
    async with _codex_lifecycle:
        with _codex_lock:
            if _codex.get("status") != "idle":
                return json_error("Cancel ChatGPT sign-in before changing brains.", 409)
        return await _post_brain(request)


async def _post_brain(request: web.Request) -> web.Response:
    refused = await refuse_if_private_first()
    if refused:
        return refused
    body = await request.json()
    kind = body.get("kind")
    if kind == "free":
        return json_error(FREE_GONE)
    try:
        if kind == "apikey":
            brain = await asyncio.to_thread(brain_exec, "apikey",
                                            {"provider": str(body.get("provider", "")), "key": str(body.get("key", ""))})
        else:
            return json_error("Unknown brain.")
    except Exception as error:
        return json_error(str(error) or "Could not connect that brain.")
    save_state(brain=brain, verified=False)
    await restart_hermes()
    return web.json_response(public_state())


async def post_codex_start(request: web.Request) -> web.Response:
    body = await request.json()
    attempt = body.get("attempt")
    # `open: false`: the Mac app opens the device page in its own sign-in window, so the browser isn't opened too.
    open_browser = body.get("open") is not False
    if not isinstance(attempt, str) or not re.fullmatch(r"[0-9a-f]{32}", attempt):
        return json_error("A valid sign-in attempt ID is required.")
    refused = await refuse_if_private_first()
    if refused:
        return refused
    async with _codex_lifecycle:
        with _codex_lock:
            if _codex.get("attempt") == attempt:
                if _codex.get("status") == "idle":
                    return json_error("This sign-in attempt was cancelled. Start a new attempt.", 409)
                return web.json_response({"status": _codex["status"], "attempt": attempt})
            if _codex.get("status") != "idle":
                return json_error("Cancel the previous sign-in before starting another.", 409)
            _codex.clear()
            _codex.update(status="starting", attempt=attempt)
            if not open_browser:
                _codex["openRequested"] = True
            threading.Thread(target=_codex_worker, args=(attempt,), daemon=True).start()
        return web.json_response({"status": "starting", "attempt": attempt})


async def get_codex(request: web.Request) -> web.Response:
    attempt = request.query.get("attempt")
    async with _codex_lifecycle:
        with _codex_lock:
            if not attempt or _codex.get("attempt") != attempt:
                return json_error("This sign-in attempt is no longer current.", 409)
            status = _codex.get("status")
            # Asked from the phone (try-wizard#342): the page there shows the code and link, nothing opens on the Mac.
            needs_open = status == "waiting" and not _codex.get("openRequested") and not via_serve(request)
            if needs_open:
                _codex["openRequested"] = True
            needs_restart = status == "signed-in" and not _codex.get("restarted")
        if needs_open:
            opened = await asyncio.to_thread(open_on_mac, CODEX_DEVICE_URL)
            with _codex_lock:
                _codex["openedOnMac"] = opened
        if needs_restart:
            try:
                await restart_hermes()
            except Exception:
                return json_error("Signed in, but the brain could not restart. Try polling again.", 503)
            with _codex_lock:
                _codex["restarted"] = True
        with _codex_lock:
            view = {k: _codex[k] for k in ("status", "attempt", "userCode", "url", "openedOnMac", "brain", "error") if k in _codex}
        return web.json_response(view, headers={"Cache-Control": "no-store"})


async def post_codex_open(request: web.Request) -> web.Response:
    attempt = (await request.json()).get("attempt")
    async with _codex_lifecycle:
        with _codex_lock:
            if not attempt or _codex.get("attempt") != attempt or _codex.get("status") != "waiting":
                return json_error("This sign-in attempt is no longer waiting.", 409)
        # On the phone (try-wizard#342) the page shows the link to tap; opening it on the Mac would help nobody.
        opened = False if via_serve(request) else await asyncio.to_thread(open_on_mac, CODEX_DEVICE_URL)
        return web.json_response({"opened": opened, "attempt": attempt})


async def post_codex_cancel(request: web.Request) -> web.Response:
    attempt = (await request.json()).get("attempt")
    async with _codex_lifecycle:
        with _codex_lock:
            if not attempt or _codex.get("attempt") != attempt:
                return json_error("This sign-in attempt is no longer current.", 409)
        try:
            await _cancel_codex(attempt)
        except Exception:
            return json_error("Could not stop the previous sign-in. Try again.", 503)
        return web.json_response({"status": "idle", "attempt": attempt})


# ── brain: Claude (the Claude subscription sign-in of the wizard-claude app, try-wizard#251) ──
# Claude's sign-in has no device code: the owner signs in on claude.ai in the Mac's browser, Anthropic's page shows a
# code, and the owner pastes it here. Setup keeps the PKCE verifier in memory only; hermes_brain.py `claude` swaps the
# code for the credential inside the Hermes engine, so the credential never passes through this server or the page.


def _attempt_id(value: Any) -> str | None:
    return value if isinstance(value, str) and re.fullmatch(r"[0-9a-f]{32}", value) else None


def claude_sign_in_link(challenge: str, state: str) -> str:
    from urllib.parse import urlencode
    return CLAUDE_AUTHORIZE_URL + "?" + urlencode({
        "code": "true", "client_id": CLAUDE_CLIENT_ID, "response_type": "code", "redirect_uri": CLAUDE_REDIRECT_URI,
        "scope": CLAUDE_SCOPE, "code_challenge": challenge, "code_challenge_method": "S256", "state": state})


def claude_pasted(text: Any) -> tuple[str, str]:
    """(code, state) from what the owner pasted: Anthropic's `code#state`, or the whole callback address."""
    text = "".join(str(text or "").split())
    if "?" in text and "code=" in text:
        from urllib.parse import parse_qs
        query = parse_qs(urlsplit(text).query)
        return (query.get("code") or [""])[0], (query.get("state") or [""])[0]
    code, _, state = text.partition("#")
    return code, state


async def post_claude_start(request: web.Request) -> web.Response:
    body = await request.json()
    attempt = _attempt_id(body.get("attempt"))
    if not attempt:
        return json_error("A valid sign-in attempt ID is required.")
    refused = await refuse_if_private_first()
    if refused:
        return refused
    async with _codex_lifecycle:
        with _codex_lock:
            if _codex.get("status") != "idle":
                return json_error("Cancel ChatGPT sign-in before changing brains.", 409)
        verifier = base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=").decode()
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        state = secrets.token_urlsafe(32)
        url = claude_sign_in_link(challenge, state)
        _claude.clear()
        _claude.update(attempt=attempt, verifier=verifier, state=state, url=url)
    # `open: false`: the Mac app opens the sign-in in its own window and fills the code in (App/WizardSignIn.swift).
    # On the phone (try-wizard#342) the page shows the link to tap; opening it on the Mac would help nobody.
    opened = False if via_serve(request) or body.get("open") is False else await asyncio.to_thread(open_on_mac, url)
    return web.json_response({"status": "waiting", "attempt": attempt, "url": url, "openedOnMac": opened},
                             headers={"Cache-Control": "no-store"})


async def post_claude_open(request: web.Request) -> web.Response:
    attempt = _attempt_id((await request.json()).get("attempt"))
    if not attempt or _claude.get("attempt") != attempt:
        return json_error("This sign-in is no longer current. Sign in with Claude again.", 409)
    # On the phone (try-wizard#342) the page shows the link to tap; opening it on the Mac would help nobody.
    opened = False if via_serve(request) else await asyncio.to_thread(open_on_mac, _claude["url"])
    return web.json_response({"opened": opened, "attempt": attempt})


async def post_claude(request: web.Request) -> web.Response:
    """The owner pasted Claude's code: finish the sign-in inside Hermes, then the wake-up check follows."""
    body = await request.json()
    attempt = _attempt_id(body.get("attempt"))
    refused = await refuse_if_private_first()
    if refused:
        return refused
    async with _codex_lifecycle:
        with _codex_lock:
            if _codex.get("status") != "idle":
                return json_error("Cancel ChatGPT sign-in before changing brains.", 409)
        if not attempt or _claude.get("attempt") != attempt:
            return json_error("This sign-in is no longer current. Sign in with Claude again.", 409)
        code, state = claude_pasted(body.get("code"))
        if not code:
            return json_error("Paste the code Claude showed you after you signed in.")
        if state and state != _claude["state"]:
            return json_error("That code is from another sign-in. Use the code from the page that just opened, "
                              "or sign in with Claude again.")
        try:
            brain = await asyncio.to_thread(brain_exec, "claude", {
                "code": code, "state": _claude["state"], "verifier": _claude["verifier"]})
        except Exception as error:
            return json_error(str(error) or "Claude sign-in failed. Sign in again.")
        _claude.clear()  # a code works once; the next try starts a new sign-in
        save_state(brain=brain, verified=False)
        await restart_hermes()
        return web.json_response(public_state())


async def post_claude_token(request: web.Request) -> web.Response:
    """A Claude sign-in the Mac app finished while WizardOS was still installing (try-wizard#341): the owner answered
    the brain step from the page the app carries, and the app hands the finished sign-in over once setup is up.
    Saved like `post_claude`, then the wake-up check follows."""
    try:
        body = await request.json()
    except ValueError:
        body = None
    token = str(body.get("token", "") if isinstance(body, dict) else "").strip()
    if not token:
        return json_error("Sign in with Claude again.")
    refused = await refuse_if_private_first()
    if refused:
        return refused
    if load_state().get("done"):
        return json_error("Setup is already finished.", 409)
    async with _codex_lifecycle:
        with _codex_lock:
            if _codex.get("status") != "idle":
                return json_error("Cancel ChatGPT sign-in before changing brains.", 409)
        try:
            brain = await asyncio.to_thread(brain_exec, "claudetoken", {"token": token})
        except Exception as error:
            return json_error(str(error) or "Claude sign-in failed. Sign in again.")
        _claude.clear()
        save_state(brain=brain, verified=False)
        await restart_hermes()
        return web.json_response(public_state())


def _session_id(payload: Any) -> str | None:
    if isinstance(payload, dict):
        inner = payload.get("session")
        if isinstance(inner, dict) and inner.get("id"):
            return str(inner["id"])
        if payload.get("id"):
            return str(payload["id"])
    return None


def _reply_text(payload: Any) -> str:
    if isinstance(payload, dict):
        message = payload.get("message")
        if isinstance(message, dict):
            content = message.get("content")
            if isinstance(content, str):
                return content
    return ""


def _turn_failed(payload: Any) -> bool:
    """Hermes answers a turn the provider refused with HTTP 200 and its error as the message text (try-wizard#218).
    Newer engines mark it `status: failed`; older ones (v2026.9.24) only show it as a turn that used no tokens and
    whose text is Hermes's own error wording (a real reply from a provider that reports no usage still counts)."""
    if not isinstance(payload, dict):
        return True
    if payload.get("status") in ("failed", "cancelled"):
        return True
    usage = payload.get("usage")
    if "status" not in payload and isinstance(usage, dict):
        counts = [usage.get(k) for k in ("input_tokens", "output_tokens", "total_tokens")]
        if all(isinstance(c, (int, float)) for c in counts) and not any(counts):
            text = _reply_text(payload)
            return bool(re.search(r"Provider said:", text, re.IGNORECASE) or _REFUSED.search(text))
    return False


# A provider that refused the key or the sign-in. Hermes words it e.g. "Anthropic rejected your API key ...
# Provider said: HTTP 401: invalid x-api-key".
_REFUSED = re.compile(r"\b(?:HTTP\s*)?40[13]\b|invalid[ _-]?(?:x-)?api[ _-]?key|rejected your (?:api )?key|"
                      r"authenticat|unauthori[sz]ed|incorrect api key|no auth credentials|permission[ _]denied",
                      re.IGNORECASE)


def _provider_said(text: str) -> str:
    """The provider's own words from a Hermes error reply, short."""
    match = re.search(r"Provider said:\s*(.+)", text, re.IGNORECASE | re.DOTALL)
    said = " ".join((match.group(1) if match else text).split())
    return said[:200].rstrip(" .") if said else ""


def wake_up_failure(state: dict[str, Any], text: str, detail: Any = None) -> web.Response:
    """The wake-up check failed: say why in plain words; a refused key or sign-in sends the page back to the brain."""
    brain: dict[str, Any] = state.get("brain") if isinstance(state.get("brain"), dict) else {}  # type: ignore[assignment]
    said = _provider_said(text or (str(detail) if detail else ""))
    if said and _REFUSED.search(said):
        if brain.get("kind") == "apikey":
            provider = {"anthropic": "Anthropic", "openrouter": "OpenRouter"}.get(str(brain.get("provider")), "The provider")
            message = f"{provider} didn't accept that key ({said}). Paste the right key and press Connect."
        elif brain.get("kind") == "chatgpt":
            message = f"ChatGPT didn't accept the sign-in ({said}). Sign in with ChatGPT again."
        elif brain.get("kind") == "claude":
            message = f"Claude didn't accept the sign-in ({said}). Sign in with Claude again."
        elif brain.get("kind") == "private":
            message = f"Tinfoil didn't accept that key ({said}). Paste the right Tinfoil API key and press Connect."
        else:
            message = f"The brain refused the sign-in ({said}). Connect it again."
        return web.json_response({"error": message, "brainRejected": True, **public_state()}, status=502)
    name = str(state.get("name") or "Your Wizard")
    # The provider's own words stay out of the sentence: the page shows them under Details.
    return web.json_response({"error": f"{name} didn't answer. Try again, or choose another brain.",
                              "detail": said or "no reply", **public_state()}, status=502)


# ── A provider that won't answer for a while (try-wizard#307) ─────────────────
# Hermes retries a turn its provider turned away for now (a Claude or ChatGPT plan out of usage: HTTP 429, "Retrying
# API call in 600s"; an outage: "auto-recovery cycle") and its chat API shows nothing while it waits, so the wake-up
# check used to sit out its whole 180 s and say "no reply in time". Setup now reads the account's usage (Hermes's own
# reader, `hermes_brain.py usage`) as the wake-up starts, and watches the engine's log for Hermes's own failure lines,
# and stops waiting the moment either says why.
USAGE_BRAINS = ("claude", "chatgpt")
WATCH_EVERY_S = 1.5
_ENGINE_FAILED = re.compile(r"API call failed \(([^)]*)\)(.*)$")
_ENGINE_RECOVERY = re.compile(r"Provider unavailable[^\n]*auto-recovery cycle|auto-recovery cycle \d+/\d+",
                              re.IGNORECASE)
_LIMIT_WORDS = re.compile(r"\bHTTP\s*429\b|rate.?limit|usage.?limit|too many requests|quota|resource.?exhausted",
                          re.IGNORECASE)
_CREDIT_WORDS = re.compile(r"\bHTTP\s*402\b|credit balance|out of credits|insufficient.?(?:credits|funds|balance)|"
                           r"billing|payment required", re.IGNORECASE)


def limit_kind(said: str, error_type: str = "") -> str | None:
    """'usage' (a usage or rate limit) or 'credits' (out of paid credits) from the provider's words, else None."""
    if error_type == "RateLimitError" or _LIMIT_WORDS.search(said):
        return "usage"
    if _CREDIT_WORDS.search(said):
        return "credits"
    return None


def account_usage() -> dict[str, Any] | None:
    """The signed-in account's usage ({known, out, resetAt, ...}), or None when it can't be read."""
    try:
        return brain_exec("usage", timeout=40)
    except Exception:
        log_failure("Reading the account's usage")
        return None


def engine_trouble(since: float) -> dict[str, Any] | None:
    """Hermes's own word that its provider turned the turn away for now, from the engine's log since `since`:
    {kind: usage|credits|unreachable, said}. A refusal Hermes doesn't retry ("not retryable") ends the turn by itself."""
    try:
        r = docker("logs", "--since", f"{since:.3f}", engine(), timeout=15)
    except (OSError, subprocess.SubprocessError, RuntimeError):
        return None
    said = ""
    for line in (r.stdout + "\n" + r.stderr).splitlines():
        failed = _ENGINE_FAILED.search(line)
        if failed and "not retryable" not in failed.group(1):
            summary = re.search(r"summary=(.*)$", failed.group(2))
            said = (summary.group(1) if summary else failed.group(2)).strip()[:300]
            error_type = re.search(r"error_type=(\S+)", failed.group(2))
            kind = limit_kind(said, error_type.group(1) if error_type else "")
            if kind:
                return {"kind": kind, "said": said}
        elif _ENGINE_RECOVERY.search(line):
            error = re.search(r"\berror=(.*)$", line)
            return {"kind": "unreachable", "said": said or (error.group(1).strip()[:300] if error else "")}
    return None


async def provider_trouble(since: float) -> dict[str, Any]:
    """Waits until the provider is known to be out of usage or unreachable (never returns otherwise)."""
    brain = load_state().get("brain") or {}
    usage_read = (asyncio.ensure_future(asyncio.to_thread(account_usage))
                  if isinstance(brain, dict) and brain.get("kind") in USAGE_BRAINS else None)
    while True:
        if usage_read and usage_read.done():
            usage = usage_read.result()
            if isinstance(usage, dict) and usage.get("out"):
                return {"kind": "usage", "said": "", "usage": usage}
        seen = await asyncio.to_thread(engine_trouble, since)
        if seen:
            if seen["kind"] == "usage" and usage_read:
                # When the usage API says when it opens again, the owner gets that time.
                try:
                    seen["usage"] = await asyncio.wait_for(asyncio.shield(usage_read), 20)
                except asyncio.TimeoutError:
                    pass
            return seen
        await asyncio.sleep(WATCH_EVERY_S)


# Hermes keeps a turn it was told to retry running after setup stops waiting (closing the request doesn't end it: it
# retries in up to 10 minutes and holds one of the engine's 10 run slots). Every new sign-in or key restarts the engine
# anyway, which ends it; a wake-up asked again without one (Try again) restarts the engine first.
_stopped_turn = False


_BRAIN_WHO = {"claude": ("This Claude account", "Claude"), "chatgpt": ("This ChatGPT account", "ChatGPT")}
_KEY_WHO = {"anthropic": ("This Anthropic key", "Anthropic"), "openrouter": ("This OpenRouter key", "OpenRouter")}


def _reset_words(reset_at: Any) -> str:
    """' until 11:47 UTC' (the page shows it in the Mac's own time), or '' when the provider didn't say."""
    try:
        when = datetime.fromisoformat(str(reset_at).replace("Z", "+00:00")).astimezone(timezone.utc)
    except (TypeError, ValueError):
        return ""
    day = "" if when.date() == datetime.now(timezone.utc).date() else when.strftime("%a %d %b ")
    return f" until {day}{when.strftime('%H:%M')} UTC"


def provider_stop(state: dict[str, Any], trouble: dict[str, Any]) -> web.Response:
    """The wake-up stopped early: say why in plain words, with what the owner can do."""
    brain: dict[str, Any] = state.get("brain") if isinstance(state.get("brain"), dict) else {}  # type: ignore[assignment]
    kind = str(brain.get("kind") or "")
    keyed = kind == "apikey"
    who, provider = (_KEY_WHO.get(str(brain.get("provider")), ("This key", "The provider")) if keyed
                     else _BRAIN_WHO.get(kind, ("This account", "The brain")))
    fix = ("Use another key or choose another brain." if keyed
           else "Sign in with another account or choose another brain.")
    usage: dict[str, Any] = trouble["usage"] if isinstance(trouble.get("usage"), dict) else {}
    said = str(trouble.get("said") or "")
    if not said and usage.get("window"):
        said = f"{usage['window']}: 100% used"
    reset = usage.get("resetAt") if usage.get("out") or trouble["kind"] == "usage" else None
    public = public_state()
    if trouble["kind"] == "unreachable":
        name = str(state.get("name") or "Your Wizard")
        return web.json_response({
            "error": f"{provider} isn't answering right now, so {name} can't wake up. Try again in a few minutes, "
                     "or choose another brain.",
            "detail": said or "no answer from the provider", "providerDown": provider, **public}, status=502)
    if trouble["kind"] == "credits":
        return web.json_response({
            "error": f"{who} is out of credits. {fix}", "detail": said or "out of credits",
            "usageLimit": {"who": who, "what": "credits", "resetAt": None, "fix": fix}, **public}, status=502)
    return web.json_response({
        "error": f"{who} is out of usage{_reset_words(reset)}. {fix}",
        "detail": said or "usage limit reached",
        "usageLimit": {"who": who, "what": "usage", "resetAt": reset, "fix": fix}, **public}, status=502)


# The ChatGPT sign-in works but the account's plan doesn't include this model, e.g. a free account on Sol: "HTTP 400:
# The 'gpt-6-sol' model is not supported when using Codex with a ChatGPT account." Another model on the same sign-in
# often answers, so setup tries the next ones before giving up.
_MODEL_UNAVAILABLE = re.compile(r"model is not supported|not supported when using codex|model[_ ]not[_ ]found|"
                                r"does not have access to (?:the )?model|model \S+ (?:is not|isn't) available",
                                re.IGNORECASE)
MODEL_TRIES = 3   # other models to try on the same ChatGPT sign-in, each one costs a Hermes restart


def plan_refused(state: dict[str, Any], said: str) -> web.Response:
    """No ChatGPT model this account may use answered: stay on the wake-up step and send the owner back to the brain."""
    name = str(state.get("name") or "your Wizard")
    return web.json_response({
        "error": f"Your ChatGPT account doesn't include a model {name} can use right now. Choose another brain, "
                 "or sign in with a different ChatGPT account.",
        "detail": said, "planRefused": True, **public_state()}, status=502)


async def post_verify(_: web.Request) -> web.Response:
    if _stopped_turn:
        await restart_hermes()
    state = load_state()
    name = state.get("name") or "Wizard"
    save_state(verified=False)
    target: tuple[str, str] | None = None
    private = private_brain(state)
    if private and private.get("via") == VIA_PRIVATE_FIRST:
        return await first_chat_via_service(state, private)
    if private:
        found = await wait_private_agent(private["agent"])
        if isinstance(found, str):
            return json_error(f"Your private agent hasn't started yet ({found}). Try again in a moment.", 503)
        target = found
    elif not await wait_hermes_ready(timeout=60):
        return json_error("Your Wizard's mind is still starting. Try again in a moment.", 503)
    outcome = await wake_up_once(name, target)
    if isinstance(outcome, web.Response):
        return outcome
    ok, text, detail = outcome
    brain = state.get("brain") if isinstance(state.get("brain"), dict) else {}
    said = _provider_said(text or (str(detail) if detail else ""))
    if not ok and brain.get("kind") == "chatgpt" and _MODEL_UNAVAILABLE.search(said):
        return await try_other_chatgpt_models(state, name, said)
    if not ok:
        return wake_up_failure(state, text, detail)
    save_state(verified=True, verifyReply=text)
    return web.json_response({"reply": text, **public_state()})


async def wake_up_once(name: str, target: tuple[str, str] | None = None) -> tuple[bool, str, Any] | web.Response:
    """One wake-up turn on a throwaway session: (answered, text, detail)."""
    global _stopped_turn
    status, session = await hermes("POST", "/api/sessions", {"source": "wizard-setup", "title": f"Wake-up check {secrets.token_hex(3)}"},
                                   timeout=30, target=target)
    session_id = _session_id(session)
    if status >= 300 or not session_id:
        return json_error(f"Hermes could not open a session ({status}).", 502)
    prompt = (f"Your name is {name}. This is your first moment awake. In one short, warm sentence, "
              "introduce yourself by name. No preamble.")
    since = time.time() - 1
    chat = asyncio.ensure_future(hermes("POST", f"/api/sessions/{session_id}/chat", {"message": prompt}, timeout=180,
                                        target=target))
    trouble: dict[str, Any] | None = None
    status, reply = 504, {"error": "no reply"}
    try:
        if target is None:   # the main Hermes: its engine's log and its account's usage can be read
            watch = asyncio.ensure_future(provider_trouble(since))
            await asyncio.wait({chat, watch}, return_when=asyncio.FIRST_COMPLETED)
            if not chat.done():
                try:
                    trouble = watch.result()
                except Exception:   # the watch itself failed: the turn decides, as before
                    log_failure("Watching the wake-up turn")
            else:
                watch.cancel()
        if trouble is None:
            try:
                status, reply = await chat
            except (aiohttp.ClientError, asyncio.TimeoutError, OSError) as error:
                # A first turn that takes too long (or a dropped connection) is "didn't answer", not a disk error (#254).
                status, reply = 504, {"error": "no reply in time" if isinstance(error, asyncio.TimeoutError) else "no reply"}
    finally:
        if not chat.done():
            chat.cancel()
        try:
            await hermes("DELETE", f"/api/sessions/{session_id}", timeout=15, target=target)
        except Exception:
            log_failure("Deleting the wake-up check session")
    if trouble is not None:
        _stopped_turn = True
        return provider_stop(load_state(), trouble)
    text = _reply_text(reply).strip()
    if status >= 300 or not text or _turn_failed(reply):
        detail = (reply.get("error") or status) if isinstance(reply, dict) else (str(reply)[:300] or status)
        # A limit Hermes gave up on by itself (e.g. a ChatGPT plan's "usage limit reached", which it doesn't retry)
        # gets the same plain answer as one setup stopped waiting for.
        said = _provider_said(text or (str(detail) if detail else ""))
        kind = limit_kind(said) if said and not _REFUSED.search(said) else None
        if kind:
            state = load_state()
            brain = state.get("brain") if isinstance(state.get("brain"), dict) else {}
            usage = (await asyncio.to_thread(account_usage)
                     if kind == "usage" and target is None and brain.get("kind") in USAGE_BRAINS else None)
            return provider_stop(state, {"kind": kind, "said": said, "usage": usage})
        return False, text, detail
    return True, text, None


async def try_other_chatgpt_models(state: dict[str, Any], name: str, said: str) -> web.Response:
    """The plan doesn't include the default ChatGPT model: make the next models in Hermes' list the agent's model, one
    at a time, and keep the first that answers. The owner only sees the Wizard wake up (or, if none answers, the plan
    message), never the provider's refusal."""
    brain = dict(state.get("brain") or {})
    # A refused model's long-context twin (gpt-6-sol-900k next to gpt-6-sol) is refused too: skip it.
    family = lambda m: re.sub(r"-\d+k$", "", m)
    refused = {family(str(brain.get("model") or ""))}
    try:
        listed = (await asyncio.to_thread(brain_exec, "codexmodels")).get("models") or []
    except Exception:
        log_failure("Listing the ChatGPT models")
        listed = []
    tries = 0
    for model in listed:
        if not isinstance(model, str) or not model or family(model) in refused:
            continue
        if tries == MODEL_TRIES:
            break
        tries += 1
        try:
            await asyncio.to_thread(brain_exec, "usemodel", {"model": model})
            await restart_hermes()
        except Exception:
            log_failure(f"Switching the ChatGPT model to {model}")
            continue
        outcome = await wake_up_once(name)
        if isinstance(outcome, web.Response):
            return outcome
        ok, text, detail = outcome
        if ok:
            brain["model"] = model
            save_state(brain=brain, verified=True, verifyReply=text)
            return web.json_response({"reply": text, **public_state()})
        said = _provider_said(text or (str(detail) if detail else "")) or said
        refused.add(family(model))
        if not _MODEL_UNAVAILABLE.search(said):
            return wake_up_failure(load_state(), text, detail)
    return plan_refused(state, said)


# The owner's first message (shown in the Setup preview bubble too). The agent's `wizard-guide` system skill answers
# it: a short hello, three things to try, and the offer of one Wizard tip a day for five days (wizard_tips).
FIRST_TASK = (
    "Hi {name}! I'm new to Wizard. Say hello in a couple of sentences, show me three things I can try right now, "
    "and ask if I'd like a quick Wizard tip each day for the next five days."
)


def first_message(body, name: str) -> str:
    """The first run's words: the owner's own when he changed the message on the page (always in view, Miguel 8 Dec),
    else FIRST_TASK."""
    text = body.get("message") if isinstance(body, dict) else None
    if isinstance(text, str) and text.strip():
        return text.strip()[:2000]
    return FIRST_TASK.format(name=name)


async def post_finish(request: web.Request) -> web.Response:
    """Open the first chat the way Wizard UX does (through the Agent Service) and start its first run.

    One onboarding on two devices (try-wizard#342): the Mac and the phone may both press Start chatting. The first
    chat is made once, under a lock; a later or second Finish gets that same chat, at its own device's address."""
    try:
        body = await request.json() if request.can_read_body else {}
    except ValueError:
        body = {}
    async with finish_lock(request.app if request is not None else None):
        state = load_state()
        if state.get("done"):
            return web.json_response({"target": done_target(state, request), **public_state()})
        answer = await _post_finish(state, body)
        if answer.status < 300:
            return web.json_response({"target": done_target(load_state(), request), **public_state()})
        return answer


async def _post_finish(state: dict[str, Any], body: Any = None) -> web.Response:
    name = state.get("name") or "Wizard"
    if not state.get("verified"):
        return json_error("Your Wizard's brain hasn't answered yet. Go back and connect a brain that works.", 409)
    if state.get("soulPending"):
        try:
            await asyncio.to_thread(brain_exec, "soul", {"name": name})
            save_state(soulPending=False)
        except Exception:
            pass
    if state.get("shellSettingsPending"):
        try:
            await apply_shell_name(name)
            save_state(shellSettingsPending=False)
        except Exception:
            log_failure("Writing the shell settings at finish")
    # Same shape as a new chat from Wizard UX (live.js/outbox.js): a `wizard_` id and source wizard-mobile, so the
    # Agent Service lists it in Chats. With the private agent as the brain (try-wizard#227) every call names it, so
    # the chat lives in that agent's own Chats and never touches the main agent.
    private = private_brain(state)
    if private and private.get("via") == VIA_PRIVATE_FIRST and state.get("firstSessionId"):
        # The first chat is already open on the private agent, answered (first_chat_via_service).
        save_state(done=True, firstSessionOpened=True, finishedAt=time.time())
        return web.json_response({"target": f"{PUBLIC_UX_ORIGIN}{UX_PATH}?agent={private['agent']}", **public_state()})
    pin = {"agent": private["agent"]} if private else {}
    session_id = f"wizard_{int(time.time() * 1000)}_{uuid.uuid4().hex[:12]}"
    status, session = await shell("POST", "/wizard/hermes/api/sessions", {"source": "wizard-mobile", "id": session_id, **pin})
    if status >= 300:
        return json_error(f"Could not open your first chat ({status}).", 502)
    await shell("PATCH", f"/wizard/hermes/api/sessions/{session_id}", {"title": f"Meet {name}", **pin})
    status, run = await shell("POST", "/wizard/hermes/v1/runs", {
        "session_id": session_id, "input": first_message(body or {}, name), **pin},
        headers={"Idempotency-Key": uuid.uuid4().hex})
    if status >= 300:
        return json_error(f"Your Wizard could not start its first task ({status}).", 502)
    save_state(done=True, firstSessionId=session_id, firstSessionOpened=True, finishedAt=time.time())
    if private:
        return web.json_response({"target": f"{PUBLIC_UX_ORIGIN}{UX_PATH}?agent={private['agent']}", **public_state()})
    return web.json_response({"target": f"{PUBLIC_UX_ORIGIN}{UX_PATH}?session={session_id}", **public_state()})


# ── Bring My Hermes into Wizard (an existing Hermes's own `hermes backup` zip) ──
# The Mac posts the zip here (127.0.0.1:48030, Mac loopback only). Browsers can't: the custom header forces a CORS
# preflight this server never answers, and cross-site mutations are refused above. The zip holds sign-ins, so it is
# streamed into a root-only folder, never the shared Files folder, and deleted when the import ends.
IMPORT_TOOL = "/opt/wizard/bin/wizard-import-hermes"
IMPORT_DIR = Path("/var/lib/wizard/agent-import-incoming")
IMPORT_MAX = 64 << 30
_import_lock = asyncio.Lock()


def _import_headers_ok(request: web.Request) -> bool:
    return request.headers.get("X-Wizard-Import") == "hermes-backup" and request.headers.get("Origin") is None


async def _run_importer(*args: str, timeout: float = 3600) -> tuple[int, dict]:
    proc = await asyncio.create_subprocess_exec("sudo", "-n", IMPORT_TOOL, *args, stdin=asyncio.subprocess.DEVNULL,
                                                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    out, _ = await asyncio.wait_for(proc.communicate(), timeout)
    line = (out.decode(errors="replace").strip().splitlines() or [""])[-1]
    try:
        return proc.returncode or 0, json.loads(line)
    except ValueError:
        return proc.returncode or 1, {"ok": False, "error": "importer_no_reply"}


async def post_agent_import(request: web.Request) -> web.Response:
    if not _import_headers_ok(request):
        return json_error("Send the backup with X-Wizard-Import: hermes-backup.", 403)
    size = request.content_length or 0
    if not 0 < size <= IMPORT_MAX:
        return json_error("Backup size missing or too large.", 413)
    if _import_lock.locked():
        return json_error("An import is already running.", 409)
    async with _import_lock:
        await asyncio.to_thread(subprocess.run, ["sudo", "-n", "install", "-d", "-o", "wizard", "-g", "wizard",
                                                 "-m", "0700", str(IMPORT_DIR)], check=True)
        dst = IMPORT_DIR / f"hermes-backup-{secrets.token_hex(6)}.zip"
        try:
            fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            got = 0
            with os.fdopen(fd, "wb") as fh:
                async for chunk in request.content.iter_chunked(1 << 20):
                    got += len(chunk)
                    if got > size:
                        return json_error("Backup larger than announced.", 400)
                    fh.write(chunk)
            if got != size:
                return json_error(f"Backup ended early ({got} of {size} bytes).", 400)
            code, result = await _run_importer("file", str(dst))
            return web.json_response(result, status=200 if result.get("ok") else 500)
        finally:
            dst.unlink(missing_ok=True)


async def post_agent_import_undo(request: web.Request) -> web.Response:
    if not _import_headers_ok(request):
        return json_error("Send X-Wizard-Import: hermes-backup.", 403)
    if _import_lock.locked():
        return json_error("An import is already running.", 409)
    async with _import_lock:
        code, result = await _run_importer("undo")
    return web.json_response(result, status=200 if result.get("ok") else 500)


async def get_agent_import(_: web.Request) -> web.Response:
    code, result = await _run_importer("status", timeout=30)
    last = (result or {}).get("last") or {}
    return web.json_response({"running": _import_lock.locked(),
                              "last": {k: last.get(k) for k in ("stamp", "complete", "undone", "disabled_messaging",
                                                                 "paused_jobs", "sessions_after")} if last else None})


# ── phone: "Use Wizard on your phone" ──────────────────────────────────────
# The Agent Service owns phone setup when it has it (wizard-agent-service docs/phone-setup.md: /wizard/v1/setup/phone*):
# the front door relays it and opens the Tailscale links in the Mac's browser. When it has none (today's WizardOS),
# the front door uses the Wizard's own Tailscale with the same steps (box_phone_status below, try-wizard#268).
PHONE_STEPS = {"unavailable", "off", "signin", "https", "serving", "phone_seen"}
# Where to get the phone app. An env link wins (TestFlight / Play testing links can go here). Without one, Android is
# the current For everyone WizardOS Android release on GitHub (try-wizard#268): wizard-ux publishes each as
# `android-v<version>` with a phone.json naming its APK, and releases/latest is the one boxes update phones to.
PHONE_APPS = {"ios": os.environ.get("WIZARD_IOS_APP_URL", ""), "android": os.environ.get("WIZARD_ANDROID_APP_URL", "")}
ANDROID_RELEASE_URL = os.environ.get("WIZARD_ANDROID_RELEASE_URL",
                                     "https://github.com/humanitylabs-org/wizard-ux/releases/latest/download/phone.json")
ANDROID_APK_PREFIX = "https://github.com/humanitylabs-org/wizard-ux/releases/download/android-v"
ANDROID_RELEASES_PAGE = "https://github.com/humanitylabs-org/wizard-ux/releases/latest"
_android_release: dict[str, Any] = {"at": 0.0, "app": None}


def _android_from_phone_json(data: Any) -> dict[str, str] | None:
    """The APK a phone.json names, only a WizardOS app on wizard-ux's own release downloads."""
    if not isinstance(data, dict) or data.get("app") != "ai.wizards.os":
        return None
    url, version = data.get("asset_url"), data.get("versionName")
    if not (isinstance(url, str) and url.startswith(ANDROID_APK_PREFIX) and url.endswith(".apk")
            and "?" not in url and "#" not in url and len(url) < 300):
        return None
    if not (isinstance(version, str) and re.fullmatch(r"\d+(\.\d+){1,3}", version)):
        version = ""
    return {"url": url, "version": version}


async def android_app() -> dict[str, str] | None:
    """The Android download setup offers: env link, else the current release (cached 15 min, retried after 1 min)."""
    if PHONE_APPS["android"]:
        return {"url": PHONE_APPS["android"], "version": ""}
    now = time.monotonic()
    cached = _android_release["app"]
    if _android_release["at"] and now - _android_release["at"] < (900 if cached and cached.get("version") else 60):
        return cached
    app = None
    try:
        async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=8)) as session:
            async with session.get(ANDROID_RELEASE_URL, headers={"Accept": "application/json"}) as resp:
                if resp.status == 200:
                    app = _android_from_phone_json(json.loads(await resp.text()))
    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError, UnicodeDecodeError):
        app = None
    if app is None:
        # GitHub unreachable or an unexpected answer: the release page still lists the APK; keep a good earlier answer.
        app = cached if cached and cached.get("version") else {"url": ANDROID_RELEASES_PAGE, "version": ""}
    _android_release.update(at=now, app=app)
    return app


async def phone_apps() -> dict[str, Any]:
    """What the page shows under Get the app: which cards work, and the Android download (QR + version)."""
    android = await android_app()
    return {"apps": {"ios": bool(PHONE_APPS["ios"]), "android": bool(android)}, "android_app": android}


def _tailscale_link(url: Any) -> str | None:
    parts = urlsplit(url) if isinstance(url, str) else None
    if parts and parts.scheme == "https" and (parts.hostname == "tailscale.com" or (parts.hostname or "").endswith(".tailscale.com")):
        return url
    return None


def _phone_view(status: int, payload: Any) -> dict[str, Any]:
    if status != 200 or not isinstance(payload, dict) or payload.get("step") not in PHONE_STEPS:
        return {"step": "unavailable"}
    view = {k: payload.get(k) for k in ("step", "device_name", "error")}
    view["signin"] = bool(payload.get("auth_url"))
    view["https"] = bool(payload.get("https_enable_url"))
    # Shown as a copyable fallback in case the browser doesn't open. Only Tailscale's own https pages.
    view["signin_url"] = _tailscale_link(payload.get("auth_url"))
    view["https_url"] = _tailscale_link(payload.get("https_enable_url"))
    # The name the Wizard joins the tailnet under (the guest's hostname until Tailscale reports one), so the
    # owner knows which device to approve: it is not the Mac's own Tailscale.
    view["this_device"] = str(payload.get("device_name") or socket.gethostname() or "wizard").split(".")[0][:64]
    view["phones"] = [{"name": str(p.get("name") or "phone")[:64], "os": str(p.get("os") or "")[:32],
                       "online": p.get("online") is True} for p in (payload.get("phones") or []) if isinstance(p, dict)][:8]
    url = payload.get("wizard_url") or ""
    parts = urlsplit(url) if isinstance(url, str) else None
    if parts and parts.scheme == "https" and parts.netloc:
        origin = f"https://{parts.netloc}"
        view["address"] = parts.netloc
        # What the Wizard phone apps (and the iPhone Camera) open: android/CONNECT.md, ios/README.md.
        view["connect_url"] = "wizard://connect?origin=" + quote(origin, safe="")
    return view


async def _service_phone_status() -> tuple[int, Any]:
    try:
        return await shell("GET", "/wizard/v1/setup/phone", timeout=20)
    except (aiohttp.ClientError, asyncio.TimeoutError):
        return 503, None


def _service_has_phone(status: int, payload: Any) -> bool:
    return status == 200 and isinstance(payload, dict) and payload.get("step") in PHONE_STEPS - {"unavailable"}


# ── phone, on the Wizard's own Tailscale (try-wizard#268) ──────────────────
# Today's WizardOS (the os.sh install every Mac disk since 0.6.0 carries, like every Linux box) installs Tailscale on
# the host itself (wizard-app-manager scripts/setup-private-access.sh, wizard-os spec/PRIVATE_ACCESS.md) and the App
# Manager publishes the shell on it (`wam links`: https://<box>.<tailnet>.ts.net:<shell port>/, owner = the tailnet
# login). It ships no Agent Service phone helper, so /wizard/v1/setup/phone answers `unavailable` (the 0.4.0 disk's
# older Service: 404) and Connect said "Device access isn't available". The guest's `wizard` user may run
# `sudo -n` (etc/sudoers.d/10-wizard), so when the Service has no phone setup this page drives that same host
# Tailscale through the same steps and payload: off → signin → https → serving. No auth key, Funnel, SSH or routes.
TAILSCALE = os.environ.get("WIZARD_TAILSCALE", "tailscale")
WAM = os.environ.get("WIZARD_WAM", str(Path.home() / ".wizard-os" / "bin" / "wam"))
SHELL_PORT_CMD = os.environ.get("WIZARD_SHELL_PORT_CMD", "/opt/wizard/bin/wizard-shell-port")
TAILSCALE_ADMIN_DNS = "https://login.tailscale.com/admin/dns"
TAILSCALE_INSTALL = "https://tailscale.com/download"
PHONE_OSES = {"android", "ios"}
BOX_UP_WAIT_S = 1800        # how long one `tailscale up` waits for the owner's sign-in (as os.sh does)
BOX_LINKS_EVERY_S = 60.0    # `wam links` (publishes the shell on the tailnet) at most this often
_box: dict[str, Any] = {"up": None, "up_at": 0.0, "up_error": None, "links": None, "links_at": 0.0}


def _as_root(args: list[str]) -> list[str]:
    return args if os.geteuid() == 0 else ["sudo", "-n", *args]


def _run_quiet(args: list[str], timeout: float) -> subprocess.CompletedProcess | None:
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        return None


def _box_tailscale_json(*args: str) -> dict | None:
    """`tailscale <args> --json` as root; None when Tailscale isn't on this Wizard or doesn't answer."""
    p = _run_quiet(_as_root([TAILSCALE, *args, "--json"]), 15)
    if p is None or p.returncode != 0:
        return None
    try:
        data = json.loads(p.stdout or "{}")
    except ValueError:
        return None
    return data if isinstance(data, dict) else None


def _shell_port() -> int:
    p = _run_quiet([SHELL_PORT_CMD], 5)
    out = (p.stdout or "").strip() if p is not None and p.returncode == 0 else ""
    return int(out) if out.isdigit() and 0 < int(out) < 65536 else 8796


def _box_up_running() -> bool:
    proc = _box["up"]
    return proc is not None and proc.poll() is None


def _box_up_reaped() -> None:
    """Note why a finished `tailscale up` failed (shown on the page), once."""
    proc = _box["up"]
    if proc is None or proc.poll() is None:
        return
    _box["up"] = None
    if proc.returncode not in (0, None):
        try:
            text = proc.stdout.read() if proc.stdout else ""
        except (OSError, ValueError):
            text = ""
        # "non-default" prefs: replay only the CLI's own preservation command (setup-private-access.sh does the same).
        for line in (text or "").splitlines():
            words = line.strip().split()
            if words[:2] == ["tailscale", "up"] and "non-default" in text and not _box.get("replayed"):
                _box["replayed"] = True
                _box_up_start(words[2:])
                return
        _box["up_error"] = "helper_error"


def _box_up_start(extra: list[str] | None = None) -> None:
    if _box_up_running():
        return
    _box["up_error"] = None
    try:
        _box["up"] = subprocess.Popen(_as_root([TAILSCALE, "up", f"--timeout={BOX_UP_WAIT_S}s", *(extra or [])]),
                                      stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                      text=True, start_new_session=True)
        _box["up_at"] = time.monotonic()
    except OSError:
        _box["up"], _box["up_error"] = None, "helper_error"


def _box_links_kick() -> None:
    """Publish the shell on the tailnet the way every box does (`wam links`), in the background, at most once a minute."""
    proc = _box["links"]
    if (proc is not None and proc.poll() is None) or time.monotonic() - _box["links_at"] < BOX_LINKS_EVERY_S:
        return
    _box["links_at"] = time.monotonic()
    try:
        _box["links"] = subprocess.Popen([WAM, "links", "--json"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                         stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        _box["links"] = None


def _served_origin(serve: dict | None, host: str, port: int) -> str | None:
    """https://host[:port] when Serve sends `/` on the shell's port to this box's loopback (what `wam links` sets)."""
    web_cfg = (serve or {}).get("Web") or {}
    handlers = ((web_cfg.get(f"{host}:{port}") or {}).get("Handlers") or {}) if isinstance(web_cfg, dict) else {}
    root = handlers.get("/") if isinstance(handlers, dict) else None
    proxy = str((root or {}).get("Proxy") or "") if isinstance(root, dict) else ""
    if not re.fullmatch(r"http://(127\.0\.0\.1|localhost):\d{1,5}/?", proxy):
        return None
    return f"https://{host}" + ("" if port == 443 else f":{port}")


_box_lock = threading.Lock()


def box_phone_status(start: bool = False) -> dict[str, Any] | None:
    """The Agent Service phone payload, from the Wizard's own Tailscale. None when Tailscale isn't installed here."""
    with _box_lock:
        return _box_phone_status(start)


def _box_phone_status(start: bool) -> dict[str, Any] | None:
    if start:
        _box_up_start()
    _box_up_reaped()
    st = _box_tailscale_json("status")
    if st is None:
        return None
    me = st.get("Self") or {}
    host = str(me.get("DNSName") or "").rstrip(".")
    phones = [{"name": str(p.get("HostName") or p.get("DNSName") or "phone").split(".")[0],
               "os": str(p.get("OS") or ""), "online": p.get("Online") is True}
              for p in (st.get("Peer") or {}).values()
              if isinstance(p, dict) and str(p.get("OS") or "").lower() in PHONE_OSES]
    payload: dict[str, Any] = {"step": "off", "auth_url": None, "https_enable_url": None, "wizard_url": None,
                               "device_name": host.split(".")[0] or str(me.get("HostName") or "") or None,
                               "phones": phones, "install_url": TAILSCALE_INSTALL, "error": _box["up_error"]}
    state = st.get("BackendState")
    if state == "Running":
        _box["up_error"] = payload["error"] = None
        tailnet = st.get("CurrentTailnet") or {}
        if tailnet.get("MagicDNSEnabled") is False or not st.get("CertDomains") or not host:
            payload.update(step="https", https_enable_url=TAILSCALE_ADMIN_DNS)
            return payload
        origin = _served_origin(_box_tailscale_json("serve", "status"), host, _shell_port())
        if origin:
            payload.update(step="serving", wizard_url=origin + "/")
        else:
            _box_links_kick()   # signed in and HTTPS on: the shell is being published ("Setting up the secure address")
            payload["step"] = "https"
        return payload
    auth = st.get("AuthURL")
    if auth or state == "NeedsMachineAuth" or _box_up_running():
        payload.update(step="signin", auth_url=auth or None)
    return payload


# ── the phone opened this Wizard (try-wizard#342) ──────────────────────────
# Once `wam links` has published the shell, the Agent Service answers the phone step itself ("serving", managed by the
# host: its /wizard/v1/setup/phone with the shell's https link from apps.json) and that answer wins above. It says
# "phone_seen" only when it noticed a phone's visit, which on these boxes it never does (WIZARD_HOST_PHONE_SEEN is off),
# so the Mac's phone step said "Waiting for your device" for ever. The Wizard's own Tailscale knows: a phone that opened
# Wizard has been sent the page (TLS, HTML, the shell) by this Wizard. Tailscale handshakes and keepalives are a few
# hundred bytes, so PHONE_SEEN_TX_BYTES of traffic to a phone means it really opened Wizard. Remembered in setup.json.
PHONE_SEEN_TX_BYTES = int(os.environ.get("WIZARD_PHONE_SEEN_TX_BYTES", str(32 * 1024)))
CERT_WARM_TIMEOUT_S = 120.0
_cert_warm: dict[str, Any] = {"host": None, "at": 0.0, "ok": False, "thread": None}


def _phones_from(st: dict | None) -> list[dict[str, Any]]:
    """The phones (Android, iPhone) on this Wizard's tailnet, with how much this Wizard has sent each."""
    out = []
    for p in ((st or {}).get("Peer") or {}).values():
        if isinstance(p, dict) and str(p.get("OS") or "").lower() in PHONE_OSES:
            try:
                sent = int(p.get("TxBytes") or 0)
            except (TypeError, ValueError):
                sent = 0
            out.append({"name": str(p.get("HostName") or p.get("DNSName") or "phone").split(".")[0][:64],
                        "os": str(p.get("OS") or "")[:32], "online": p.get("Online") is True, "sent": sent})
    return out


def phone_that_opened_wizard() -> dict[str, Any] | None:
    """The phone this Wizard has sent a page's worth of traffic over the tailnet, or None."""
    st = _box_tailscale_json("status")
    if not st or st.get("BackendState") != "Running":
        return None
    talked = [p for p in _phones_from(st) if p["sent"] >= PHONE_SEEN_TX_BYTES]
    return max(talked, key=lambda p: p["sent"]) if talked else None


def warm_certificate(host: str) -> None:
    """Get this Wizard's https certificate once, in the background, as soon as its address is served.

    Tailscale Serve fetches the address's certificate on the first https visit, which takes a while; until now that
    first visit was the phone's, so the phone app said "Your Wizard isn't answering" for about half a minute right
    after pairing. `tailscale cert` fills the same cache Serve uses, before the owner scans the code. Both outputs go
    to stdout, which is thrown away: no key file is written anywhere."""
    if not re.fullmatch(r"[a-z0-9-]+(\.[a-z0-9-]+)+", host or ""):
        return
    with _box_lock:
        t = _cert_warm["thread"]
        if (t is not None and t.is_alive()) or (_cert_warm["host"] == host and
                                                (_cert_warm["ok"] or time.monotonic() - _cert_warm["at"] < 60)):
            return
        _cert_warm.update(host=host, at=time.monotonic(), ok=False)

        def run() -> None:
            try:
                p = subprocess.run(_as_root([TAILSCALE, "cert", "--cert-file=-", "--key-file=-", host]),
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                                   text=True, timeout=CERT_WARM_TIMEOUT_S)
                _cert_warm["ok"] = p.returncode == 0
                if p.returncode != 0:
                    print(f"setup: tailscale cert {host}: {(p.stderr or '').strip()[:200]}", flush=True)
            except (OSError, subprocess.TimeoutExpired) as error:
                print(f"setup: tailscale cert {host}: {error}", flush=True)
            _cert_warm["at"] = time.monotonic()

        _cert_warm["thread"] = threading.Thread(target=run, name="cert-warm", daemon=True)
        _cert_warm["thread"].start()


def phone_seen_here(view: dict[str, Any]) -> dict[str, Any]:
    """While the step waits for a device: done once a phone opened this Wizard (remembered); warm the address.
    The owner's phone opening the setup page over the tailnet (phoneSeenAt) counts at any step after sign-in."""
    if view.get("step") not in (None, "unavailable", "phone_seen") and load_state().get("phoneSeenAt"):
        view["step"] = "phone_seen"
    if view.get("step") != "serving":
        return view
    host = str(view.get("address") or "").split(":")[0].lower()
    if host and not load_state().get("done"):
        warm_certificate(host)
    seen = load_state().get("phoneOpened")
    if not seen:
        phone = phone_that_opened_wizard()
        if phone:
            seen = {"name": phone["name"], "os": phone["os"], "at": time.time()}
            try:
                save_state(phoneOpened=seen)
            except OSError:
                log_failure("Remembering the phone")
    if isinstance(seen, dict):
        view["step"] = "phone_seen"
        if not view.get("phones"):
            view["phones"] = [{"name": str(seen.get("name") or "phone")[:64], "os": str(seen.get("os") or "")[:32],
                               "online": True}]
    return view


async def _phone_status() -> tuple[int, Any]:
    """The Agent Service's phone setup when it has one, else the Wizard's own Tailscale (try-wizard#268)."""
    status, payload = await _service_phone_status()
    if _service_has_phone(status, payload):
        return status, payload
    box = await asyncio.to_thread(box_phone_status)
    return (200, box) if box is not None else (status, payload)


async def get_phone(_: web.Request) -> web.Response:
    (status, payload), apps = await asyncio.gather(_phone_status(), phone_apps())
    view = await asyncio.to_thread(phone_seen_here, _phone_view(status, payload))
    if view.get("step") in ("serving", "https"):
        kick_setup_route()   # the code is on screen: have the page on the private address before the phone opens it
    return web.json_response({**view, **apps})


async def post_phone_start(_: web.Request) -> web.Response:
    status, payload = await _service_phone_status()
    if _service_has_phone(status, payload):
        try:
            # A same-origin write as Wizard UX itself makes it (the Setup API refuses cross-origin writes).
            status, payload = await shell("POST", "/wizard/v1/setup/phone/start", {}, timeout=30,
                                          headers={"Origin": PUBLIC_UX_ORIGIN})
        except (aiohttp.ClientError, asyncio.TimeoutError):
            status, payload = 503, None
    else:
        box = await asyncio.to_thread(box_phone_status, True)
        status, payload = (200, box) if box is not None else (status, payload)
    view = await asyncio.to_thread(phone_seen_here, _phone_view(status, payload))
    return web.json_response({**view, **await phone_apps()})


async def post_phone_open(request: web.Request) -> web.Response:
    """Open a link in the Mac's browser. Only links the Wizard itself reported, never one from the page."""
    try:
        kind = (await request.json()).get("kind")
    except ValueError:
        return json_error("Invalid request.")
    if kind == "android":
        url = ((await android_app()) or {}).get("url")
    elif kind in PHONE_APPS:
        url = PHONE_APPS[kind]
    elif kind in ("signin", "https"):
        status, payload = await _phone_status()
        url = payload.get("auth_url" if kind == "signin" else "https_enable_url") if status == 200 and isinstance(payload, dict) else None
    else:
        return json_error("Unknown link.")
    if not isinstance(url, str) or not url.startswith("https://"):
        return json_error("That link isn't available right now.", 409)
    opened = await asyncio.to_thread(open_on_mac, url)
    return web.json_response({"opened": opened})


# ── Bring what your old AI knows (try-wizard: Mac setup step after Waking) ──
# The Mac (Host, BringFromMac.swift) says what this Mac has from Hermes and Claude Code and packs an allowlisted zip
# of each into the owner's files folder (Inbox): chats, memories, instructions and skills, never sign-ins, keys or
# settings. The Importer app reads them as History. Its own screen shows inside this step: this server passes
# /importer/* to the app on the VM's loopback, so the page is same-origin with setup (the Importer only allows
# being framed by its own origin). Only until setup is done.
HOST_BRIDGE = (2, 9101)          # the Mac Host's vsock listener (same as wizard-open-url)
BRING_SOURCES = ("hermes", "claude-code")
IMPORTER_APP = "importer"
IMPORTER_PORT = 8799             # the Importer's port inside its container (its loopback Host check uses it)
WAM_DIR = Path(os.environ.get("WIZARD_WAM_DIR", str(Path.home() / "wizard-app-manager")))
BRAND_APPS = STATIC / "vendor" / "brand-apps"
_importer_install: dict[str, Any] = {"state": "idle"}
_bring_found: dict[str, Any] = {}

# The step ships behind the core switch `wizard/bring-old-ai-onboarding` (on by default since 7 Dec 2026; the same switch as the
# Linux Welcome's step, wizard-ux#2510), read from the owner's Look like the private-first switch. Off: setup goes
# Waking → Phone as before and none of the routes below answer. Env WIZARD_BRING_OLD_AI=1/0 forces it (tests).
BRING_SWITCH = "wizard/bring-old-ai-onboarding"
BRING_SWITCH_TTL = 5.0
_bring_switch: dict[str, Any] = {}


def bring_switch_in(text: Any) -> bool:
    """Whether a Look file's text has the bring switch on (anything unreadable = off)."""
    try:
        look = json.loads(text) if isinstance(text, str) else None
    except ValueError:
        return False
    tweaks = look.get("tweaks") if isinstance(look, dict) else None
    choice = tweaks.get(BRING_SWITCH) if isinstance(tweaks, dict) else None
    # On by default (James approved, 7 Dec 2026): only an explicit off turns the step off.
    if not isinstance(look, dict):
        return False
    return not (isinstance(choice, dict) and choice.get("on") is False)


async def bring_offered() -> bool:
    forced = os.environ.get("WIZARD_BRING_OLD_AI", "")
    if forced in ("0", "1"):
        return forced == "1"
    if time.time() - _bring_switch.get("at", 0) < BRING_SWITCH_TTL:
        return bool(_bring_switch.get("on"))
    try:
        status, found = await shell("GET", LOOK_FILE, timeout=8)
    except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
        status, found = 0, None
    on = status == 404 or (status == 200 and isinstance(found, dict) and bring_switch_in(found.get("text")))
    _bring_switch.update(on=on, at=time.time())
    return on


def bring_switched(handler):
    """Every bring route answers 404 while the switch is off, as if it weren't there."""
    async def guarded(request: web.Request) -> web.StreamResponse:
        if not await bring_offered():
            raise web.HTTPNotFound()
        return await handler(request)
    return guarded


def mac_bridge(command: str, timeout: float = 8) -> dict[str, Any] | None:
    """One `bring-*` command to the Mac Host; None when the Mac app is older or the bridge is down."""
    try:
        with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as s:
            s.settimeout(timeout)
            s.connect(HOST_BRIDGE)
            s.sendall(command.encode() + b"\n")
            data = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
    except (OSError, AttributeError):
        return None
    try:
        out = json.loads(data.decode(errors="replace").strip() or "null")
    except ValueError:
        return None
    return out if isinstance(out, dict) else None


def importer_container() -> str:
    r = docker("ps", "--filter", f"label=com.docker.compose.service={IMPORTER_APP}", "--format", "{{.Names}}", timeout=15)
    return (r.stdout.strip().splitlines() or [""])[0]


# The Importer's address, found once and kept: every proxied request and every poll used to ask Docker twice, and on
# a busy 4 GB Wizard (packing a big Hermes) `docker ps` took over 15 s, so the step failed with "Something went wrong".
_importer_at: dict[str, Any] = {}
IMPORTER_ORIGIN_TTL = 120.0


def forget_importer_origin() -> None:
    _importer_at.clear()


def importer_origin() -> str | None:
    """http://127.0.0.1:<port> of the running Importer on the VM, or None (also while Docker is too slow to say)."""
    if _importer_at.get("origin") and time.time() - _importer_at.get("at", 0) < IMPORTER_ORIGIN_TTL:
        return _importer_at["origin"]
    try:
        name = importer_container()
        if not name:
            forget_importer_origin()
            return None
        r = docker("port", name, f"{IMPORTER_PORT}/tcp", timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return _importer_at.get("origin")   # Docker is busy: the last address still holds until it fails to connect
    for line in r.stdout.splitlines():
        host, _, port = line.strip().rpartition(":")
        if port.isdigit() and host in ("127.0.0.1", "0.0.0.0"):
            _importer_at.update(origin=f"http://127.0.0.1:{port}", at=time.time())
            return _importer_at["origin"]
    forget_importer_origin()
    return None


def _install_importer() -> None:
    """`wam install importer`, the App Manager's own install (Store index, pinned release), as this user."""
    try:
        r = subprocess.run(["python3", "-m", "wam", "install", IMPORTER_APP], cwd=str(WAM_DIR), capture_output=True,
                           text=True, timeout=900)
        ok = r.returncode == 0
        for _ in range(60):
            if importer_origin():
                break
            time.sleep(2)
        else:
            ok = False
        if ok:
            _importer_install.update(state="installed")
        else:
            print(f"importer install failed: {(r.stderr or r.stdout)[-800:]}", flush=True)
            _importer_install.update(state="failed", error="The Importer didn't install. Try again, or skip this step.")
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f"importer install failed: {error}", flush=True)
        _importer_install.update(state="failed", error="The Importer didn't install. Try again, or skip this step.")


def importer_state() -> dict[str, Any]:
    if _importer_install.get("state") == "installing":
        return {"installed": False, "installing": True}
    installed = bool(importer_origin())
    out: dict[str, Any] = {"installed": installed, "installing": False}
    if not installed and _importer_install.get("state") == "failed":
        out["error"] = _importer_install.get("error")
    return out


def start_importer_install() -> None:
    if _importer_install.get("state") == "installing" or importer_origin():
        return
    _importer_install.clear()
    _importer_install["state"] = "installing"
    threading.Thread(target=_install_importer, daemon=True).start()


def _found_view() -> dict[str, Any]:
    """What this Mac has (cached for a minute: counting a big Hermes takes a moment)."""
    if time.time() - _bring_found.get("at", 0) > 60:
        scan = mac_bridge("bring-scan", timeout=30)
        _bring_found.update(at=time.time(), found=(scan or {}).get("found") or [], bridge=scan is not None,
                            shared=bool((scan or {}).get("shared")))
    return {"found": [f for f in _bring_found.get("found", []) if f.get("id") in BRING_SOURCES],
            "bridge": _bring_found.get("bridge", False), "shared": _bring_found.get("shared", False)}


def setup_open() -> bool:
    return not load_state().get("done")


def files_inbox() -> Path:
    """Files › Inbox as the Importer's engine sees it (the owner's Mac files folder, mounted at runtipi/media)."""
    return RUNTIPI / "media" / "Inbox"


def ready_zips(pack: dict[str, Any]) -> list[str]:
    """The zips the Mac packed that the VM can already see in Files › Inbox ("Inbox/<name>"), in packing order."""
    out = []
    for name in pack.get("done") or []:
        if isinstance(name, str) and "/" not in name and (files_inbox() / name).is_file():
            out.append(f"Inbox/{name}")
    return out


async def get_bring(_: web.Request) -> web.Response:
    if not setup_open():
        return json_error("Setup is finished.", 409)
    found = await asyncio.to_thread(_found_view)
    pack = await asyncio.to_thread(mac_bridge, "bring-status") or {"state": "idle"}
    # The page opens the Importer straight at these, one after the other: the owner already chose them here.
    pack["ready"] = await asyncio.to_thread(ready_zips, pack)
    return web.json_response({**found, "pack": pack, "importer": await asyncio.to_thread(importer_state),
                              "step": load_state().get("bring")})


async def post_bring_start(request: web.Request) -> web.Response:
    """Bring them in / Bring my AI: get the Importer ready, and pack what the owner ticked on the Mac."""
    if not setup_open():
        return json_error("Setup is finished.", 409)
    try:
        body = await request.json()
    except ValueError:
        body = {}
    ids = [i for i in (body.get("ids") or []) if i in BRING_SOURCES] if isinstance(body, dict) else []
    await asyncio.to_thread(start_importer_install)
    if ids:
        reply = await asyncio.to_thread(mac_bridge, "bring-pack " + ",".join(ids))
        if not reply or not reply.get("ok"):
            return json_error("Your Mac couldn't start copying. Try again." if reply else
                              "This Wizard app can't bring things from your Mac. Update WizardOS for Mac, then try again.", 409)
    return await get_bring(request)


async def post_bring_done(request: web.Request) -> web.Response:
    """Continue or Not now: remember it, and remove the zips the Mac made (they hold unscrubbed chats)."""
    try:
        body = await request.json()
    except ValueError:
        body = {}
    skipped = bool(body.get("skipped")) if isinstance(body, dict) else False
    save_state(bring="skipped" if skipped else "done")
    await asyncio.to_thread(mac_bridge, "bring-clean")
    return web.json_response(public_state())


_HOP = {"host", "origin", "referer", "connection", "keep-alive", "transfer-encoding", "te", "upgrade", "cookie",
        "sec-fetch-site", "sec-fetch-mode", "sec-fetch-dest", "content-length", "accept-encoding"}


async def importer_proxy(request: web.Request) -> web.StreamResponse:
    """/importer/* -> the Importer app on this VM, only while setup is open. Streams both ways (exports are big)."""
    if not setup_open():
        return json_error("Setup is finished. Open the Importer in Wizard.", 404)
    origin = await asyncio.to_thread(importer_origin)
    if not origin:
        return json_error("The Importer isn't ready yet.", 503)
    tail = request.match_info.get("tail", "")
    url = f"{origin}/{tail}" + (f"?{request.query_string}" if request.query_string else "")
    headers = {k: v for k, v in request.headers.items() if k.lower() not in _HOP}
    headers["Host"] = f"127.0.0.1:{IMPORTER_PORT}"
    if request.method not in ("GET", "HEAD"):
        headers["Origin"] = f"http://127.0.0.1:{IMPORTER_PORT}"
    if request.content_length is not None:
        headers["Content-Length"] = str(request.content_length)
    body = request.content if request.method not in ("GET", "HEAD") and request.can_read_body else None
    timeout = aiohttp.ClientTimeout(total=None, sock_connect=10, sock_read=3600)
    async with aiohttp.ClientSession(timeout=timeout, auto_decompress=False) as session:
        try:
            async with session.request(request.method, url, headers=headers, data=body, allow_redirects=False) as up:
                out = web.StreamResponse(status=up.status)
                for k, v in up.headers.items():
                    if k.lower() in ("content-type", "cache-control", "content-security-policy", "x-content-type-options",
                                     "referrer-policy", "location", "content-encoding"):
                        out.headers[k] = v
                await out.prepare(request)
                async for chunk in up.content.iter_chunked(1 << 16):
                    await out.write(chunk)
                await out.write_eof()
                return out
        except aiohttp.ClientConnectorError:
            forget_importer_origin()   # restarted on another port: look it up again next time
            return json_error("The Importer isn't ready yet.", 503)


async def brand_app_mark(request: web.Request) -> web.StreamResponse:
    """The Importer's tiles use the shell's brand marks (/wizard-os-home/brand/apps/<id>.svg)."""
    name = request.match_info.get("name", "")
    path = BRAND_APPS / name
    if not re.fullmatch(r"[a-z0-9-]+\.svg", name) or not path.is_file():
        raise web.HTTPNotFound()
    return web.FileResponse(path, headers={"Cache-Control": "max-age=3600"})


def build_app() -> web.Application:
    app = web.Application(client_max_size=8 * 1024 * 1024,
                          middlewares=[json_api_errors, serve_owner_only, same_origin_mutations])
    app.on_startup.append(start_route_keeper)
    app.on_cleanup.append(stop_route_keeper)
    app.add_routes([
        web.get("/api/voice/status", get_voice_status),
        web.post("/api/voice/retry", post_voice_retry),
        web.get("/", index),
        web.get("/healthz", healthz),
        web.get("/api/state", get_state),
        web.post("/api/step", post_step),
        web.post("/api/draft", post_draft),
        web.post("/api/name", post_name),
        web.post("/api/portrait", post_portrait),
        web.get("/api/portrait", get_portrait),
        web.post("/api/private-first", post_private_first),
        web.post("/api/brain/private", post_brain_private),
        web.post("/api/brain", post_brain),
        web.post("/api/brain/chatgpt/start", post_codex_start),
        web.get("/api/brain/chatgpt", get_codex),
        web.post("/api/brain/chatgpt/open", post_codex_open),
        web.post("/api/brain/chatgpt/cancel", post_codex_cancel),
        web.post("/api/brain/claude/start", post_claude_start),
        web.post("/api/brain/claude/open", post_claude_open),
        web.post("/api/brain/claude", post_claude),
        web.post("/api/brain/claude/token", post_claude_token),
        web.post("/api/verify", post_verify),
        web.post("/api/finish", post_finish),
        web.get("/api/phone", get_phone),
        web.post("/api/phone/start", post_phone_start),
        web.post("/api/phone/open", post_phone_open),
        web.post("/api/agent-import", post_agent_import),
        web.post("/api/agent-import/undo", post_agent_import_undo),
        web.get("/api/agent-import", get_agent_import),
        web.get("/api/bring", bring_switched(get_bring)),
        web.post("/api/bring/start", bring_switched(post_bring_start)),
        web.post("/api/bring/done", bring_switched(post_bring_done)),
        web.route("*", "/importer/{tail:.*}", bring_switched(importer_proxy)),
        web.get("/wizard-os-home/brand/apps/{name}", bring_switched(brand_app_mark)),
        web.static("/static", STATIC),
    ])
    # Import by file so source-loaded contract tests and the systemd entrypoint use
    # the same adjacent module, without depending on the caller's working directory.
    import importlib.util
    spec = importlib.util.spec_from_file_location("wizard_backup_frontdoor", Path(__file__).with_name("backup_frontdoor.py"))
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.install(app, module.BackupDoor(name_provider=lambda: load_state().get("name") or "Wizard"))
    return app


if __name__ == "__main__":
    web.run_app(build_app(), host=HOST, port=PORT, access_log=None)
