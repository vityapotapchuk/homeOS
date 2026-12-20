#!/bin/bash
set -euo pipefail
cd /opt/homeos/shell
[[ $EUID != 0 && $(systemctl show -p User --value homeos-web.service) == "$(id -un)" ]] || { echo 'Use the HomeOS user over SSH without sudo.'; exit 1; }
systemctl is-active --quiet homeos-web.service
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
rp=$(tailscale status --json | python3 -c 'import sys,json; print(json.load(sys.stdin)["Self"]["DNSName"].lower().rstrip("."))')
[[ "$rp" =~ ^[a-z0-9.-]+\.ts\.net$ ]] || { echo 'Enable Tailscale MagicDNS.'; exit 1; }
echo "HomeOS: https://$rp/login"
if grep -q 'import homeos_keys' webshell.py; then echo 'Already installed.'; exit 0; fi
sudo -v
sudo tailscale serve status --json | python3 -c '
import json,sys
s=json.load(sys.stdin) or {}
if any(s.get(k) for k in ("TCP","Web","AllowFunnel","Foreground","Services")):
    sys.exit("Tailscale Serve already configured. No changes made.")'
port=$(python3 -c 'import webshell as w; print(int(w.WebConfig(w.sysapi.default_config_dir()).data["port"]))')
curl -fsS --max-time 5 "http://127.0.0.1:$port/login" >/dev/null
python3 -c 'import sys; assert sys.version_info >= (3,10)'
if ! python3 -m pip --version >/dev/null 2>&1; then
  sudo apt-get update
  sudo apt-get install -y python3-pip
fi
python3 -m pip install --only-binary=:all: --target "$work/lib" 'webauthn==3.1.0'
printf '%s\n' "$rp" > "$work/lib/rp.txt"
cat > "$work/lib/homeos_keys.py" <<'KEYMODULE'
import json, os, secrets, tempfile, threading, time
from pathlib import Path
import webauthn as wa
from webauthn.helpers.structs import (AuthenticatorSelectionCriteria, AuthenticatorAttachment,
    ResidentKeyRequirement, UserVerificationRequirement, PublicKeyCredentialDescriptor)

RP = Path(__file__).with_name("rp.txt").read_text().strip()
ORIGIN = "https://" + RP
UV = UserVerificationRequirement.REQUIRED
lock = threading.Lock()
tickets = {}

def save(path, db):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as f:
        json.dump(db, f)
    os.replace(f.name, path)

