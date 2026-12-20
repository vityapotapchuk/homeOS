#!/bin/bash
# Run as the HomeOS user over SSH, outside the HomeOS web terminal.
set -euo pipefail
cd /opt/homeos
owner=$(systemctl show -p User --value homeos-web.service)
if [[ "$owner" != "$(id -un)" || $EUID == 0 ]]; then
  echo "Run as the HomeOS web service user ($owner), without sudo." >&2
  exit 1
fi
systemctl is-active --quiet homeos-web.service || { echo 'HomeOS web is not running'; exit 1; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cat >"$work/change.patch" <<'PATCH'
diff --git a/shell/ai_chat.py b/shell/ai_chat.py
new file mode 100644
index 0000000..42673ff
--- /dev/null
+++ b/shell/ai_chat.py
@@ -0,0 +1,116 @@
+"""OpenRouter streaming adapter for authenticated HomeOS handlers."""
+import getpass
+import json
+import os
+from pathlib import Path
+import tempfile
+import threading
+import urllib.error
+import urllib.request
+
+MODEL = "cognitivecomputations/dolphin-mistral-24b-venice-edition"
+URL = "https://openrouter.ai/api/v1/chat/completions"
+KEY = Path(os.getenv("XDG_CONFIG_HOME") or Path.home() / ".config") / "homeos/openrouter.key"
+slots = threading.BoundedSemaphore(2)
+
+
+def configure():
+    key = getpass.getpass("OpenRouter API key (hidden): ").strip()
+    if not key.startswith("sk-or-") or not key.isprintable() or not key.isascii():
+        raise SystemExit("Invalid OpenRouter key")
+    KEY.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
+    with tempfile.NamedTemporaryFile(dir=KEY.parent, delete=False, mode="w") as f:
+        f.write(key)
+    os.replace(f.name, KEY)
+    print("Saved. Reopen AI Chat.")
+
+
+def payload(body):
+    messages = body.get("messages")
+    temp, limit = body.get("temperature"), body.get("max_tokens")
+    if not isinstance(messages, list) or not 1 <= len(messages) <= 41:
+        raise ValueError
+    if type(temp) not in (int, float) or not 0 <= temp <= 2 or type(limit) is not int or not 1 <= limit <= 4096:
+        raise ValueError
+    clean = []
+    for i, m in enumerate(messages):
+        if not isinstance(m, dict) or m.get("role") not in (("system", "user") if not i else ("user", "assistant")):
+            raise ValueError
+        s = m.get("content")
+        if not isinstance(s, str) or not s.strip():
+            raise ValueError
+        clean.append(dict(role=m["role"], content=s))
+    if clean[-1]["role"] != "user":
+        raise ValueError
+    return dict(model=MODEL, messages=clean, temperature=temp, max_tokens=limit, stream=True)
+
+
+def events(body):
+    try:
+        data = payload(body)
+    except ValueError:
+        yield {"error": "Invalid chat settings or messages."}
+        return
+    try:
+        key = KEY.read_text().strip()
+    except OSError:
+        yield {"error": "Set up OpenRouter in the Pi terminal with python3 /opt/homeos/shell/ai_chat.py"}
+        return
+    req = urllib.request.Request(URL, json.dumps(data).encode(), {
+        "Authorization": "Bearer " + key, "Content-Type": "application/json"})
+    class NoRedirect(urllib.request.HTTPRedirectHandler):
+        def redirect_request(self, *args):
+            return None
+    try:
+        with urllib.request.build_opener(NoRedirect).open(req, timeout=75) as response:
+            for line in response:
+                if not line.startswith(b"data:"):
+                    continue
+                raw = line[5:].strip()
+                if raw == b"[DONE]":
+                    yield {"done": True}
+                    return
+                part = json.loads(raw)
+                choice = (part.get("choices") or [{}])[0]
+                if part.get("error") or choice.get("finish_reason") == "error":
+                    break
+                delta = choice.get("delta") or {}
+                if delta.get("content"):
+                    yield {"text": delta["content"]}
+                if choice.get("finish_reason") == "length":
+                    yield {"limited": True}
+                if part.get("usage"):
+                    usage = part["usage"]
+                    yield {"tokens": usage.get("total_tokens"), "cost": usage.get("cost")}
+    except urllib.error.HTTPError as e:
+        e.close()
+        yield {"error": {401: "Check your OpenRouter key.", 402: "Check OpenRouter credits.",
+                         429: "Rate limited. Try later.", 400: "Check context length and settings."}
+               .get(e.code, "OpenRouter HTTP %d" % e.code)}
+        return
+    except Exception:
+        pass  # Never forward provider bodies or credentials.
+    yield {"error": "Stream interrupted. Check the connection and model availability."}
+
+
+def serve(handler, body):
+    handler.close_connection = True
+    handler.send_response(200)
+    handler.send_header("Content-Type", "application/x-ndjson")
+    handler.send_header("Cache-Control", "no-store")
+    handler.send_header("Connection", "close")
+    handler.end_headers()
+    acquired = slots.acquire(False)
+    try:
+        for item in events(body) if acquired else [{"error": "Chat busy. Try again shortly."}]:
+            handler.wfile.write(json.dumps(item).encode() + b"\n")
+            handler.wfile.flush()
+    except OSError:
+        pass
+    finally:
+        if acquired:
+            slots.release()
+
+
+if __name__ == "__main__":
+    configure()
diff --git a/shell/sysapi.py b/shell/sysapi.py
index f9d4bfe..88bb1dd 100644
--- a/shell/sysapi.py
+++ b/shell/sysapi.py
@@ -651,6 +651,9 @@ class Server:
                         raise ValueError
                 except ValueError:
                     return self._send(400, {"error": "bad json"})
+                if url.path == "/api/ai/chat":
+                    import ai_chat
+                    return ai_chat.serve(self, body)
                 try:
                     res = srv.api_post(url.path, body)
                 except Exception as e:
diff --git a/shell/ui/chat.css b/shell/ui/chat.css
new file mode 100644
index 0000000..33a6e3b
--- /dev/null
+++ b/shell/ui/chat.css
@@ -0,0 +1,47 @@
+#ai-box { width:min(100%, 800px); margin:auto; padding:8px 16px 16px; display:flex; flex-direction:column; flex:1; min-height:0; gap:10px; }
+#ai-box details { background:var(--md-surface-container); padding:12px 16px; border-radius:18px; overflow:auto; max-height:45%; flex-shrink:0; }
+#ai-box summary { cursor:pointer; color:var(--md-primary); font-weight:600; }
+#ai-box label { display:block; margin-top:10px; }
+#ai-log { overflow:auto; flex:1; min-height:0; }
+#ai-log:empty::before { content:"Messages go to OpenRouter and Venice. History stays in this tab until you clear or reload it."; display:block; margin:8vh auto; max-width:32ch; text-align:center; line-height:1.6; opacity:.75; }
+#ai-log p { width:fit-content; max-width:93%; padding:12px 16px; margin:8px 0; background:var(--md-surface-container); border-radius:20px 20px 20px 4px; white-space:pre-wrap; overflow-wrap:anywhere; user-select:text; line-height:1.5; }
+#ai-log .user { margin-left:auto; background:var(--md-primary-container); color:var(--md-on-primary-container); border-radius:20px 20px 4px; }
+#ai-form { display:flex; gap:8px; align-items:center; }
+#ai-box textarea { display:block; width:100%; min-width:0; border:1px solid var(--md-outline); border-radius:18px; padding:12px; font:inherit; font-size:16px; resize:none; background:var(--md-surface); color:inherit; user-select:text; }
+#ai-status { overflow-wrap:anywhere; }
+
+/* Keep the composer inside the visible screen, clear of the floating dock. */
+#app-ai {
+  box-sizing:border-box;
+  top:var(--ai-top, 0px);
+  height:var(--ai-height, 100dvh);
+  bottom:auto;
+  padding-bottom:var(--dock-space, 104px);
+  overflow:hidden;
+}
+#app-ai .panel-head { flex:none; }
+#ai-clear { margin-left:auto; }
+#ai-box { box-sizing:border-box; min-width:0; margin:0 auto; overflow:auto; }
+#ai-log { overscroll-behavior:contain; }
+#ai-form { flex:none; min-width:0; }
+#ai-text { flex:1 1 0%; box-sizing:border-box; }
+#ai-send { flex:none; }
+#ai-status { max-height:3.6em; overflow:auto; flex:none; }
+#ai-status:empty { display:none; }
+#ai-box input, #ai-box select { max-width:100%; }
+@media (max-width:760px), (max-height:520px) {
+  #app-ai .panel-head { padding:6px 12px; gap:8px; min-height:56px; }
+  #app-ai .panel-head h1 { font-size:21px; line-height:1.2; }
+  #app-ai .btn { min-width:0; min-height:44px; height:44px; padding:0 16px; font-size:16px; }
+  #ai-box { gap:8px; padding:4px 12px 12px; }
+  #ai-box details { padding:11px 14px; border-radius:16px; }
+  #ai-form textarea { height:52px; padding:13px 14px; line-height:24px; border-radius:20px; }
+  #ai-log:empty::before { margin:5vh auto; font-size:14px; }
+}
+#app-ai.ai-keyboard { padding-bottom:0; right:0; }
+body.ai-typing #dock { display:none; }
+#app-ai.ai-keyboard #ai-box { padding-bottom:8px; }
+#app-ai.ai-short .panel-head { display:none; }
+#app-ai.ai-short #ai-box details:not([open]) { display:none; }
+#app-ai.ai-short #ai-box details[open] { max-height:100%; }
+#app-ai.ai-short #ai-box:has(details[open]) > :not(details) { display:none; }
diff --git a/shell/ui/chat.js b/shell/ui/chat.js
new file mode 100644
index 0000000..f626104
--- /dev/null
+++ b/shell/ui/chat.js
@@ -0,0 +1,105 @@
+"use strict";
+(() => {
+  const log = $("ai-log"), input = $("ai-text"), status = $("ai-status");
+  const history = [];
+  let active;
+  $("ai-back").onclick = () => closePanel($("app-ai"));
+  $("ai-temp").oninput = e => { $("ai-value").value = e.target.value; };
+  $("ai-clear").onclick = () => {
+    history.length = 0;
+    log.replaceChildren();
+    input.value = status.textContent = "";
+  };
+  input.onkeydown = e => {
+    if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
+      e.preventDefault();
+      if (!active) $("ai-form").requestSubmit();
+    }
+  };
+  $("ai-form").onsubmit = async e => {
+    e.preventDefault();
+    if (active) return active.abort();
+    const content = input.value.trim();
+    if (!content) return;
+    const user = {role:"user", content};
+    const messages = history.slice(-38).concat(user);
+    const system = $("ai-system").value.trim();
+    if (system) messages.unshift({role:"system", content:system});
+    const body = JSON.stringify({messages, temperature:+$("ai-temp").value, max_tokens:+$("ai-limit").value});
+    if (new Blob([body]).size > 65536) {
+      status.textContent = "Conversation too long. Clear the chat or shorten the prompt.";
+      return;
+    }
+    const question = el("p","user",content), answer = el("p","assistant","…");
+    log.append(question, answer);
+    log.scrollTop = log.scrollHeight;
+    active = new AbortController();
+    $("ai-send").textContent = "Stop";
+    input.disabled = $("ai-clear").disabled = true;
+    status.textContent = "Connecting…";
+    let result = "", buffer = "", finished = false, usage = "", limited = false;
+    try {
+      const res = await fetch("/api/ai/chat", {
+        method:"POST", body, signal:active.signal,
+        headers:{"X-HomeOS-Token":TOKEN, "Content-Type":"application/json"}
+      });
+      if (!res.ok) throw Error(res.status === 403 ? "Enable password protection or sign in again." : "HomeOS HTTP " + res.status);
+      const reader = res.body.getReader(), decoder = new TextDecoder();
+      while (!finished) {
+        const chunk = await reader.read();
+        if (chunk.done) throw Error("Connection interrupted.");
+        buffer += decoder.decode(chunk.value, {stream:true});
+        const lines = buffer.split("\n");
+        buffer = lines.pop();
+        for (const line of lines) {
+          const item = JSON.parse(line);
+          if (item.error) throw Error(item.error);
+          if (item.text) {
+            const follow = log.scrollHeight - log.scrollTop - log.clientHeight < 70;
+            result += item.text;
+            answer.textContent = result;
+            if (follow) log.scrollTop = log.scrollHeight;
+            status.textContent = "Generating…";
+          }
+          if (item.tokens) usage = item.tokens + " tokens" + (typeof item.cost === "number" ? " · $" + item.cost.toFixed(6) : "");
+          if (item.limited) limited = true;
+          if (item.done) finished = true;
+        }
+      }
+      if (!result.trim()) throw Error("Empty reply.");
+      history.push(user, {role:"assistant",content:result});
+      input.value = "";
+      status.textContent = [usage, limited && "Token limit reached", history.length > 38 && "Last 19 turns used"].filter(Boolean).join(" · ");
+    } catch (err) {
+      question.remove();
+      answer.remove();
+      status.textContent = active.signal.aborted ? "Stopped." : err.message;
+    } finally {
+      active = null;
+      input.disabled = $("ai-clear").disabled = false;
+      $("ai-send").textContent = "Send";
+      if (!$("app-ai").hidden) input.focus();
+    }
+  };
+})();
+
+// Mobile Safari resizes the visual viewport when the keyboard opens.
+(() => {
+  const panel = document.getElementById("app-ai");
+  const viewport = window.visualViewport;
+  if (!viewport || !panel) return;
+  function fitChat() {
+    const open = !panel.hidden;
+    const typing = open && window.innerHeight - viewport.height > 80;
+    document.body.classList.toggle("ai-typing", typing);
+    panel.classList.toggle("ai-keyboard", typing);
+    panel.classList.toggle("ai-short", typing && viewport.height < 260);
+    if (!open) return;
+    panel.style.setProperty("--ai-height", viewport.height + "px");
+    panel.style.setProperty("--ai-top", viewport.offsetTop + "px");
+  }
+  new MutationObserver(fitChat).observe(panel, {attributes:true, attributeFilter:["hidden"]});
+  viewport.addEventListener("resize", fitChat);
+  viewport.addEventListener("scroll", fitChat);
+  fitChat();
+})();
diff --git a/shell/ui/index.html b/shell/ui/index.html
index e3c8b7f..9d5abc8 100644
--- a/shell/ui/index.html
+++ b/shell/ui/index.html
@@ -8,6 +8,7 @@
 <title>HomeOS</title>
 <link rel="icon" href="data:,">
 <link rel="stylesheet" href="style.css">
