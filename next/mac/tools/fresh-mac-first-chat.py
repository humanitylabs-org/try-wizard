#!/usr/bin/env python3
"""The Fresh Mac check's brain and first chat, done the way an owner does them (try-wizard#425).

  fresh-mac-first-chat.py brain-request
      On the runner. Prints {"path", "body", "how"} for setup's brain step from the env, never argv:
      a Claude subscription sign-in (the output of `claude setup-token` on a test Claude account, starts sk-ant-oat) in
      the repository secret WIZARD_QA_ANTHROPIC_KEY goes through setup's own Claude sign-in hand-over
      (POST /api/brain/claude/token: what the Mac app sends after the owner signs in to Claude); an Anthropic or
      OpenRouter API key goes through "Use an API key" (POST /api/brain). Exit 1 when there is none.
      The secret may hold several Claude sign-ins, one per line (one per Claude account, Miguel 17 Dec 2026): each is
      asked once for its usage (a 1-token message; the answer's rate-limit headers) and the one with the most left is
      used, so a used-up, cancelled or signed-out account is skipped and the rest keep working. Exit 3 when every
      sign-in is refused (used up or signed out); a sign-in that cannot be asked (no network) is still tried.

  fresh-mac-first-chat.py send <session id> [seconds]
      In the guest (qa-guest.sh, as root). Sends one message into the owner's first chat the way Wizard UX does (the
      Agent Service run on the shell's loopback, with the browser boundary's shell token), waits for the run to end and
      prints one JSON line {"verdict": PASS|FAIL, "detail", "reply", "status", "run_id"}. PASS only when the run
      completed and the agent's reply to that message is real words, not Hermes's error text: a "Needs retry" run
      (wizard-agent-service#964) is a FAIL that names the run's own error.
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
import uuid

MESSAGE = "Hello! What is 2 + 2? Answer in one short sentence."
SHELL_ORIGIN = os.environ.get("WIZARD_SHELL_ORIGIN", "http://127.0.0.1:8924")
PUBLIC_HOST = os.environ.get("WIZARD_PUBLIC_UX_HOST", "127.0.0.1:48023")
TOKEN_FILE = os.environ.get("WIZARD_SHELL_TOKEN_FILE", "/home/wizard/.wizard-os/browser-boundary/shell-token")
ENDED = ("completed", "failed", "cancelled", "stopped", "error", "interrupted", "expired")
# Hermes answers a turn the provider refused as an assistant message holding its own error (setup server.py
# _turn_failed / _REFUSED): those are not replies.
NOT_A_REPLY = re.compile(r"Provider said:|\b(?:HTTP\s*)?40[13]\b|invalid[ _-]?(?:x-)?api[ _-]?key|authenticat|"
                         r"unauthori[sz]ed|no auth credentials|permission[ _]denied|didn't finish|"
                         r"^\s*(?:error|api call failed)\b", re.IGNORECASE)


PROBE_URL = os.environ.get("WIZARD_QA_ANTHROPIC_PROBE_URL", "https://api.anthropic.com/v1/messages")


def sign_in_headroom(token):
    """How much of one Claude sign-in's usage is left, 0..1; 0 when refused (used up, cancelled or signed out);
    None when it could not be asked (it is still tried, after the ones known to have room)."""
    body = json.dumps({"model": "claude-haiku-4-5", "max_tokens": 1,
                       "system": "You are Claude Code, Anthropic's official CLI for Claude.",
                       "messages": [{"role": "user", "content": "hi"}]}).encode()
    req = urllib.request.Request(PROBE_URL, data=body, method="POST", headers={
        "Authorization": "Bearer " + token, "anthropic-version": "2023-06-01",
        "anthropic-beta": "oauth-2025-04-20", "content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            h = r.headers
    except urllib.error.HTTPError as e:
        return 0.0 if e.code in (401, 403, 429) else None
    except Exception:
        return None
    used = []
    for k in ("5h", "7d"):
        try:
            used.append(float(h.get(f"anthropic-ratelimit-unified-{k}-utilization")))
        except (TypeError, ValueError):
            pass
    if (h.get("anthropic-ratelimit-unified-status") or "allowed") not in ("allowed", "allowed_warning"):
        return 0.0
    return max(0.0, 1.0 - max(used)) if used else 1.0


def pick_claude_sign_in(tokens):
    """The sign-in with the most usage left; None when every one is refused."""
    rated = [(sign_in_headroom(t), i, t) for i, t in enumerate(tokens)]
    known = sorted((h, -i, t) for h, i, t in rated if h)
    if known:
        return known[-1][2], len(tokens)
    unknown = [t for h, i, t in rated if h is None]
    return (unknown[0] if unknown else None), len(tokens)


def brain_request():
    claude = ""
    anthropic = os.environ.get("WIZARD_QA_ANTHROPIC_KEY", "").strip()
    openrouter = os.environ.get("WIZARD_QA_OPENROUTER_KEY", "").strip()
    keys = re.split(r"[\s,]+", anthropic) if anthropic else []
    oats = [k for k in keys if k.startswith("sk-ant-oat")]
    if oats:
        claude, n = pick_claude_sign_in(oats)
        anthropic = ""
        if not claude:
            print(f"all {n} Claude sign-ins were refused (used up, cancelled or signed out)", file=sys.stderr)
            return 3
    if claude:
        out = {"path": "/api/brain/claude/token", "body": {"token": claude},
               "how": "Claude sign-in (the Mac's hand-over after the owner signs in to Claude)"
                      + (f", the one with most usage left of {n}" if n > 1 else "")}
    elif anthropic or openrouter:
        out = {"path": "/api/brain",
               "body": {"kind": "apikey", "provider": "anthropic" if anthropic else "openrouter",
                        "key": anthropic or openrouter},
               "how": f"API key ({'Anthropic' if anthropic else 'OpenRouter'})"}
    else:
        return 1
    print(json.dumps(out))
    return 0


def call(method, path, body=None, headers=None):
    token = ""
    try:
        token = open(TOKEN_FILE, encoding="utf-8").read().strip()
    except OSError:
        pass
    h = {"Content-Type": "application/json", "Host": PUBLIC_HOST, **(headers or {})}
    if token:
        h["X-Wizard-Shell-Token"] = token
    req = urllib.request.Request(SHELL_ORIGIN + path, method=method, headers=h,
                                 data=None if body is None else json.dumps(body).encode())
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=30) as r:
            status, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    except (OSError, ValueError) as e:
        return 0, {"error": str(e)}
    try:
        return status, json.loads(raw or b"null")
    except ValueError:
        return status, raw.decode(errors="replace")


def text_of(message):
    content = message.get("content") if isinstance(message, dict) else None
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(p.get("text", "") for p in content if isinstance(p, dict) and isinstance(p.get("text"), str))
    return ""


def reply_after(sid):
    """The agent's answer after our message in the chat, as Wizard UX lists the chat ('' when none yet)."""
    status, answer = call("GET", f"/wizard/hermes/api/sessions/{sid}/messages?order=oldest&limit=200")
    rows = (answer.get("data") or answer.get("messages")) if status == 200 and isinstance(answer, dict) else None
    rows = rows if isinstance(rows, list) else []
    asked = next((i for i in range(len(rows) - 1, -1, -1)
                  if rows[i].get("role") == "user" and MESSAGE in text_of(rows[i])), None)
    if asked is None:
        return ""
    words = [text_of(m).strip() for m in rows[asked + 1:] if m.get("role") == "assistant" and text_of(m).strip()]
    return words[-1] if words else ""