def process(app, body):
    epoch = app._auth_key()
    if epoch == "open" or not app.cfg.data.get("password"):
        return 403, {"error":"Увімкни пароль HomeOS."}
    path = Path(app.cfg.path).with_name("passkeys.json")
    action = body.get("action")
    if action == "register":
        code, temp = app.login(str(body.get("password", "")))
        if code != 200:
            return code, {"error":"Зачекай 5 хвилин." if code == 429 else "Перевір пароль HomeOS."}
        app.logout(temp)
    with lock:
        db = json.loads(path.read_text()) if path.exists() else {}
        if db.get("epoch") != epoch or db.get("rp") != RP:
            db = dict(epoch=epoch, rp=RP, uid=secrets.token_hex(32), keys={})
        keys = db["keys"]
        now = time.monotonic()
        for k in list(tickets):
            if tickets[k][0] < now:
                del tickets[k]
        if action in ("register", "login"):
            if len(tickets) >= 128:
                return 429, {"error":"Спробуй за хвилину."}
            ids = [PublicKeyCredentialDescriptor(id=bytes.fromhex(i)) for i in keys]
            if action == "register":
                if len(keys) >= 10:
                    return 400, {"error":"Досягнуто ліміту ключів."}
                save(path, db)
                opts = wa.generate_registration_options(rp_id=RP, rp_name="HomeOS",
                    user_name="HomeOS", user_id=bytes.fromhex(db["uid"]), exclude_credentials=ids,
                    authenticator_selection=AuthenticatorSelectionCriteria(
                        authenticator_attachment=AuthenticatorAttachment.PLATFORM,
                        resident_key=ResidentKeyRequirement.REQUIRED, user_verification=UV))
            else:
                if not ids:
                    return 400, {"error":"Введи пароль HomeOS і натисни «Додати ключ»."}
                opts = wa.generate_authentication_options(rp_id=RP, allow_credentials=ids, user_verification=UV)
            ticket = secrets.token_urlsafe(32)
            tickets[ticket] = (now + 90, epoch, action, opts.challenge, db["uid"])
            return 200, {"ticket":ticket, "options":json.loads(wa.options_to_json(opts))}
        if action != "finish":
            raise ValueError
        _, previous, mode, challenge, uid = tickets.pop(body["ticket"])
        if previous != epoch or uid != db["uid"]:
            raise ValueError
        cred = body["credential"]
        args = dict(credential=cred, expected_origin=ORIGIN, expected_rp_id=RP,
                    expected_challenge=challenge, require_user_verification=True)
        if mode == "register":
            result = wa.verify_registration_response(**args)
            cid = result.credential_id.hex()
            if cid in keys or len(keys) >= 10:
                raise ValueError
            keys[cid] = dict(public=result.credential_public_key.hex(), count=result.sign_count)
        else:
            from webauthn.helpers import base64url_to_bytes
            cid = base64url_to_bytes(cred["rawId"]).hex()
            key = keys[cid]
            result = wa.verify_authentication_response(**args, credential_public_key=bytes.fromhex(key["public"]),
                credential_current_sign_count=key["count"])
            if result.credential_id.hex() != cid:
                raise ValueError
            key["count"] = result.new_sign_count
        if app._auth_key() != epoch:
            raise ValueError
        save(path, db)
        token = app._new_session()
        if app._auth_key() != epoch:
            app.logout(token)
            raise ValueError
        return 200, {"token":token}

def respond(handler, app, body, cookie, ttl):
    if handler.headers.get("Origin") != ORIGIN or handler.headers.get("Host","").lower() != RP:
        return handler._send(403, {"error":"Відкрий HomeOS через HTTPS Tailscale."})
    try:
        code, data = process(app, body)
    except Exception:
        return handler._send(400, {"error":"Перевірка ключа не вдалася. Повтори вхід."})
    if "token" in data:
        value = "%s=%s; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=%d" % (cookie, data["token"], ttl)
        return handler._send(200, {"ok":True}, extra={"Set-Cookie":value})
    return handler._send(code, data)
KEYMODULE
cat > "$work/face.js" <<'FACEJS'