+<link rel="stylesheet" href="chat.css">
 </head>
 <body>
 <!-- Icons: Material Symbols (Rounded), Apache License 2.0 - see vendor/MATERIAL-SYMBOLS-LICENSE.txt -->
@@ -360,6 +361,27 @@
   </div>
 </section>
 
+<section class="panel" id="app-ai" hidden aria-label="AI Chat">
+  <header class="panel-head">
+    <button class="round" id="ai-back" aria-label="Back"><svg viewBox="0 0 24 24"><use href="#i-back"/></svg></button>
+    <h1>AI Chat</h1>
+    <button class="btn tonal" id="ai-clear">Clear</button>
+  </header>
+  <div id="ai-box">
+    <details>
+      <summary>Venice Uncensored · 24B</summary>
+      <label>System prompt<textarea id="ai-system" rows="2" maxlength="3000">Ти — Dude. Відповідай мовою користувача.</textarea></label>
+      <label>Temperature <output id="ai-value">0.7</output> <input type="range" id="ai-temp" min="0" max="2" step="0.1" value="0.7"></label>
+      <label>Max tokens <select id="ai-limit"><option>512</option><option selected>1024</option><option>2048</option><option>4096</option></select></label>
+    </details>
+    <div id="ai-log" role="log"></div>
+    <small id="ai-status" role="status"></small>
+    <form id="ai-form">
+      <textarea rows="2" id="ai-text" aria-label="Message" placeholder="Message Dude…" maxlength="8000"></textarea>
+      <button class="btn" id="ai-send">Send</button>
+    </form>
+  </div>
+</section>
 <section class="panel" id="app-radio" hidden aria-label="Radio">
   <header class="panel-head">
     <button class="round" id="radio-back" aria-label="Back"><svg viewBox="0 0 24 24"><use href="#i-back"/></svg></button>
