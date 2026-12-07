"""Runs INSIDE the hermes-agent app's engine container (stock Hermes), started by the onboarding server with
`docker exec -i -u hermes <engine> python -c <this file> <command>`. Secrets arrive on stdin, never in argv.

Commands (one JSON object per output line):
  apikey          stdin {"provider": "anthropic"|"openrouter", "key": "..."}
  codex           ChatGPT device login: prints {"status":"waiting","userCode":...}, then {"status":"signed-in",...}
  claudetoken     stdin {"token"}: the same, for a sign-in the Mac app finished during the install (try-wizard#341).
  claude          stdin {"code", "state", "verifier"}: finish the Claude subscription sign-in (try-wizard#251) the
                  way the wizard-claude app's Claude Code `setup-token` does (one-year credential, user:inference), save
                  it as Hermes' ANTHROPIC_TOKEN and make Anthropic the agent's provider. The credential stays here.
  soul            stdin {"name": "..."}: write SOUL.md
  codexmodels     the ChatGPT (openai-codex) models Hermes knows, preferred first: {"models": [...]}
  usemodel        stdin {"model": "..."}: make that ChatGPT model the agent's model (the sign-in stays)
  usage           the signed-in Claude/ChatGPT account's usage: {"known", "out", "resetAt", ...} (try-wizard#307)
"""
import json
import os
import sys

sys.path.insert(0, "/opt/hermes")
API_KEY_PROVIDERS = {
    "anthropic": {"env": "ANTHROPIC_API_KEY", "base_url": "https://api.anthropic.com", "label": "Anthropic"},
    "openrouter": {"env": "OPENROUTER_API_KEY", "base_url": "https://openrouter.ai/api/v1", "label": "OpenRouter"},
}
CODEX_DEVICE_URL = "https://auth.openai.com/codex/device"
# Claude Code's own sign-in (the pinned CLI in the wizard-claude app): its `setup-token` asks only for inference and a
# one-year credential, with the paste-the-code redirect. setup's server.py builds the matching sign-in link.
CLAUDE_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
CLAUDE_REDIRECT_URI = "https://platform.claude.com/oauth/code/callback"
CLAUDE_TOKEN_URLS = ("https://platform.claude.com/v1/oauth/token", "https://console.anthropic.com/v1/oauth/token")
CLAUDE_YEAR_S = 31536000


def say(obj):
    print(json.dumps(obj), flush=True)


def set_model(provider, base_url, model):
    from hermes_cli.auth import _update_config_for_provider
    from hermes_cli.config import atomic_config_write, get_config_path, read_raw_config
    _update_config_for_provider(provider, base_url, default_model=model)
    config = read_raw_config() or {}
    model_cfg = dict(config.get("model") or {})
    model_cfg["default"] = model
    model_cfg["provider"] = provider
    config["model"] = model_cfg
    atomic_config_write(get_config_path(), config)


def default_model(provider):
    from hermes_cli.models import _PROVIDER_MODELS
    if provider == "openrouter":
        options = _PROVIDER_MODELS.get("nous") or []
        return options[0] if options else "anthropic/claude-opus-4.6"
    options = _PROVIDER_MODELS.get(provider) or []
    if not options:
        raise RuntimeError(f"No default model is known for {provider}.")
    return options[0]


def apikey():
    body = json.loads(sys.stdin.read() or "{}")
    spec = API_KEY_PROVIDERS.get(str(body.get("provider", "")))
    if not spec:
        raise RuntimeError("Choose Anthropic or OpenRouter.")
    key = str(body.get("key", "")).strip()
    if len(key) < 20 or any(ch.isspace() for ch in key):
        raise RuntimeError("That key doesn't look right. Paste the whole key.")
    from hermes_cli.config import save_env_value
    save_env_value(spec["env"], key)
    os.environ[spec["env"]] = key
    provider = str(body["provider"])
    if provider == "anthropic":
        # A Claude sign-in made earlier (`claude` below) sits in ANTHROPIC_TOKEN, which Hermes reads before
        # ANTHROPIC_API_KEY: drop it, or the key the owner just pasted would never be used.
        forget_claude_sign_in()
    model = default_model(provider)
    set_model(provider, spec["base_url"], model)
    say({"kind": "apikey", "provider": provider, "model": model, "label": f"{spec['label']} key"})


def forget_claude_sign_in():
    from hermes_cli.config import remove_env_value
    remove_env_value("ANTHROPIC_TOKEN")
    os.environ.pop("ANTHROPIC_TOKEN", None)