;(() => {
  const form = document.getElementById('login-form');
  if (!form || form.hidden || !window.isSecureContext || !window.PublicKeyCredential) return;
  const group = document.createElement('div');
  group.style.cssText='display:flex;flex-wrap:wrap;justify-content:center;gap:8px;margin:8px auto;flex:none';
  form.after(group);
  const field = document.getElementById('password');
  const status = document.getElementById('error');
  async function post(body) {
    const r = await fetch('/api/passkey', {method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});
    const data = await r.json();
    if (!r.ok) throw Error(data.error || 'Спробуй ще раз.');
    return data;
  }
  const decode = s => Uint8Array.from(atob(s.replace(/-/g,'+').replace(/_/g,'/')), c=>c.charCodeAt(0));
  const encode = bytes => btoa(String.fromCharCode(...new Uint8Array(bytes))).replace(/=/g,'').replace(/\+/g,'-').replace(/\//g,'_');
  async function start(add) {
    if (add && !field.value) { field.focus(); status.textContent='Введи пароль HomeOS і натисни «Додати ключ».'; return; }
    for (const b of group.children) b.disabled=true;
    status.textContent='Перевірка…';
    try {
      const {ticket,options:o} = await post(add ? {action:'register', password:field.value} : {action:'login'});
      o.challenge=decode(o.challenge);
      if(add) o.user.id=decode(o.user.id);
      for(const item of o.allowCredentials || o.excludeCredentials || []) item.id=decode(item.id);
      const key=await navigator.credentials[add?'create':'get']({publicKey:o});
      const response={};
      for(const name of ['clientDataJSON','attestationObject','authenticatorData','signature','userHandle']) {
        if(key.response[name]) response[name]=encode(key.response[name]);
      }
      await post({action:'finish',ticket,credential:{id:key.id,rawId:encode(key.rawId),type:key.type,response}});
      location.replace('/');
    } catch(e) {
      status.textContent=e.name==='NotAllowedError' ? 'Вхід скасовано або ключ недоступний.' : e.message;
    } finally { for (const b of group.children) b.disabled=false; }
  }
  for(const add of [false,true]) {
    const b=document.createElement('button');
    b.type='button'; b.className=add?'btn tonal':'btn';
    b.style.cssText='font-size:15px;min-height:46px;padding:0 16px';
    b.textContent=add?'Додати ключ':'Увійти з Face ID';
    b.onclick=()=>start(add); group.append(b);
  }
})();
FACEJS
PYTHONPATH="$work/lib" python3 -c 'import homeos_keys'
python3 - "$work" <<'PY'
import sys
from pathlib import Path
work = Path(sys.argv[1])
src = Path('webshell.py').read_text()
anchor = '            if path == "/api/login":'
assert src.count(anchor)==1 and 'def _auth_key(' in src
addition = '''            if path == "/api/passkey":
                import homeos_keys
                return homeos_keys.respond(self, app, body, COOKIE, SESSION_TTL)
'''
src=src.replace(anchor,addition+anchor)
src=src.replace('import sysapi  #', 'sys.path.insert(1, "/opt/homeos-faceid/lib")\nimport sysapi  #')
assert '/opt/homeos-faceid/lib' in src
anchor='                return self._send(200, {"ok": True}, extra={"Set-Cookie": cookie})'
assert src.count(anchor)==1
src=src.replace(anchor,'''                if origin and origin.startswith("https://"):
                    cookie += "; Secure"
'''+anchor)
compile(src,'webshell.py','exec')
(work/'webshell.py').write_text(src)
old=Path('ui/login.js').read_text()
assert 'login-form' in old and 'password' in old
(work/'login.js').write_text(old+'\n'+(work/'face.js').read_text())
PY
if ! python3 webshell.py --status | grep -q '^password set: yes'; then
  python3 webshell.py --set-password --ask-password </dev/tty
else
  python3 webshell.py --ask-password
fi
echo "Tailscale Serve: if prompted, follow its HTTPS setup link."
sudo tailscale serve --bg --https=443 "http://127.0.0.1:$port"
backup=$(sudo mktemp -d /opt/homeos-before-faceid.XXXXXXXX)
sudo cp -p webshell.py ui/login.js "$backup/"
echo "Backup: $backup"
sudo install -d -m 755 /opt/homeos-faceid
sudo cp -R "$work/lib" /opt/homeos-faceid/
sudo chmod -R a+rX,go-w /opt/homeos-faceid/lib
rollback() {
  echo "Restoring previous HomeOS files"
  sudo cp -p "$backup/webshell.py" webshell.py
  sudo cp -p "$backup/login.js" ui/login.js
  sudo systemctl restart homeos-web.service
  sudo tailscale serve --https=443 off
}
trap rollback ERR
sudo install -m 644 "$work/webshell.py" webshell.py
sudo install -m 644 "$work/login.js" ui/login.js
sudo systemctl restart homeos-web.service
sleep 3
systemctl is-active --quiet homeos-web.service
curl -fsS --retry 4 --retry-connrefused --max-time 6 -H "Host: $rp" "http://127.0.0.1:$port/login" >/dev/null
trap - ERR
echo "Open Safari: https://$rp/login"
