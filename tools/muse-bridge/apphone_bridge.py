#!/usr/bin/env python3
"""AP-Phone 리모트 프로토콜을 쓰는 작은 중계기.

집 안에서 돌리고, 밖(예: Muse)에는 단순한 HTTP 명령만 보여 준다.
- 본체 PIN 은 환경변수 APPHONE_PIN 으로만 받는다(인자·파일·로그에 남기지 않는다).
- 밖에서 오는 요청은 APPHONE_BRIDGE_TOKEN 과 같은 Bearer 토큰이 있어야 한다.
- 허용한 명령만 전달한다. 삭제·이름 바꾸기·비우기 같은 명령은 막아 둔다.
표준 라이브러리만 쓴다(Bonjour 검색은 zeroconf 가 설치돼 있으면 쓰고, 없으면 --host/--port).
"""
import argparse
import hmac
import json
import os
import socket
import struct
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from matcher import match_list

SERVICE = "_allplayer._tcp.local."
MAX_FRAME = 64 << 20
SIMPLE = {"play", "pause", "togglePlayPause", "next", "previous", "stop", "toggleShuffle", "cycleRepeat"}


class BridgeError(Exception):
    pass


def encode_frame(obj) -> bytes:
    payload = json.dumps(obj, ensure_ascii=False).encode("utf-8")
    return struct.pack(">I", len(payload)) + payload


def read_frame(sock):
    head = _recv_exact(sock, 4)
    if head is None:
        return None
    (n,) = struct.unpack(">I", head)
    if n > MAX_FRAME:
        raise BridgeError("프레임이 너무 큽니다")
    body = _recv_exact(sock, n)
    return None if body is None else json.loads(body.decode("utf-8"))


def _recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf += chunk
    return buf


def command(_name, /, **args):
    return {_name: args}


def inner(msg):
    """{"case": {"_0": x}} → ("case", x), {"case": {a:1}} → ("case", {a:1})"""
    (k, v), = msg.items()
    if isinstance(v, dict) and set(v.keys()) == {"_0"}:
        v = v["_0"]
    return k, v


class Bridge:
    def __init__(self, host, port, pin, locator=None, site=""):
        self.host, self.port, self.pin = host, port, pin
        self.locator = locator      # 있으면 연결할 때마다 본체를 다시 찾는다(장소가 바뀌면 주소가 달라진다)
        self.site = site
        self.sock = None
        self.lock = threading.Lock()
        self.state = None
        self.waiters = []
        self.library = None
        self.listings = {}

    # --- 연결 ---
    def connect(self):
        if self.locator:
            self.host, self.port = self.locator()
        s = socket.create_connection((self.host, self.port), timeout=10)
        s.settimeout(None)
        first = read_frame(s)
        if first is None or inner(first)[0] != "pairingRequired":
            raise BridgeError("본체의 첫 메시지가 예상과 다릅니다")
        s.sendall(encode_frame(command("authenticate", pin=self.pin)))
        while True:
            m = read_frame(s)
            if m is None:
                raise BridgeError("인증 중 연결이 끊겼습니다")
            k, v = inner(m)
            if k == "authResult":
                if not v.get("success"):
                    raise BridgeError("PIN 이 맞지 않습니다: " + str(v.get("message")))
                break
        self.sock = s
        threading.Thread(target=self._reader, daemon=True).start()

    def _reader(self):
        try:
            while True:
                m = read_frame(self.sock)
                if m is None:
                    break
                k, v = inner(m)
                if k == "state":
                    self.state = v
                elif k == "library":
                    self.library = v
                for w in list(self.waiters):
                    w(k, v)
        except OSError:
            pass
        finally:
            self.sock = None

    def ensure(self):
        if self.sock is None:
            self.connect()

    def send(self, obj):
        with self.lock:
            self.ensure()
            self.sock.sendall(encode_frame(obj))

    def ask(self, obj, until, timeout=30):
        """명령을 보내고 until(kind, value) 가 참인 응답이 올 때까지 기다린다."""
        box, ev = [], threading.Event()

        def w(k, v):
            if until(k, v):
                box.append(v)
                ev.set()
        self.waiters.append(w)
        try:
            self.send(obj)
            if not ev.wait(timeout):
                raise BridgeError("본체 응답이 없습니다")
            return box[0]
        finally:
            self.waiters.remove(w)

    # --- 기능 ---
    def get_state(self):
        self.send(command("requestState"))
        time.sleep(0.5)
        return self.state

    def get_library(self):
        return self.ask(command("requestLibrary"), lambda k, v: k == "library")

    def get_files(self, source_id, timeout=60):
        files, seen = [], set()
        total = [None]

        def until(k, v):
            if k != "listingBundle" or v.get("sourceID") != source_id:
                return False
            if v["part"] not in seen:
                seen.add(v["part"])
                for folder in v["folders"]:
                    for it in folder["items"]:
                        if it["kind"] == "audio":
                            files.append({"sourceID": source_id, "path": it["path"], "name": it["name"]})
            total[0] = v["total"]
            return total[0] == 0 or len(seen) >= total[0]
        self.ask(command("requestListingBundle", sourceID=source_id), until, timeout)
        return files

    def search(self, query):
        return self.ask(command("search", query=query), lambda k, v: k == "searchResults" and v.get("query") == query)

    def create_playlist(self, name, tracks):
        if not name.strip() or not tracks:
            raise BridgeError("이름과 곡이 필요합니다")
        tr = [{"sourceID": t["sourceID"], "path": t["path"], "title": t.get("title") or t["path"].rsplit("/", 1)[-1]} for t in tracks]
        self.send(command("createPlaylist", name=name.strip(), tracks=tr))

    def all_files(self):
        lib = self.get_library()
        files = []
        for src in lib["sources"]:
            files += self.get_files(src["id"])
        return files