@@ -598,5 +620,6 @@
 <div class="toast" id="toast" role="status" hidden></div>
 
 <script src="app.js"></script>
+<script src="chat.js"></script>
 </body>
 </html>
diff --git a/shell/webshell.py b/shell/webshell.py
index 70e9700..6b05b35 100644
--- a/shell/webshell.py
+++ b/shell/webshell.py
@@ -665,6 +665,11 @@ def make_handler(app):
             if not hmac.compare_digest(got.encode(), sess["csrf"].encode()):
                 return self._send(403, {"error": "forbidden"})
 
+            if path == "/api/ai/chat":
+                if app.cfg.data.get("no_password"):
+                    return self._send(403, {"error": "Enable HomeOS password protection first."})
+                import ai_chat
+                return ai_chat.serve(self, body)
             if path == "/api/logout":
                 app.logout(token)
                 gone = "%s=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0" % COOKIE
PATCH
files=(shell/sysapi.py shell/webshell.py shell/ui/app.js shell/ui/index.html)
mkdir -p "$work/shell/ui"
cp --parents "${files[@]}" "$work/"
if [[ -e shell/ai_chat.py || -e shell/ui/chat.js || -e shell/ui/chat.css ]]; then
  echo "AI Chat files already exist. Check the installation before retrying."
  exit 1
