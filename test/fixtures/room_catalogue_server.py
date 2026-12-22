#!/usr/bin/env python3
"""A stand-in for nightfallvr.com's environment API, for test_room_catalogue.gd.

Usage: room_catalogue_server.py PORT_FILE ROOM_GLB

Listens on 127.0.0.1 (a free port, written to PORT_FILE) and serves:
- /api/v1/environments: page 1 (two rooms and the Red Room's twin), an empty
  page with a cursor, then page 3 (a duplicate and one more room). ?category=
  bedroom returns only the bedroom. Each request waits ?delay= seconds.
- /api/v1/environments/<id>/download: 302 with a relative Location, like the
  website. Ids: good (ROOM_GLB), cut (a truncated copy), missing (404),
  busy (429 with Retry-After: 7), broken (500), big (more bytes than a test
  limit).
- /environment-assets/<id>/thumbnail.webp: a tiny WebP for good, 404 else.
- /api/v1/bad: not JSON.
"""
import http.server
import json
import sys
import time
import urllib.parse

ROOM = open(sys.argv[2], "rb").read()
# A 4x4 red WebP.
WEBP = bytes.fromhex(
    "524946463c000000574542505650382030000000d001009d012a0400040002003425a00274ba01f800"
    "03b000fef0e8f7ff20b96175c8d7ff203fe407fc80fff8f2000000")


def item(room_id, title, category="cinema", posture="seated"):
    return {"id": room_id, "title": title, "description": "A test room.", "author": "Tester",
            "category": category, "posture": posture, "tags": ["test"], "license": "MIT",
            "uploaded_at": "2026-12-21T10:00:00.000Z", "downloads": 1, "file_size": len(ROOM),
            "triangles": 1, "materials": 0, "has_audio": False, "extra_field": {"ignored": True},
            "thumbnail_url": f"/environment-assets/{room_id}/thumbnail.webp",
            "download_url": f"/api/v1/environments/{room_id}/download"}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, body=b"", kind="application/json", headers=None):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        query = dict(urllib.parse.parse_qsl(url.query))
        time.sleep(float(query.get("delay", "0")))
        parts = url.path.strip("/").split("/")
        if url.path == "/api/v1/environments":
            if query.get("category") == "bedroom":
                page = {"items": [item("bed", "Bedroom", "bedroom", "reclined")], "next_cursor": None}
            elif "cursor" not in query:
                page = {"items": [item("good", "Good Room"), item("5f23c5fb-051f-4307-a563-c33b35254693", "Red Room Cinema"),
                                  item("bed", "Bedroom", "bedroom", "reclined"), {"id": "Bad ID!", "download_url": "/x"}],
                        "next_cursor": "c/2=?"}
            elif query["cursor"] == "c/2=?":
                page = {"items": [], "next_cursor": "c3"}
            else:
                page = {"items": [item("good", "Good Room again"), item("cut", "Cut Room")], "next_cursor": None}
            self.send(200, json.dumps({"api_version": 1, **page}).encode())
        elif url.path == "/api/v1/bad":
            self.send(200, b"not json")
        elif len(parts) == 5 and parts[:3] == ["api", "v1", "environments"] and parts[4] == "download":
            room_id = parts[3]
            if room_id == "missing":
                self.send(404, b'{"error":"Environment not found."}')
            elif room_id == "busy":
                self.send(429, b'{"error":"Slow down."}', headers={"Retry-After": "7"})
            elif room_id == "broken":
                self.send(500, b'{"error":"Oops."}')
            else:
                self.send(302, headers={"Location": f"/environment-assets/{room_id}/environment.glb"})
        elif len(parts) == 3 and parts[0] == "environment-assets":
            room_id, name = parts[1], parts[2]
            if name == "thumbnail.webp":
                if room_id == "good":
                    self.send(200, WEBP, "image/webp")
                else:
                    self.send(404, b"{}")
            elif room_id == "good":
                self.send(200, ROOM, "model/gltf-binary")
            elif room_id == "cut":
                self.send(200, ROOM[:len(ROOM) // 2], "model/gltf-binary")
            elif room_id == "big":
                self.send(200, ROOM + b"\0" * 4096, "model/gltf-binary")
            else:
                self.send(404, b"{}")
        else:
            self.send(404, b'{"error":"Not found."}')


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