def discover(match=None, timeout=4):
    """Bonjour 로 본체를 찾는다. match(대소문자 무시 부분 문자열)가 있으면 이름이 맞는 것만, 찾는 즉시 돌려준다."""
    try:
        from zeroconf import ServiceBrowser, Zeroconf
    except ImportError:
        raise BridgeError("zeroconf 가 없으면 --host 와 --port 를 지정하세요")
    found = []

    class L:
        def add_service(self, zc, t, n):
            info = zc.get_service_info(t, n)
            name = n.split("." + SERVICE.rstrip("."))[0]
            if info and info.addresses and (not match or match.lower() in name.lower()):
                found.append((name, socket.inet_ntoa(info.addresses[0]), info.port))
        update_service = remove_service = lambda *a: None
    zc = Zeroconf()
    ServiceBrowser(zc, SERVICE, L())
    end = time.time() + timeout
    while time.time() < end and not found:
        time.sleep(0.2)
    zc.close()
    return found


def load_config(path=None):
    """여러 본체를 쓸 때의 설정 파일(PIN 이 들어 있으니 저장소에 올리지 말고 본인만 읽게 한다).
    {"hosts": [{"alias": "bedroom", "match": "iPhone", "pin": "…"}, {"alias": "living", "match": "iPad", "pin": "…"}]}"""
    path = path or os.environ.get("APPHONE_BRIDGE_CONFIG") or os.path.join(os.path.expanduser("~"), ".apphone-bridge.json")
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        cfg = json.load(f)
    hosts = cfg.get("hosts") or []
    for h in hosts:
        if not (h.get("alias") and h.get("match") and h.get("pin")):
            raise SystemExit("설정 파일의 각 본체에는 alias, match, pin 이 모두 필요합니다.")
    return hosts


def make_locator(host, port, match=None):
    """--host/--port 를 줬으면 그 주소를 쓰고, 아니면 Bonjour 로 매번 새로 찾는다(장소가 바뀌거나 본체가 여럿인 경우)."""
    if host:
        return lambda: (host, port)

    def find():
        found = discover(match)
        if not found:
            raise BridgeError("이 와이파이에서 본체를 찾지 못했습니다" + (" (찾는 이름: %s)" % match if match else ""))
        return found[0][1], found[0][2]
    return find


