#!/usr/bin/env python3
"""A stand-in for strut-run's store, to try approving in Peel (docs/strut-run.md).

Usage: scripts/strut-run-demo.py <Peel's approval key> [--port 8474]

Serves requests of a made-up organization on this machine only and prints
what to paste into Peel (Account > Approvals) and the links to open. Every
key here is a published test key: nothing it signs is good anywhere else,
and no server runs what is approved. A development profile only: the app's
own profile takes no store on this machine.
"""
import argparse, hashlib, http.server, json, secrets, sys, time, urllib.parse

# Ed25519 (RFC 8032), the slow way: test keys only.
P, L = 2**255 - 19, 2**252 + 27742317777372353535851937790883648493
D = -121665 * pow(121666, -1, P) % P
def ed_x(y, odd):
    xx = (y * y - 1) * pow(D * y * y + 1, -1, P)
    x = pow(xx, (P + 3) // 8, P)
    if (x * x - xx) % P: x = x * pow(2, (P - 1) // 4, P) % P
    return P - x if x % 2 != odd else x
BASE_Y = 4 * pow(5, -1, P) % P
BASE = (ed_x(BASE_Y, 0), BASE_Y)
def ed_add(a, b):
    k = D * a[0] * b[0] * a[1] * b[1] % P
    return ((a[0] * b[1] + b[0] * a[1]) * pow(1 + k, -1, P) % P, (a[1] * b[1] + a[0] * b[0]) * pow(1 - k, -1, P) % P)
def times(n, point, add, zero):
    out = zero
    while n:
        if n & 1: out = add(out, point)
        point, n = add(point, point), n >> 1
    return out
def ed_mul(n, point=BASE): return times(n, point, ed_add, (0, 1))
def pack(point): return (point[1] | (point[0] & 1) << 255).to_bytes(32, "little")
def unpack(raw):
    n = int.from_bytes(raw, "little"); y = n & (1 << 255) - 1
    return ed_x(y, n >> 255), y
def digest(*parts): return int.from_bytes(hashlib.sha512(b"".join(parts)).digest(), "little")
class Key:
    def __init__(self, byte):
        h = hashlib.sha512(bytes([byte]) * 32).digest()
        self.a = (int.from_bytes(h[:32], "little") & (1 << 254) - 8) | 1 << 254
        self.prefix, self.public = h[32:], pack(ed_mul(self.a))
    def sign(self, message):
        r = digest(self.prefix, message) % L; R = pack(ed_mul(r))
        return (R + ((r + digest(R, self.public, message) * self.a) % L).to_bytes(32, "little")).hex()
def signed(public, message, sig):
    s = int.from_bytes(sig[32:], "little")
    return s < L and ed_mul(s) == ed_add(unpack(sig[:32]), ed_mul(digest(sig[:32], public, message) % L, unpack(public)))

# strut-run's docs/FORMATS.md, over Baklava. All text here is ASCII, for which this is JCS.
def jcs(value): return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
def sha(value): return hashlib.sha256(jcs(value)).hexdigest()
def when(seconds=0): return int(time.time()) + seconds
def pub(raw): return {"alg": "ed25519", "key": raw.hex()}
def message(kind, content): return f"baklava/v1/{kind}\n".encode() + jcs(content)
def sigs(key, text): return [{"by": key.public.hex(), "sig": key.sign(text)}]
ORG, ORG_KEY, AUTHOR, DAY = "demo", Key(0x31), Key(0x11), 86400
def grant(who, holder, levels):
    layer = {"nonce": secrets.token_hex(16), "from": when(-60), "until": when(7 * DAY), "holder": pub(holder), "proof": "sign", "pass": 0,
             "terms": {"who": who, "servers": ["demo-node"], "levels": levels}}
    text = message("layer", {"v": 1, "org": ORG, "app": "strut-run", "prev": "", "layer": layer})
    return {"v": 1, "org": ORG, "app": "strut-run", "layers": [{**layer, "sigs": sigs(ORG_KEY, text)}]}
def last_id(grant):
    layer = {k: v for k, v in grant["layers"][0].items() if k != "sigs"}
    return hashlib.sha256(message("layer", {"v": 1, "org": ORG, "app": "strut-run", "prev": "", "layer": layer})).hexdigest()
AUTHORS = grant("Demo author", AUTHOR.public, ["author"])
def workflow(name, title, step, does, fields):
    action = {"v": 1, "grant": last_id(AUTHORS), "at": "demo-node", "type": "workflow", "id": secrets.token_hex(16), "from": when(-60), "until": when(DAY),
              "body": {"name": name, "version": 1, "yaml": f"name: {name}\n", "manifest": {
                  "level": "fix", "steps": [step], "does": {step: does}, "secrets": [], "input": fields, "title": title}}}
    return {"action": {**action, "sigs": sigs(AUTHOR, message("action", action))}, "grant": AUTHORS}

# 2,500 sats on regtest, signed by a test key and good for 31 years.
INVOICE = "lnbcrt25u1p40mpkqpp5qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqssp5qgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqdq2vdhkven9v5xqxae4jsq9qrsgqcuem4f4j89ucge7hx3xwf6c93d3uxszaelvxhylrhkurp0m7jpt8rlyxlp5q94ajkwf8ad5mzdqnjha6g4lk4r4pt5d0527g4qyrw5sqsalt3r"

options = argparse.ArgumentParser(description="A stand-in store to try approving in Peel.")
options.add_argument("key", help="Peel's approval key: Account > Approvals, Copy")
options.add_argument("--port", type=int, default=8474)
args = options.parse_args()
try: PEEL = bytes.fromhex(args.key.strip()); assert len(PEEL) == 32
except (ValueError, AssertionError): sys.exit("That is not an approval key: copy all 64 characters from Account > Approvals.")

PERMISSION = grant("You", PEEL, ["look", "fix"])
TOKEN, STORE = secrets.token_hex(16), f"http://127.0.0.1:{args.port}"
open_channel = workflow("open-channel", "Open a {sats} sat channel", "cln/open", "Opens a channel", {
    "id": {"type": "string", "pattern": "0[23][0-9a-f]{64}", "label": "Node"},
    "sats": {"type": "int", "min": 20000, "max": 1000000, "label": "Size in sats"},
    "private": {"type": "bool", "label": "Private"}})
pay = workflow("pay-invoice", "Pay an invoice", "cln/pay", "Pays an invoice", {
    "invoice": {"type": "string", "pattern": "lnbcrt[0-9a-z]+", "label": "Invoice"},
    "max_fee_sats": {"type": "int", "min": 0, "max": 1000, "label": "Most in fees"}})
note = workflow("set-fees", "Set fees: {note}", "cln/set-fees", "Changes channel fees", {
    "fee": {"type": "int", "min": 0, "max": 5000, "label": "Fee in ppm"},
    "note": {"type": "string", "pattern": "[a-z ]{1,4000}", "label": "Note"}})
node = "02" + "ab" * 32
good = {"id": node, "sats": 100000, "private": False}
changed = json.loads(json.dumps(open_channel)); changed["action"]["body"]["name"] = "changed"
WORKFLOWS = {"open-channel": open_channel, "pay-invoice": pay, "set-fees": note, "changed": changed}
DRAFTS = [("Open a channel", "open-channel", good), ("Pay 2,500 sats", "pay-invoice", {"invoice": INVOICE, "max_fee_sats": 10}),
          ("A long value: Approve waits until you scroll to the end", "set-fees", {"fee": 250, "note": "read all of this first " * 90}),
          ("Refused: more than the action allows", "open-channel", {**good, "sats": 9000000}),
          ("Refused: an action changed after it was signed", "changed", good)]
DRAFTS = {secrets.token_hex(16): draft for draft in DRAFTS}
objects = {f"servers/demo-node/workflows/{name}.json": jcs(w) for name, w in WORKFLOWS.items()}

class Store(http.server.BaseHTTPRequestHandler):
    def answer(self, status, body=b""):
        self.send_response(status); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def object_key(self):
        path = urllib.parse.urlsplit(self.path).path
        if not secrets.compare_digest(self.headers.get("Authorization", ""), f"Bearer {TOKEN}"): return self.answer(401)
        return path[3:] if path.startswith("/o/") else self.answer(404)
    def do_GET(self):
        if (key := self.object_key()) is None: return
        draft = DRAFTS.get(key.removeprefix("servers/demo-node/proposals/").removesuffix(".json"))
        if draft and "/proposals/" in key:
            # Made as it is read, so a link here never runs out.
            _, name, fields = draft
            objects[key] = jcs({"id": key[-37:-5], "workflow": name, "workflow_hash": sha(WORKFLOWS[name]["action"]["body"]), "input": fields,
                                "from": when(), "until": when(600)})
        self.answer(200, objects[key]) if key in objects else self.answer(404)
    def do_PUT(self):
        if (key := self.object_key()) is None: return
        size = int(self.headers.get("Content-Length", 0))
        if size > 1 << 20: return self.answer(413)
        body = objects[key] = self.rfile.read(size)
        self.answer(204)
        if "/declined/" in key: return print("Declined:", key, flush=True)
        try:
            e = json.loads(body); action = dict(e["action"]); [sig] = action.pop("sigs")
            ok = (body == jcs(e) and sig["by"] == PEEL.hex() and e["grant"] == PERMISSION and action["grant"] == last_id(PERMISSION)
                  and signed(PEEL, message("action", action), bytes.fromhex(sig["sig"])))
        except (ValueError, KeyError, TypeError): ok = False
        print("Approved, and the signature is good:" if ok else "NOT a good request:", key, "\n ", body.decode(errors="replace")[:4000], flush=True)
    def log_message(self, *_): pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Store)
print("Server setup:\n" + jcs({"store": STORE, "token": TOKEN, "trust": {
    "v": 1, "org": ORG, "seq": 1, "prev": "", "grants": pub(ORG_KEY.public), "changes": pub(ORG_KEY.public)}}).decode())
print("\nYour permission:\n" + jcs(PERMISSION).decode())
for id, (what, _, _) in DRAFTS.items():
    print(f"\n{what}:\npeel://strut-run/approve?" + urllib.parse.urlencode({"store": STORE, "server": "demo-node", "proposal": id}))
print("\nWaiting for Peel. Control-C stops it.", flush=True)
try: server.serve_forever()
except KeyboardInterrupt: pass
