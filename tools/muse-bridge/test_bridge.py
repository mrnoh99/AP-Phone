import json
import os
import socket
import threading
import unittest
import urllib.request

import apphone_bridge as ab
from matcher import match_list, parse_list

FILES = [
    {"sourceID": "nas", "path": "/Music/FLAC/King Crimson/In the Court/03 - Epitaph.flac", "name": "03 - Epitaph.flac"},
    {"sourceID": "nas", "path": "/Music/FLAC/Sting/Nothing Like the Sun/02. Englishman In New York.flac", "name": "02. Englishman In New York.flac"},
    {"sourceID": "nas", "path": "/Music/FLAC/Queen/Jazz/01 Bohemian Rhapsody.flac", "name": "01 Bohemian Rhapsody.flac"},
    {"sourceID": "nas", "path": "/Music/DSD/Queen/Jazz/01 Bohemian Rhapsody.dsf", "name": "01 Bohemian Rhapsody.dsf"},
    {"sourceID": "school", "path": "/Mus/FLAC/Sting/Nothing Like the Sun/02. Englishman In New York.flac", "name": "02. Englishman In New York.flac"},
]


class MatcherTests(unittest.TestCase):
    def test_parse(self):
        items = parse_list("1. King Crimson - Epitaph\n\n- \"Sting – Englishman In New York\"\nDaniel")
        self.assertEqual([(i["artist"], i["title"]) for i in items],
                         [("King Crimson", "Epitaph"), ("Sting", "Englishman In New York"), ("", "Daniel")])

    def test_found_missing_ambiguous(self):
        r = match_list("King Crimson - Epitaph\nQueen - Bohemian Rhapsody\nBeatles - Yesterday\nSting - Englishman in New York", FILES)
        st = {x["title"]: x["status"] for x in r}
        self.assertEqual(st["Epitaph"], "found")
        self.assertEqual(st["Bohemian Rhapsody"], "ambiguous")      # 같은 서버의 FLAC/DSD 두 곡
        self.assertEqual(st["Yesterday"], "missing")
        self.assertEqual(st["Englishman in New York"], "found")     # 두 서버의 같은 곡은 한 곡

    def test_artist_must_match(self):
        r = match_list("Madonna - Epitaph", FILES)
        self.assertEqual(r[0]["status"], "missing")


def fake_host(pin, got):
    srv = socket.socket(); srv.bind(("127.0.0.1", 0)); srv.listen(1)

    def run():
        c, _ = srv.accept()
        c.sendall(ab.encode_frame({"pairingRequired": {"_0": {"deviceName": "t"}}}))
        m = ab.read_frame(c)
        ok = m == {"authenticate": {"pin": pin}}
        c.sendall(ab.encode_frame({"authResult": {"_0": {"success": ok}}}))
        while True:
            m = ab.read_frame(c)
            if m is None:
                break
            got.append(m)
    threading.Thread(target=run, daemon=True).start()
    return srv.getsockname()[1]


class BridgeTests(unittest.TestCase):
    def test_auth_and_create_playlist(self):
        got = []
        port = fake_host("1234", got)
        b = ab.Bridge("127.0.0.1", port, "1234"); b.connect()
        b.create_playlist("x", [{"sourceID": "s", "path": "/a/b.flac"}])
        for _ in range(50):
            if got: break
            threading.Event().wait(0.05)
        self.assertEqual(got[0], {"createPlaylist": {"name": "x", "tracks": [{"sourceID": "s", "path": "/a/b.flac", "title": "b.flac"}]}})

    def test_wrong_pin(self):
        port = fake_host("1234", [])
        with self.assertRaises(ab.BridgeError):
            ab.Bridge("127.0.0.1", port, "0000").connect()

    def test_http_blocks_and_allows(self):
        got = []
        port = fake_host("1234", got)
        b = ab.Bridge("127.0.0.1", port, "1234"); b.connect()
        from http.server import ThreadingHTTPServer
        h = ThreadingHTTPServer(("127.0.0.1", 0), ab.make_handler(b, "tok"))
        threading.Thread(target=h.serve_forever, daemon=True).start()
        base = "http://127.0.0.1:%d" % h.server_port

        def post(path, body, tok="tok"):
            req = urllib.request.Request(base + path, json.dumps(body).encode(), {"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
            try:
                return urllib.request.urlopen(req).status
            except urllib.error.HTTPError as e:
                return e.code
        self.assertEqual(post("/command", {"name": "play"}, tok="bad"), 401)
        self.assertEqual(post("/command", {"name": "deletePlaylist"}), 400)
        self.assertEqual(post("/command", {"name": "next"}), 200)
        req = urllib.request.Request(base + "/health", headers={"Authorization": "Bearer tok"})
        info = json.loads(urllib.request.urlopen(req).read())
        self.assertTrue(info["hostConnected"])
        h.shutdown()

    def test_health_when_host_absent(self):
        def nothing():
            raise ab.BridgeError("이 와이파이에서 본체를 찾지 못했습니다")
        b = ab.Bridge(None, None, "1234", locator=nothing, site="office")
        from http.server import ThreadingHTTPServer
        h = ThreadingHTTPServer(("127.0.0.1", 0), ab.make_handler(b, "tok"))
        threading.Thread(target=h.serve_forever, daemon=True).start()
        req = urllib.request.Request("http://127.0.0.1:%d/health" % h.server_port, headers={"Authorization": "Bearer tok"})
        info = json.loads(urllib.request.urlopen(req).read())
        self.assertEqual((info["site"], info["hostConnected"]), ("office", False))
        h.shutdown()


if __name__ == "__main__":
    unittest.main()