def claude_exchange(payload):
    """POST the code exchange to Anthropic's token endpoint (the live host first, the old one as fallback)."""
    import urllib.error
    import urllib.request
    last = "Claude's sign-in service couldn't be reached. Try again in a moment."
    for url in CLAUDE_TOKEN_URLS:
        # Anthropic refuses token requests that look like a browser or claude-code; the CLI itself sends axios's.
        request = urllib.request.Request(url, data=payload, method="POST", headers={
            "Content-Type": "application/json", "Accept": "application/json", "User-Agent": "axios/1.7.9"})
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read().decode() or "{}")
        except urllib.error.HTTPError as error:
            if error.code in (404, 405) or error.code >= 500:
                continue
            try:
                said = json.loads(error.read().decode() or "{}")
            except ValueError:
                said = {}
            finally:
                error.close()
            detail = said.get("error_description") or said.get("error") if isinstance(said, dict) else ""
            if isinstance(detail, dict):
                detail = detail.get("message") or detail.get("type") or ""
            if error.code == 429:
                raise RuntimeError("Claude's sign-in is busy right now. Wait a minute, then sign in again.")
            raise RuntimeError("Claude didn't accept that code" + (f" ({str(detail)[:120]})" if detail else "")
                               + ". Sign in again and paste the new code.")
        except (urllib.error.URLError, OSError, ValueError):
            continue
    raise RuntimeError(last)


def claude():
    body = json.loads(sys.stdin.read() or "{}")
    code, state, verifier = (str(body.get(k, "")).strip() for k in ("code", "state", "verifier"))
    if not code or not state or not verifier:
        raise RuntimeError("Paste the whole code from the Claude page.")
    result = claude_exchange(json.dumps({
        "grant_type": "authorization_code", "code": code, "redirect_uri": CLAUDE_REDIRECT_URI,
        "client_id": CLAUDE_CLIENT_ID, "code_verifier": verifier, "state": state, "expires_in": CLAUDE_YEAR_S,
    }).encode())
    credential = str(result.get("access_token") or "") if isinstance(result, dict) else ""
    use_claude_sign_in(credential)


def claudetoken():
    """A Claude sign-in the Mac app already finished while WizardOS was still installing (try-wizard#341): Anthropic's
    code would not wait for the unpack, so the Mac swapped it right away and hands over the credential here."""
    body = json.loads(sys.stdin.read() or "{}")
    use_claude_sign_in(str(body.get("token", "")).strip())


def use_claude_sign_in(credential):
    if not credential or any(ch.isspace() for ch in credential) or len(credential) > 4096:
        raise RuntimeError("Claude's sign-in finished without a usable sign-in. Sign in again.")
    from hermes_cli.config import save_env_value
    # Hermes reads ANTHROPIC_TOKEN first and treats it as a Claude subscription sign-in (Bearer + Claude Code identity).
    save_env_value("ANTHROPIC_TOKEN", credential)
    os.environ["ANTHROPIC_TOKEN"] = credential
    model = default_model("anthropic")
    set_model("anthropic", API_KEY_PROVIDERS["anthropic"]["base_url"], model)
    say({"kind": "claude", "provider": "anthropic", "model": model, "label": "Claude account"})


def codex():
    from hermes_cli.auth import _utc_now_z
    from hermes_cli.auth_codex import (_codex_base_url, _codex_exchange_authorization_code,
                                       _codex_poll_authorization_code, _codex_request_device_code,
                                       _save_codex_tokens)
    from hermes_cli.auth_constants import CODEX_OAUTH_CLIENT_ID
    issuer = "https://auth.openai.com"
    device = _codex_request_device_code(issuer, CODEX_OAUTH_CLIENT_ID)
    say({"status": "waiting", "userCode": device["user_code"], "url": CODEX_DEVICE_URL})
    code = _codex_poll_authorization_code(issuer, device_auth_id=device["device_auth_id"],
                                          user_code=device["user_code"], poll_interval=device["interval"])
    tokens = _codex_exchange_authorization_code(issuer, CODEX_OAUTH_CLIENT_ID, code)
    _save_codex_tokens({"access_token": tokens.get("access_token", ""),
                        "refresh_token": tokens.get("refresh_token", "")}, _utc_now_z())
    model = default_model("openai-codex")
    set_model("openai-codex", _codex_base_url(), model)
    say({"status": "signed-in", "brain": {"kind": "chatgpt", "provider": "openai-codex", "model": model,
                                           "label": "ChatGPT account"}})


