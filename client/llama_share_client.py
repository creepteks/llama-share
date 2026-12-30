#!/usr/bin/env python3
"""llama-share client: use the models of a LAN llama.cpp server next to Claude.

One file, Python 3.8+, standard library only. Works on Windows, macOS and Linux.

  setup URL     save the server address and API key, then print the Claude commands
  models        list the models the server offers
  chat MODEL .. send one prompt
  mcp           MCP server on stdio: gives your normal Claude a tool that asks local models
  claude        open a SEPARATE Claude Code session that runs on a local model

Nothing here edits your Claude settings. `mcp` never sees your Claude login. `claude` starts a
child process with its own configuration folder and with every ANTHROPIC_* / CLAUDE* variable
removed, so your existing gateway token or claude.ai login is not sent to the LAN server.
"""
import argparse
import getpass
import json
import os
import pathlib
import shutil
import subprocess
import sys
import threading
import urllib.error
import urllib.parse
import urllib.request

HOME = pathlib.Path(os.environ.get("LLAMA_SHARE_HOME") or pathlib.Path.home() / ".llama-share")
CONFIG = HOME / "client.json"
MCP_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]


class ClientError(Exception):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect would carry the API key to another address."""

    def redirect_request(self, *args, **kwargs):
        return None


# ProxyHandler({}): a LAN address must not go through a system or VPN proxy.
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)


def write_private(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    if os.name != "nt":
        os.chmod(str(path), 0o600)


def load_config():
    try:
        return json.loads(CONFIG.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise ClientError("Not set up yet. Run: python llama_share_client.py setup http://SERVER:8080")


def call(cfg, path, body=None, timeout=1800):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(cfg["url"] + path, data=data)
    if cfg["key"]:
        req.add_header("Authorization", "Bearer " + cfg["key"])
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with OPENER.open(req, timeout=timeout) as r:
            return json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        text = e.read().decode("utf-8", "replace")
        try:
            text = json.loads(text)["error"]["message"]
        except (ValueError, KeyError, TypeError):
            pass
        raise ClientError("The server answered %d: %s" % (e.code, text))
    except (urllib.error.URLError, OSError) as e:
        raise ClientError("Cannot reach %s: %s" % (cfg["url"], getattr(e, "reason", e)))


def list_models(cfg, timeout=15):
    return call(cfg, "/v1/models", timeout=timeout)["data"]


def describe(m):
    extra = ", also called " + ", ".join(m["aliases"]) if m.get("aliases") else ""
    return "%s (%s%s)" % (m["id"], m.get("status", {}).get("value", "?"), extra)


def ask(cfg, model, prompt, system=None, max_tokens=None, temperature=None):
    messages = [{"role": "system", "content": system}] if system else []
    body = {"model": model, "messages": messages + [{"role": "user", "content": prompt}]}
    # Left out unless asked for, so the settings saved for the model apply.
    if max_tokens is not None:
        body["max_tokens"] = max_tokens
    if temperature is not None:
        body["temperature"] = temperature
    choice = call(cfg, "/v1/chat/completions", body)["choices"][0]
    text = choice["message"].get("content") or ""
    if choice.get("finish_reason") == "length":
        text += "\n\n[The answer stopped at the token or context limit.]"
    return text


# --- MCP over stdio ---------------------------------------------------------

def mcp_tools(cfg):
    try:
        names = "Models: " + "; ".join(describe(m) for m in list_models(cfg, 5)) + "."
    except ClientError:
        names = "The server is not reachable right now; call list_local_models to try again."
    return [
        {"name": "list_local_models",
         "description": "List the models on the user's own llama.cpp server and whether each is loaded.",
         "inputSchema": {"type": "object", "additionalProperties": False}},
        {"name": "ask_local_model",
         "description": "Send one prompt to a model on the user's own llama.cpp server and return its answer. "
                        "Good for simple chores or when the user asks for a local model. The model sees only this "
                        "prompt, not the conversation or any files. " + names,
         "inputSchema": {"type": "object", "required": ["model", "prompt"], "additionalProperties": False,
                         "properties": {
                             "model": {"type": "string", "description": "Model name from list_local_models"},
                             "prompt": {"type": "string"},
                             "system": {"type": "string", "description": "Optional system prompt"},
                             "max_tokens": {"type": "integer", "minimum": 1},
                             "temperature": {"type": "number", "minimum": 0,
                                             "description": "Leave out to use the model's saved setting"}}}},
    ]


def mcp_handle(cfg, msg):
    method, params = msg.get("method"), msg.get("params") or {}
    if method == "initialize":
        asked = params.get("protocolVersion")
        return {"result": {"protocolVersion": asked if asked in MCP_VERSIONS else MCP_VERSIONS[0],
                           "capabilities": {"tools": {}},
                           "serverInfo": {"name": "llama-share", "version": "1.0.0"}}}
    if method == "ping":
        return {"result": {}}
    if method == "tools/list":
        return {"result": {"tools": mcp_tools(cfg)}}
    if method == "tools/call":
        name, a = params.get("name"), params.get("arguments") or {}
        try:
            if name == "list_local_models":
                text = "\n".join(describe(m) for m in list_models(cfg)) or "The server has no models yet."
            elif name == "ask_local_model":
                if not a.get("model") or not a.get("prompt"):
                    raise ClientError("Both model and prompt are needed.")
                text = ask(cfg, a["model"], a["prompt"], a.get("system"), a.get("max_tokens"), a.get("temperature"))
            else:
                return {"error": {"code": -32602, "message": "Unknown tool: %s" % name}}
            return {"result": {"content": [{"type": "text", "text": text}], "isError": False}}
        except Exception as e:
            return {"result": {"content": [{"type": "text", "text": str(e)}], "isError": True}}
    return {"error": {"code": -32601, "message": "Method not found: %s" % method}}


def cmd_mcp(_args):
    cfg = load_config()
    out, lock = sys.stdout.buffer, threading.Lock()

    def send(reply):
        with lock:
            out.write(json.dumps(reply).encode("utf-8") + b"\n")
            out.flush()

    def work(msg):
        send(dict({"jsonrpc": "2.0", "id": msg["id"]}, **mcp_handle(cfg, msg)))

    for line in sys.stdin.buffer:
        if not line.strip():
            continue
        try:
            msg = json.loads(line.decode("utf-8"))
        except ValueError:
            send({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}})
            continue
        if isinstance(msg, dict) and "method" in msg and msg.get("id") is not None:
            # One thread per request: a slow answer must not block pings.
            threading.Thread(target=work, args=(msg,), daemon=True).start()


# --- commands ---------------------------------------------------------------

def quote(s):
    return '"%s"' % s if " " in s else s


def cmd_setup(args):
    url = args.url.strip().rstrip("/")
    if "://" not in url:
        url = "http://" + url
    if url.endswith("/v1"):
        url = url[:-3]
    parts = urllib.parse.urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise ClientError("Give the server address, for example http://192.168.1.50:8080")
    key = "" if args.no_key else (args.key or os.environ.get("LLAMA_SHARE_KEY") or getpass.getpass(
        "API key (shown in the GUI under Connect; press Enter if the server needs none): "))
    cfg = {"url": url, "key": key.strip()}
    models = list_models(cfg)
    write_private(CONFIG, json.dumps(cfg, indent=2))
    me = str(pathlib.Path(__file__).resolve())
    py = sys.executable
    # PowerShell needs & before a quoted program path.
    run = ("& " if os.name == "nt" and " " in py else "") + quote(py)
    print("Connected. Saved in %s\n" % CONFIG)
    print("Models on %s:" % url)
    for m in models:
        print("  " + describe(m))
    print("\n1) Local models as a tool inside your normal Claude Code (keeps your model and login):\n")
    print("   claude mcp add --scope user llama-share -- %s %s mcp" % (quote(py), quote(me)))
    print("\n   For the Claude Desktop app: Settings > Developer > Edit Config, and add inside \"mcpServers\":\n")
    print('   "llama-share": ' + json.dumps({"command": py, "args": [me, "mcp"]}))
    print("\n2) A separate Claude Code session that runs entirely on a local model:\n")
    print("   %s %s claude --model %s" % (run, quote(me), models[0]["id"] if models else "MODEL"))


def cmd_models(_args):
    for m in list_models(load_config()):
        print(describe(m))


def cmd_chat(args):
    print(ask(load_config(), args.model, " ".join(args.prompt)))


def claude_environment(cfg, model, fast, context, base_env):
    """The child's environment and its settings file."""
    env = {k: v for k, v in base_env.items() if not k.upper().startswith(("ANTHROPIC_", "CLAUDE"))}
    ours = {
        "ANTHROPIC_BASE_URL": cfg["url"],
        # Claude Code asks for a login when this is empty; a server without a key ignores it.
        "ANTHROPIC_AUTH_TOKEN": cfg["key"] or "no-key",
        "ANTHROPIC_API_KEY": "",
        "ANTHROPIC_CUSTOM_HEADERS": "",
        "ANTHROPIC_MODEL": model,
        "ANTHROPIC_DEFAULT_OPUS_MODEL": model,
        "ANTHROPIC_DEFAULT_SONNET_MODEL": model,
        "ANTHROPIC_DEFAULT_FABLE_MODEL": model,
        "ANTHROPIC_DEFAULT_HAIKU_MODEL": fast,
        "CLAUDE_CODE_SUBAGENT_MODEL": model,
        "CLAUDE_CODE_MAX_CONTEXT_TOKENS": str(context),
        "CLAUDE_CODE_MAX_OUTPUT_TOKENS": str(max(1024, min(8192, context // 4))),
        "CLAUDE_CODE_ATTRIBUTION_HEADER": "0",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "API_TIMEOUT_MS": "3000000",
    }
    env.update(ours)
    env["CLAUDE_CONFIG_DIR"] = str(HOME / "claude-config")
    host = urllib.parse.urlsplit(cfg["url"]).hostname
    for name in ("NO_PROXY", "no_proxy"):
        env[name] = ",".join(x for x in (base_env.get(name), host) if x)
    # Also passed with --settings, because a project's own settings file outranks variables.
    return env, {"env": ours}


def cmd_claude(args):
    cfg = load_config()
    exe = shutil.which("claude")
    if not exe:
        raise ClientError("The claude command was not found on PATH.")
    names = set()
    for m in list_models(cfg):
        names.update([m["id"]] + list(m.get("aliases") or []))
    fast = args.fast or args.model
    for n in (args.model, fast):
        if n not in names:
            raise ClientError("The server has no model '%s'. It has: %s" % (n, ", ".join(sorted(names)) or "none"))
    print("Loading %s ..." % args.model, file=sys.stderr)
    props = call(cfg, "/props?model=" + urllib.parse.quote(args.model, safe=""))
    context = int(props["default_generation_settings"]["n_ctx"])
    if context < 32000:
        print("Warning: %s has a context of %d tokens per request. Claude Code's own instructions need roughly "
              "20000-30000; set 32768 or more in the GUI." % (args.model, context), file=sys.stderr)
    env, settings = claude_environment(cfg, args.model, fast, context, os.environ)
    path = HOME / "claude-config" / "llama-share-settings.json"
    write_private(path, json.dumps(settings, indent=2))
    rest = args.args[1:] if args.args[:1] == ["--"] else args.args
    sys.exit(subprocess.call([exe, "--settings", str(path)] + rest, env=env))


def main():
    for s in (sys.stdout, sys.stderr):
        if hasattr(s, "reconfigure"):
            s.reconfigure(encoding="utf-8", errors="replace")
    p = argparse.ArgumentParser(description="Use a LAN llama.cpp server next to Claude.")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("setup", help="save server address and API key")
    s.add_argument("url")
    g = s.add_mutually_exclusive_group()
    g.add_argument("--key", help="API key; asked for when left out")
    g.add_argument("--no-key", action="store_true", help="the server runs without security and needs no key")
    s.set_defaults(run=cmd_setup)
    sub.add_parser("models", help="list models").set_defaults(run=cmd_models)
    s = sub.add_parser("chat", help="send one prompt")
    s.add_argument("model")
    s.add_argument("prompt", nargs="+")
    s.set_defaults(run=cmd_chat)
    sub.add_parser("mcp", help="MCP server on stdio (Claude starts this)").set_defaults(run=cmd_mcp)
    s = sub.add_parser("claude", help="separate Claude Code session on a local model")
    s.add_argument("--model", required=True, help="main model")
    s.add_argument("--fast", help="model for small background tasks (default: same)")
    s.add_argument("args", nargs=argparse.REMAINDER, help="after --: passed on to claude")
    s.set_defaults(run=cmd_claude)
    args = p.parse_args()
    try:
        args.run(args)
    except ClientError as e:
        sys.exit("Error: %s" % e)
    except KeyboardInterrupt:
        sys.exit(130)


if __name__ == "__main__":
    main()
