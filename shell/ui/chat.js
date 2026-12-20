"use strict";
(() => {
  const log = $("ai-log"), input = $("ai-text"), status = $("ai-status");
  const history = [];
  let active;
  $("ai-back").onclick = () => closePanel($("app-ai"));
  $("ai-temp").oninput = e => { $("ai-value").value = e.target.value; };
  $("ai-clear").onclick = () => {
    history.length = 0;
    log.replaceChildren();
    input.value = status.textContent = "";
  };
  input.onkeydown = e => {
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      if (!active) $("ai-form").requestSubmit();
    }
  };
  $("ai-form").onsubmit = async e => {
    e.preventDefault();
    if (active) return active.abort();
    const content = input.value.trim();
    if (!content) return;
    const user = {role:"user", content};
    const messages = history.slice(-38).concat(user);
    const system = $("ai-system").value.trim();
    if (system) messages.unshift({role:"system", content:system});
    const body = JSON.stringify({messages, temperature:+$("ai-temp").value, max_tokens:+$("ai-limit").value});
    if (new Blob([body]).size > 65536) {
      status.textContent = "Conversation too long. Clear the chat or shorten the prompt.";
      return;
    }
    const question = el("p","user",content), answer = el("p","assistant","…");
    log.append(question, answer);
    log.scrollTop = log.scrollHeight;
    active = new AbortController();
    $("ai-send").textContent = "Stop";
    input.disabled = $("ai-clear").disabled = true;
    status.textContent = "Connecting…";
    let result = "", buffer = "", finished = false, usage = "", limited = false;
    try {
      const res = await fetch("/api/ai/chat", {
        method:"POST", body, signal:active.signal,
        headers:{"X-HomeOS-Token":TOKEN, "Content-Type":"application/json"}
      });
      if (!res.ok) throw Error(res.status === 403 ? "Enable password protection or sign in again." : "HomeOS HTTP " + res.status);
      const reader = res.body.getReader(), decoder = new TextDecoder();
      while (!finished) {
        const chunk = await reader.read();
        if (chunk.done) throw Error("Connection interrupted.");
        buffer += decoder.decode(chunk.value, {stream:true});
        const lines = buffer.split("\n");
        buffer = lines.pop();
        for (const line of lines) {
          const item = JSON.parse(line);
          if (item.error) throw Error(item.error);
          if (item.text) {
            const follow = log.scrollHeight - log.scrollTop - log.clientHeight < 70;
            result += item.text;
            answer.textContent = result;
            if (follow) log.scrollTop = log.scrollHeight;
            status.textContent = "Generating…";
          }
          if (item.tokens) usage = item.tokens + " tokens" + (typeof item.cost === "number" ? " · $" + item.cost.toFixed(6) : "");
          if (item.limited) limited = true;
          if (item.done) finished = true;
        }
      }
      if (!result.trim()) throw Error("Empty reply.");
      history.push(user, {role:"assistant",content:result});
      input.value = "";
      status.textContent = [usage, limited && "Token limit reached", history.length > 38 && "Last 19 turns used"].filter(Boolean).join(" · ");
    } catch (err) {
      question.remove();
      answer.remove();
      status.textContent = active.signal.aborted ? "Stopped." : err.message;
    } finally {
      active = null;
      input.disabled = $("ai-clear").disabled = false;
      $("ai-send").textContent = "Send";
      if (!$("app-ai").hidden) input.focus();
    }
  };
})();

// Mobile Safari resizes the visual viewport when the keyboard opens.
(() => {
  const panel = document.getElementById("app-ai");
  const viewport = window.visualViewport;
  if (!viewport || !panel) return;
  function fitChat() {
    const open = !panel.hidden;
    const typing = open && window.innerHeight - viewport.height > 80;
    document.body.classList.toggle("ai-typing", typing);
    panel.classList.toggle("ai-keyboard", typing);
    panel.classList.toggle("ai-short", typing && viewport.height < 260);
    if (!open) return;
    panel.style.setProperty("--ai-height", viewport.height + "px");
    panel.style.setProperty("--ai-top", viewport.offsetTop + "px");
  }
  new MutationObserver(fitChat).observe(panel, {attributes:true, attributeFilter:["hidden"]});
  viewport.addEventListener("resize", fitChat);
  viewport.addEventListener("scroll", fitChat);
  fitChat();
})();