def run_error(run):
    if not isinstance(run, dict):
        return ""
    err = run.get("error") or run.get("last_error") or run.get("reason") or ""
    if isinstance(err, dict):
        err = err.get("message") or err.get("code") or json.dumps(err)
    return str(err)[:300]


def send(sid, limit):
    t0 = time.time()
    status, run = call("POST", "/wizard/hermes/v1/runs", {"session_id": sid, "input": MESSAGE},
                       headers={"Idempotency-Key": uuid.uuid4().hex})
    if status not in (200, 201, 202) or not isinstance(run, dict) or not run.get("run_id"):
        return {"verdict": "FAIL", "status": "", "run_id": "", "reply": "",
                "detail": f"the Agent Service did not take the message (HTTP {status}: {str(run)[:200]})"}
    rid, state = run["run_id"], {}
    while time.time() - t0 < limit:
        code, got = call("GET", f"/wizard/hermes/v1/runs/{rid}")
        if code == 200 and isinstance(got, dict):
            state = got
            if got.get("status") in ENDED:
                break
        time.sleep(3)
    rs = state.get("status") or "unknown"
    reply = ""
    for _ in range(10):   # the chat's list can trail the run's end by a moment
        reply = reply_after(sid)
        if reply or rs not in ("completed",):
            break
        time.sleep(2)
    took = round(time.time() - t0)
    out = {"status": rs, "run_id": rid, "reply": reply[:300], "seconds": took}
    if rs not in ENDED:
        return {**out, "verdict": "FAIL", "detail": f"run {rid} had not ended after {limit}s (status {rs})"}
    if rs != "completed":
        why = run_error(state) or "no reason given"
        return {**out, "verdict": "FAIL", "detail": f"run {rid} ended {rs} after {took}s: {why}"
                                                     f"{'; chat shows: ' + reply[:160] if reply else ''}"}
    if not reply:
        return {**out, "verdict": "FAIL", "detail": f"run {rid} completed in {took}s but the chat shows no reply"}
    if NOT_A_REPLY.search(reply):
        return {**out, "verdict": "FAIL", "detail": f"run {rid} answered with an error, not a reply: {reply[:200]}"}
    return {**out, "verdict": "PASS", "detail": f"replied in {took}s: {reply[:160]}"}


def main(argv):
    if argv[1:2] == ["brain-request"]:
        return brain_request()
    if argv[1:2] == ["send"] and len(argv) >= 3:
        print(json.dumps(send(argv[2], float(argv[3]) if len(argv) > 3 else 300)))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
