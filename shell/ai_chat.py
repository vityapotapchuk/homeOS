"""OpenRouter streaming adapter for authenticated HomeOS handlers."""
import getpass
import json
import os
from pathlib import Path
import tempfile
import threading
import urllib.error
import urllib.request

MODEL = "cognitivecomputations/dolphin-mistral-24b-venice-edition"
URL = "https://openrouter.ai/api/v1/chat/completions"
KEY = Path(os.getenv("XDG_CONFIG_HOME") or Path.home() / ".config") / "homeos/openrouter.key"
slots = threading.BoundedSemaphore(2)


def configure():
    key = getpass.getpass("OpenRouter API key (hidden): ").strip()
    if not key.startswith("sk-or-") or not key.isprintable() or not key.isascii():
        raise SystemExit("Invalid OpenRouter key")
    KEY.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=KEY.parent, delete=False, mode="w") as f:
        f.write(key)
    os.replace(f.name, KEY)
    print("Saved. Reopen AI Chat.")


def payload(body):
    messages = body.get("messages")
    temp, limit = body.get("temperature"), body.get("max_tokens")
    if not isinstance(messages, list) or not 1 <= len(messages) <= 41:
        raise ValueError
    if type(temp) not in (int, float) or not 0 <= temp <= 2 or type(limit) is not int or not 1 <= limit <= 4096:
        raise ValueError
    clean = []
    for i, m in enumerate(messages):
        if not isinstance(m, dict) or m.get("role") not in (("system", "user") if not i else ("user", "assistant")):
            raise ValueError
        s = m.get("content")
        if not isinstance(s, str) or not s.strip():
            raise ValueError
        clean.append(dict(role=m["role"], content=s))
    if clean[-1]["role"] != "user":
        raise ValueError
    return dict(model=MODEL, messages=clean, temperature=temp, max_tokens=limit, stream=True)


def events(body):
    try:
        data = payload(body)
    except ValueError:
        yield {"error": "Invalid chat settings or messages."}
        return
    try:
        key = KEY.read_text().strip()
    except OSError:
        yield {"error": "Set up OpenRouter in the Pi terminal with python3 /opt/homeos/shell/ai_chat.py"}
        return
    req = urllib.request.Request(URL, json.dumps(data).encode(), {
        "Authorization": "Bearer " + key, "Content-Type": "application/json"})
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *args):
            return None
    try:
        with urllib.request.build_opener(NoRedirect).open(req, timeout=75) as response:
            for line in response:
                if not line.startswith(b"data:"):
                    continue
                raw = line[5:].strip()
                if raw == b"[DONE]":
                    yield {"done": True}
                    return
                part = json.loads(raw)
                choice = (part.get("choices") or [{}])[0]
                if part.get("error") or choice.get("finish_reason") == "error":
                    break
                delta = choice.get("delta") or {}
                if delta.get("content"):
                    yield {"text": delta["content"]}
                if choice.get("finish_reason") == "length":
                    yield {"limited": True}
                if part.get("usage"):
                    usage = part["usage"]
                    yield {"tokens": usage.get("total_tokens"), "cost": usage.get("cost")}
    except urllib.error.HTTPError as e:
        e.close()
        yield {"error": {401: "Check your OpenRouter key.", 402: "Check OpenRouter credits.",
                         429: "Rate limited. Try later.", 400: "Check context length and settings."}
               .get(e.code, "OpenRouter HTTP %d" % e.code)}
        return
    except Exception:
        pass  # Never forward provider bodies or credentials.
    yield {"error": "Stream interrupted. Check the connection and model availability."}


def serve(handler, body):
    handler.close_connection = True
    handler.send_response(200)
    handler.send_header("Content-Type", "application/x-ndjson")
    handler.send_header("Cache-Control", "no-store")
    handler.send_header("Connection", "close")
    handler.end_headers()
    acquired = slots.acquire(False)
    try:
        for item in events(body) if acquired else [{"error": "Chat busy. Try again shortly."}]:
            handler.wfile.write(json.dumps(item).encode() + b"\n")
            handler.wfile.flush()
    except OSError:
        pass
    finally:
        if acquired:
            slots.release()


if __name__ == "__main__":
    configure()
