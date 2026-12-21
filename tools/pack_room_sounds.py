#!/usr/bin/env python3
"""Packs a room's sounds into its .glb, so the room stays one file.

Blender's glTF exporter can't embed audio. In Blender, add an empty named
NF_Sound (or NF_Sound_Rain, ...) with the custom property `nf_sound` set to
the sound's path relative to the .glb, then export and run:

    pack_room_sounds.py room.glb

Each NF_Sound's file is appended to the .glb's binary chunk; the node gets
`nf_sound_view` (the bufferView) and `nf_sound_mime`, and loses `nf_sound`.

To add a sound without touching the Blender file:

    pack_room_sounds.py room.glb --add rain.ogg --volume -6
    pack_room_sounds.py room.glb --add fire.ogg --at 1.2 0.3 -2 --range 4

--add makes a new NF_Sound node at the scene root. Without --at it plays
everywhere at once (stereo, not placed); with --at (glTF metres, Y up) it
comes from that point in the room.

Writes back to the .glb unless -o gives another file. Sounds: .ogg (Vorbis),
.mp3 or .wav (PCM).
"""
import argparse
import json
import os
import struct
import sys

MIME = {".ogg": "audio/ogg", ".mp3": "audio/mpeg", ".wav": "audio/wav"}
GLB_MAGIC = 0x46546C67
JSON_CHUNK = 0x4E4F534A
BIN_CHUNK = 0x004E4942


def read_glb(path):
    with open(path, "rb") as f:
        data = f.read()
    magic, version, length = struct.unpack_from("<III", data, 0)
    if magic != GLB_MAGIC or version != 2:
        raise SystemExit(f"{path}: not a glTF 2 .glb")
    offset, gltf, binary = 12, None, b""
    while offset < length:
        size, kind = struct.unpack_from("<II", data, offset)
        chunk = data[offset + 8:offset + 8 + size]
        if kind == JSON_CHUNK:
            gltf = json.loads(chunk.decode("utf-8"))
        elif kind == BIN_CHUNK:
            binary = chunk
        offset += 8 + size
    if gltf is None:
        raise SystemExit(f"{path}: no JSON chunk")
    return gltf, bytearray(binary)


def write_glb(path, gltf, binary):
    text = json.dumps(gltf, separators=(",", ":")).encode("utf-8")
    text += b" " * (-len(text) % 4)
    binary = bytes(binary) + b"\0" * (-len(binary) % 4)
    chunks = struct.pack("<II", len(text), JSON_CHUNK) + text
    if binary:
        chunks += struct.pack("<II", len(binary), BIN_CHUNK) + binary
    with open(path, "wb") as f:
        f.write(struct.pack("<III", GLB_MAGIC, 2, 12 + len(chunks)) + chunks)


def append_view(gltf, binary, payload):
    buffers = gltf.setdefault("buffers", [])
    if not buffers:
        buffers.append({"byteLength": 0})
    if buffers[0].get("uri"):
        raise SystemExit("the .glb's first buffer is an external file; export it as a single .glb")
    binary.extend(b"\0" * (-len(binary) % 4))
    views = gltf.setdefault("bufferViews", [])
    views.append({"buffer": 0, "byteOffset": len(binary), "byteLength": len(payload)})
    binary.extend(payload)
    buffers[0]["byteLength"] = len(binary)
    return len(views) - 1


def sound_bytes(path):
    ext = os.path.splitext(path)[1].lower()
    if ext not in MIME:
        raise SystemExit(f"{path}: use .ogg, .mp3 or .wav")
    with open(path, "rb") as f:
        return f.read(), MIME[ext]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("glb")
    parser.add_argument("-o", "--output")
    parser.add_argument("--add", action="append", default=[], metavar="SOUND")
    parser.add_argument("--volume", type=float, default=0.0, help="dB for --add sounds (default 0)")
    parser.add_argument("--at", type=float, nargs=3, metavar=("X", "Y", "Z"))
    parser.add_argument("--range", type=float, default=0.0, help="metres a placed sound carries")
    args = parser.parse_args()

    gltf, binary = read_glb(args.glb)
    base = os.path.dirname(os.path.abspath(args.glb))
    nodes = gltf.setdefault("nodes", [])
    packed = 0
    for node in nodes:
        extras = node.get("extras") or {}
        if not node.get("name", "").startswith("NF_Sound") or not isinstance(extras.get("nf_sound"), str):
            continue
        data, mime = sound_bytes(os.path.join(base, extras["nf_sound"]))
        extras["nf_sound_view"] = append_view(gltf, binary, data)
        extras["nf_sound_mime"] = mime
        del extras["nf_sound"]
        node["extras"] = extras
        packed += 1

    scene = gltf.get("scene", 0)
    roots = gltf["scenes"][scene].setdefault("nodes", [])
    taken = {node.get("name") for node in nodes}
    for sound in args.add:
        data, mime = sound_bytes(sound)
        stem = "".join(c if c.isalnum() else "_" for c in os.path.splitext(os.path.basename(sound))[0])
        name, n = f"NF_Sound_{stem}", 2
        while name in taken:
            name, n = f"NF_Sound_{stem}_{n}", n + 1
        taken.add(name)
        extras = {"nf_sound_view": append_view(gltf, binary, data), "nf_sound_mime": mime, "nf_volume": args.volume}
        node = {"name": name, "extras": extras}
        if args.at:
            node["translation"] = list(args.at)
            extras["nf_spatial"] = True
            if args.range > 0:
                extras["nf_range"] = args.range
        nodes.append(node)
        roots.append(len(nodes) - 1)
        packed += 1

    if packed == 0:
        print("No sounds: no NF_Sound node has an nf_sound path, and nothing was --add'ed.", file=sys.stderr)
        return 1
    out = args.output or args.glb
    write_glb(out, gltf, binary)
    print(f"Packed {packed} sound(s) into {out} ({os.path.getsize(out):,} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
