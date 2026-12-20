#!/bin/bash
set -eu
cd /opt/homeos
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cat > "$work/mobile.patch" <<'PATCH'
diff --git a/shell/ui/chat.css b/shell/ui/chat.css
--- a/shell/ui/chat.css
+++ b/shell/ui/chat.css
@@ -9,3 +9,39 @@
 #ai-form { display:flex; gap:8px; align-items:center; }
 #ai-box textarea { display:block; width:100%; min-width:0; border:1px solid var(--md-outline); border-radius:18px; padding:12px; font:inherit; font-size:16px; resize:none; background:var(--md-surface); color:inherit; user-select:text; }
 #ai-status { overflow-wrap:anywhere; }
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
--- a/shell/ui/chat.js
+++ b/shell/ui/chat.js
@@ -82,3 +82,24 @@
     }
   };
 })();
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
PATCH
if git apply -R --check "$work/mobile.patch" 2>/dev/null; then
  echo 'AI Chat mobile already updated.'
  exit 0
fi
sha256sum -c <<'CHECK'
c1b4e6c9d798a0a115a556bccd29f04493a4b500a4f5a63884a2b5457623a94a  shell/ui/chat.css
f00046d470f77357897aeb599551679c60f2f83b36181d91241cf20b7e67c671  shell/ui/chat.js
CHECK
git apply --check "$work/mobile.patch"
backup=$(sudo mktemp -d /opt/homeos-chat-backup.XXXXXXXX)
sudo cp -p shell/ui/chat.css shell/ui/chat.js "$backup/"
sudo git apply - < "$work/mobile.patch"
echo "AI Chat mobile updated. Backup: $backup"
