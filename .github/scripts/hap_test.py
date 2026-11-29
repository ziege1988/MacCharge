"""
Automatischer Test des HomeKit-Sensors von MacCharge.

Spielt ein iPhone/eine Home-Steuerzentrale nach (mit den Protokoll-Bausteinen der
Open-Source-Bibliothek aiohomekit, die auch Home Assistant verwendet):
  1. Bonjour-Anmeldung (_hap._tcp) prüfen
  2. Koppeln (Pair Setup) mit dem Setup-Code
  3. Verschlüsselte Sitzung (Pair Verify)
  4. Gerätebeschreibung und Sensorwert lesen
  5. Statuswechsel abonnieren und eine Ereignis-Meldung empfangen
  6. Pairings auflisten und eine Steuerzentrale hinzufügen
  7. Zweite Kopplung muss abgelehnt werden (bereits gekoppelt)

Aufruf: python hap_test.py <protokolldatei> <setup-code>
"""
import json
import re
import socket
import struct
import subprocess
import sys
import time
import uuid

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

from aiohomekit.protocol import get_session_keys, perform_pair_setup_part1, perform_pair_setup_part2
from aiohomekit.protocol.tlv import TLV

LOG, CODE = sys.argv[1], sys.argv[2]
ok = True


def warn(cond, text):
    # Bonjour hängt auf CI-Runnern von der Berechtigung „Lokales Netzwerk“ ab, die niemand bestätigen kann
    print(("  ✅ " if cond else "  ⚠️ ") + text + ("" if cond else " (auf CI-Runner nicht prüfbar)"), flush=True)


def check(cond, text):
    global ok
    print(("  ✅ " if cond else "  ❌ ") + text, flush=True)
    ok = ok and bool(cond)
    return cond


def wait_for_port():
    for _ in range(90):
        try:
            m = re.findall(r"HomeKit: Server bereit auf Port (\d+) als „(.+?)“", open(LOG, encoding="utf-8").read())
            if m:
                return int(m[-1][0]), m[-1][1]
        except FileNotFoundError:
            pass
        time.sleep(1)
    raise SystemExit("HomeKit-Server nicht gestartet (keine Port-Zeile im Protokoll)")


def run_for(cmd, seconds):
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    time.sleep(seconds)
    p.kill()
    return p.communicate()[0]


class Plain:
    def __init__(self, port):
        for attempt in range(15):  # Server startet nach einem Bonjour-Aussetzer neu (gleicher Port)
            try:
                self.s = socket.create_connection(("127.0.0.1", port), timeout=30)
                break
            except ConnectionRefusedError:
                if attempt == 14:
                    raise
                time.sleep(1)
        self.buf = b""

    def request(self, method, path, body=b"", ctype="application/pairing+tlv8"):
        head = f"{method} {path} HTTP/1.1\r\nHost: test\r\nContent-Length: {len(body)}\r\n"
        if body:
            head += f"Content-Type: {ctype}\r\n"
        self.write((head + "\r\n").encode() + body)
        return self.read_message()

    def write(self, data):
        self.s.sendall(data)

    def read_raw(self):
        data = self.s.recv(65536)
        if not data:
            raise ConnectionError("Verbindung geschlossen")
        return data

    def read_message(self):
        while b"\r\n\r\n" not in self.buf:
            self.buf += self.read_raw()
        head, rest = self.buf.split(b"\r\n\r\n", 1)
        length = int(re.search(rb"(?i)content-length:\s*(\d+)", head).group(1))
        while len(rest) < length:
            self.buf = head + b"\r\n\r\n" + rest
            rest += self.read_raw()
        body, self.buf = rest[:length], rest[length:]
        status = head.split(b"\r\n")[0].decode()
        return status, body


class Secure(Plain):
    def __init__(self, plain, derive):
        self.s, self.buf = plain.s, b""
        self.raw = plain.buf
        self.out = ChaCha20Poly1305(derive(b"Control-Salt", b"Control-Write-Encryption-Key"))
        self.inp = ChaCha20Poly1305(derive(b"Control-Salt", b"Control-Read-Encryption-Key"))
        self.out_n = self.in_n = 0

    def write(self, data):
        frames = b""
        for i in range(0, len(data), 1024):
            chunk = data[i:i + 1024]
            aad = struct.pack("<H", len(chunk))
            frames += aad + self.out.encrypt(struct.pack("<LQ", 0, self.out_n), chunk, aad)
            self.out_n += 1
        self.s.sendall(frames)

    def read_raw(self):
        while True:
            if len(self.raw) >= 2:
                n = struct.unpack("<H", self.raw[:2])[0]
                if len(self.raw) >= 2 + n + 16:
                    aad, sealed = self.raw[:2], self.raw[2:2 + n + 16]
                    self.raw = self.raw[2 + n + 16:]
                    pt = self.inp.decrypt(struct.pack("<LQ", 0, self.in_n), sealed, aad)
                    self.in_n += 1
                    return pt
            data = self.s.recv(65536)
            if not data:
                raise ConnectionError("Verbindung geschlossen")
            self.raw += data


def drive(conn, gen, path):
    req, _ = gen.send(None)
    while True:
        status, body = conn.request("POST", path, bytes(TLV.encode_list(req)))
        assert status.startswith("HTTP/1.1 200"), status
        try:
            req, _ = gen.send(TLV.decode_bytes(body))
        except StopIteration as stop:
            return stop.value


def tlv_dict(body):
    return {k: v for k, v in TLV.decode_bytes(body)}