def make_handler(bridges, token):
    if isinstance(bridges, Bridge):
        bridges = {"default": bridges}

    class H(BaseHTTPRequestHandler):
        def _pick(self, name=None):
            if name:
                if name not in bridges:
                    raise BridgeError("알 수 없는 본체 별칭: %s (가능: %s)" % (name, ", ".join(bridges)))
                return bridges[name]
            if len(bridges) == 1:
                return next(iter(bridges.values()))
            raise BridgeError("본체가 여럿입니다. host 를 지정하세요 (가능: %s)" % ", ".join(bridges))

        def log_message(self, *a):  # 요청 내용(주소·토큰)을 로그에 남기지 않는다
            pass

        def _send(self, code, obj):
            body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _authed(self):
            return hmac.compare_digest(self.headers.get("Authorization", ""), "Bearer " + token)

        def _body(self):
            n = int(self.headers.get("Content-Length") or 0)
            return json.loads(self.rfile.read(n) or b"{}") if n else {}

        def do_GET(self):
            if not self._authed():
                return self._send(401, {"error": "인증 필요"})
            u = urlparse(self.path)
            q = parse_qs(u.query)
            try:
                if u.path == "/health":     # 중계기는 살아 있는지, 지금 이 장소에서 어느 본체에 붙어 있는지
                    hosts = {}
                    for alias, br in bridges.items():
                        try:
                            br.ensure()
                            hosts[alias] = {"hostConnected": True, "reason": None}
                        except Exception as e:  # noqa
                            hosts[alias] = {"hostConnected": False, "reason": str(e)}
                    one = next(iter(hosts.values())) if len(hosts) == 1 else None
                    return self._send(200, {"bridge": "up", "site": next(iter(bridges.values())).site,
                                            "hostConnected": any(h["hostConnected"] for h in hosts.values()),
                                            "reason": one["reason"] if one else None, "hosts": hosts})
                bridge = self._pick(q.get("host", [None])[0])
                if u.path == "/state":
                    return self._send(200, bridge.get_state() or {})
                if u.path == "/search":
                    return self._send(200, bridge.search(q.get("q", [""])[0]))
                if u.path == "/sources":
                    return self._send(200, bridge.get_library()["sources"])
                self._send(404, {"error": "없는 주소"})
            except Exception as e:  # noqa
                self._send(502, {"error": str(e)})

        def do_POST(self):
            if not self._authed():
                return self._send(401, {"error": "인증 필요"})
            try:
                b = self._body()
                bridge = self._pick(b.get("host") or parse_qs(urlparse(self.path).query).get("host", [None])[0])
                path = urlparse(self.path).path
                if path == "/command":
                    name = b.get("name")
                    if name in SIMPLE:
                        bridge.send(command(name))
                    elif name == "setVolume":
                        bridge.send(command("setVolume", volume=max(0.0, min(1.0, float(b["volume"])))))
                    else:
                        return self._send(400, {"error": "허용하지 않는 명령"})
                    return self._send(200, {"ok": True})
                if path == "/playlist":      # 곡을 직접 지정해 만들기
                    bridge.create_playlist(b.get("name", ""), b.get("tracks", []))
                    return self._send(200, {"ok": True})
                if path == "/playlist/from-list":   # 텍스트 목록을 NAS 와 맞춰 보고(확인 후) 만들기
                    results = match_list(b.get("list", ""), bridge.all_files())
                    found = [r for r in results if r["status"] == "found"]
                    summary = {"found": len(found), "missing": [r["raw"] for r in results if r["status"] == "missing"],
                               "ambiguous": [{"raw": r["raw"], "candidates": r["candidates"]} for r in results if r["status"] == "ambiguous"]}
                    if b.get("confirm") is True and found:
                        bridge.create_playlist(b.get("name", ""), [{**r["candidates"][0], "title": r["title"]} for r in found])
                        summary["created"] = True
                    else:
                        summary["created"] = False
                        summary["matches"] = [{"raw": r["raw"], "path": r["candidates"][0]["path"]} for r in found]
                    return self._send(200, summary)
                self._send(404, {"error": "없는 주소"})
            except Exception as e:  # noqa
                self._send(502, {"error": str(e)})
    return H


def main():
    ap = argparse.ArgumentParser(description="AP-Phone 중계기")
    ap.add_argument("--host")
    ap.add_argument("--port", type=int)
    ap.add_argument("--site", default="", help="이 중계기가 있는 장소 이름(예: home, office). /health 에 표시된다")
    ap.add_argument("--listen", default="127.0.0.1")
    ap.add_argument("--listen-port", type=int, default=8787)
    a = ap.parse_args()
    token = os.environ.get("APPHONE_BRIDGE_TOKEN")
    if not token:
        raise SystemExit("환경변수 APPHONE_BRIDGE_TOKEN 을 먼저 지정하세요.")
    hosts = None if a.host else load_config()
    bridges = {}
    if hosts:      # 본체가 여럿: 설정 파일의 별칭마다 중계 연결을 하나씩
        for h in hosts:
            bridges[h["alias"]] = Bridge(None, None, h["pin"], locator=make_locator(None, None, h["match"]), site=a.site)
    else:
        pin = os.environ.get("APPHONE_PIN")
        if not pin:
            raise SystemExit("환경변수 APPHONE_PIN 을 지정하거나 설정 파일(APPHONE_BRIDGE_CONFIG)을 만드세요.")
        bridges["default"] = Bridge(a.host, a.port, pin, locator=make_locator(a.host, a.port), site=a.site)
    for alias, br in bridges.items():
        try:
            br.connect()
            print("본체에 연결했습니다:", alias)
        except Exception as e:  # noqa
            print("지금은 붙지 못했습니다(%s, 요청이 오면 다시 시도합니다): %s" % (alias, e))
    print("중계기 시작:", a.listen, a.listen_port)
    ThreadingHTTPServer((a.listen, a.listen_port), make_handler(bridges, token)).serve_forever()


if __name__ == "__main__":
    main()