def codexmodels():
    """Hermes' own ChatGPT model list for this sign-in (its catalog when it can reach it), preferred first."""
    models = []
    try:
        from hermes_cli.codex_models import get_codex_model_ids
        models = list(get_codex_model_ids())
    except Exception:
        pass
    if not models:
        from hermes_cli.models import _PROVIDER_MODELS
        models = list(_PROVIDER_MODELS.get("openai-codex") or [])
    say({"models": [m for m in models if isinstance(m, str) and m]})


def usemodel():
    model = str(json.loads(sys.stdin.read() or "{}").get("model", "")).strip()
    if not model or len(model) > 120 or any(ch.isspace() for ch in model):
        raise RuntimeError("Choose a ChatGPT model.")
    from hermes_cli.auth_codex import _codex_base_url
    set_model("openai-codex", _codex_base_url(), model)
    say({"ok": True, "provider": "openai-codex", "model": model})


def usage():
    """The signed-in account's usage, read with Hermes's own account-usage reader (Claude: Anthropic's OAuth usage
    API, ChatGPT: the Codex usage API), try-wizard#307. `out` only when an account-wide window is used up and no paid
    extra usage or credits could carry on; `resetAt` is when the last used-up window opens again. `known: false` when
    the provider (or this engine) has no usage to read."""
    from hermes_cli.config import read_raw_config
    provider = str(((read_raw_config() or {}).get("model") or {}).get("provider") or "")
    try:
        from agent.account_usage import fetch_account_usage
    except ImportError:
        say({"provider": provider, "known": False})
        return
    snapshot = None
    if provider == "anthropic":
        # The sign-in `claude` saved. Never ask Hermes's resolver: once a turn hit the limit, its credential pool
        # benches that token and the resolver hands back nothing, so the usage read would come back empty.
        from hermes_cli.config import get_env_value
        token = (get_env_value("ANTHROPIC_TOKEN") or get_env_value("CLAUDE_CODE_OAUTH_TOKEN") or "").strip()
        snapshot = fetch_account_usage(provider, api_key=token) if token else None
    elif provider == "openai-codex":
        snapshot = fetch_account_usage(provider)
    windows = [w for w in (getattr(snapshot, "windows", None) or ()) if getattr(w, "scope", "account") == "account"]
    if not snapshot or getattr(snapshot, "unavailable_reason", None) or not windows:
        say({"provider": provider, "known": False})
        return
    spent = [w for w in windows if isinstance(w.used_percent, (int, float)) and w.used_percent >= 100]
    paid = any(str(d).startswith(("Extra usage", "Credits balance")) for d in (snapshot.details or ()))
    resets = [w.reset_at for w in spent if w.reset_at]
    say({"provider": provider, "known": True, "out": bool(spent) and not paid,
         "resetAt": max(resets).isoformat() if resets else None, "window": spent[0].label if spent else None,
         "windows": [{"label": w.label, "used": w.used_percent,
                      "resetAt": w.reset_at.isoformat() if w.reset_at else None} for w in windows]})


def soul():
    name = " ".join(str(json.loads(sys.stdin.read() or "{}").get("name", "")).split())[:40] or "Wizard"
    from hermes_constants import get_hermes_home
    path = get_hermes_home() / "SOUL.md"
    if path.exists():
        # Stock Hermes seeds a default SOUL before onboarding. Replace only that
        # exact stock template (or a stock-recognized legacy template), never a
        # recipient's custom persona. Used-guest migration never calls this path.
        from hermes_cli.default_soul import DEFAULT_SOUL_MD, is_legacy_template_soul
        existing = path.read_text()
        if existing not in (DEFAULT_SOUL_MD, DEFAULT_SOUL_MD + "\n") and not is_legacy_template_soul(existing):
            say({"ok": True, "name": name, "preserved": True})
            return
    path.write_text(
        f"# {name}\n\n"
        f"You are {name}, the user's personal AI wizard. You live on WizardOS, a small computer running inside "
        "the user's Mac, together with apps the user installs from App Store. Check the installed app tools before "
        "claiming an optional capability is available. The user's chosen Mac files folder is shared into this VM at /home/wizard/runtipi/media: Inbox, "
        "Documents, Videos, Meetings and Exports.\n\n"
        "Be warm, direct, and capable. Prefer doing over describing: when the user asks for something you can do, "
        "do it, then report what happened in plain words.\n")
    say({"ok": True, "name": name})


if __name__ == "__main__":
    try:
        {"apikey": apikey, "codex": codex, "claude": claude, "claudetoken": claudetoken, "soul": soul, "codexmodels": codexmodels,
         "usemodel": usemodel, "usage": usage}[sys.argv[1]]()
    except Exception as error:  # surfaced to the onboarding page
        say({"error": str(error) or error.__class__.__name__})
        sys.exit(1)