fi
(
  cd "$work"
  # Generate the menu diff from the installed version, including custom panels.
  python3 - >>change.patch <<'PY'
import difflib
import re
from pathlib import Path

path = 'shell/ui/app.js'
old = Path(path).read_bytes().decode()
if '"app-ai"' in old or '"AI Chat"' in old:
    raise SystemExit('AI Chat already present in app.js')

def insert(source, pattern, extra, label):
    matches = list(re.finditer(pattern, source))
    if len(matches) != 1:
        raise SystemExit('Unsupported app.js layout: ' + label)
    pos = matches[0].end()
    return source[:pos] + extra + source[pos:]

new = insert(old, r'\bDOCK_PANELS\s*=\s*\[', '"app-ai", ', 'dock')
new = insert(new, r'function\s+closeEverything\s*\(\s*\)\s*\{',
             '\n  if (!$("app-ai").hidden) closePanel($("app-ai"));', 'navigation')
new = insert(new, r'(?s)function\s+renderTiles\s*\(\s*\)\s*\{(?:(?!\n\}).)*?\b(?:const|let)\s+apps\s*=\s*\[',
             '\n    { name: "AI Chat", icon: "chip", run: () => { $("app-ai").hidden = false; } },', 'apps')
print('diff --git a/' + path + ' b/' + path)
print(''.join(difflib.unified_diff(old.splitlines(True), new.splitlines(True),
                                   'a/' + path, 'b/' + path)), end='')
PY
  git apply --check change.patch
  git apply change.patch
  python3 -m py_compile shell/*.py
  if command -v node >/dev/null; then node --check shell/ui/chat.js; node --check shell/ui/app.js; fi
)
git apply --check "$work/change.patch"
sudo -v
backup=$(sudo mktemp -d /opt/homeos-ai-backup.XXXXXXXX)
sudo cp -a --parents "${files[@]}" "$backup/"
echo "Backup: $backup"
python3 "$work/shell/ai_chat.py" </dev/tty
sudo git apply --check - < "$work/change.patch"
sudo git apply - < "$work/change.patch"
if sudo systemctl restart homeos-web.service && sleep 3 && systemctl is-active --quiet homeos-web.service; then
  echo "HomeOS web active. Reload HomeOS and open Apps > AI Chat."
else
  echo "Service failed. Reverting the AI patch."
  sudo git apply -R - < "$work/change.patch"
  sudo systemctl restart homeos-web.service
  exit 1
fi