print("▶︎ HomeKit-Test", flush=True)
port, name = wait_for_port()
check(port > 0, f"Server läuft auf Port {port} als „{name}“")

def bonjour(want):
    for _ in range(4):  # mDNSResponder auf CI-Runnern ist manchmal kurz nicht bereit
        out = run_for(["dns-sd", "-L", name, "_hap._tcp", "local."], 4)
        if want in out:
            return out
    return out


browse = ""
for _ in range(4):
    browse = run_for(["dns-sd", "-B", "_hap._tcp", "local."], 4)
    if name in browse:
        break
warn(name in browse, "Bonjour: Dienst _hap._tcp sichtbar")
lookup = bonjour("sf=1")
print("    " + " ".join(lookup.split())[-260:], flush=True)
warn("sf=1" in lookup and "ci=10" in lookup and "md=MacCharge" in lookup, "Bonjour-TXT: ungekoppelt, Kategorie Sensor")

# --- Koppeln ---
t0 = time.time()
conn = Plain(port)
salt, pub = drive(conn, perform_pair_setup_part1(with_auth=False), "/pair-setup")
controller_id = str(uuid.uuid4()).upper()
pairing = drive(conn, perform_pair_setup_part2(CODE, controller_id, salt, pub), "/pair-setup")
check(pairing and pairing.get("AccessoryPairingID"), f"Kopplung erfolgreich ({time.time() - t0:.1f} s), Geräte-ID {pairing['AccessoryPairingID']}")
conn.s.close()

time.sleep(1)
lookup = bonjour("sf=0")
warn("sf=0" in lookup, "Bonjour-TXT nach Kopplung: sf=0")

# --- Verschlüsselte Sitzung ---
conn = Plain(port)
_, derive = drive(conn, get_session_keys(pairing), "/pair-verify")
sec = Secure(conn, derive)
check(True, "Pair Verify: verschlüsselte Sitzung aufgebaut")

status, body = sec.request("GET", "/accessories")
db = json.loads(body)
services = db["accessories"][0]["services"]
occ = [s for s in services if s["type"] in ("86", "00000086-0000-1000-8000-0026BB765291")]
check(status.startswith("HTTP/1.1 200") and occ, "Gerätebeschreibung enthält Belegungssensor")
names = [c.get("value") for s in services for c in s["characteristics"] if c["type"] == "23"]
print(f"    Namen: {names}", flush=True)

status, body = sec.request("GET", "/characteristics?id=1.11")
value = json.loads(body)["characteristics"][0]["value"]
check(value in (0, 1), f"Sensorwert lesbar: {value}")

status, _ = sec.request("PUT", "/characteristics",
                        json.dumps({"characteristics": [{"aid": 1, "iid": 11, "ev": True}]}).encode(),
                        "application/hap+json")
check(status.startswith("HTTP/1.1 204"), f"Abonnement: {status}")

# --- Ereignis abwarten (Testmodus wechselt alle 10 s) ---
event = None
deadline = time.time() + 30
sec.s.settimeout(30)
while time.time() < deadline:
    try:
        status, body = sec.read_message()
    except socket.timeout:
        break
    if status.startswith("EVENT/1.0"):
        event = json.loads(body)
        break
check(event is not None, f"Ereignis empfangen: {event}")

# --- Pairings ---
status, body = sec.request("POST", "/pairings", bytes(TLV.encode_list([(TLV.kTLVType_State, TLV.M1), (TLV.kTLVType_Method, TLV.ListPairings)])))
ids = [v.decode() for k, v in TLV.decode_bytes(body) if k == TLV.kTLVType_Identifier]
check(controller_id in ids, f"Pairings auflisten: {len(ids)} Eintrag")

hub_key = ed25519.Ed25519PrivateKey.generate().public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
status, body = sec.request("POST", "/pairings", bytes(TLV.encode_list([
    (TLV.kTLVType_State, TLV.M1), (TLV.kTLVType_Method, TLV.AddPairing),
    (TLV.kTLVType_Identifier, b"HUB-TEST-0001"), (TLV.kTLVType_PublicKey, hub_key),
    (TLV.kTLVType_Permissions, TLV.kTLVType_Permission_RegularUser)])))
check(TLV.kTLVType_Error not in tlv_dict(body), "Steuerzentrale hinzufügen (Add Pairing)")

status, body = sec.request("POST", "/pairings", bytes(TLV.encode_list([(TLV.kTLVType_State, TLV.M1), (TLV.kTLVType_Method, TLV.ListPairings)])))
ids = [v.decode() for k, v in TLV.decode_bytes(body) if k == TLV.kTLVType_Identifier]
check(len(ids) == 2, f"Jetzt {len(ids)} Pairings")

# --- Zweite Kopplung muss abgelehnt werden ---
other = Plain(port)
status, body = other.request("POST", "/pair-setup", bytes(TLV.encode_list([(TLV.kTLVType_State, TLV.M1), (TLV.kTLVType_Method, TLV.PairSetup)])))
check(tlv_dict(body).get(TLV.kTLVType_Error) == TLV.kTLVError_Unavailable, "Erneute Kopplung abgelehnt (bereits gekoppelt)")

# --- Ungültige Sitzung wird abgewiesen ---
status, _ = other.request("GET", "/accessories")
check(status.startswith("HTTP/1.1 470"), f"Ohne Pair Verify kein Zugriff: {status}")

print("✅ HomeKit-Test bestanden" if ok else "❌ HomeKit-Test fehlgeschlagen", flush=True)
sys.exit(0 if ok else 1)
