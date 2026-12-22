#!/usr/bin/env python3
"""Surround test window for Nightfall's virtual surround (Linux PC).

Plays a spoken name and a noise burst on one speaker at a time, into the
PC's default output. While Nightfall streams with Surround set to 5.1 or 7.1,
the host makes that output a 5.1/7.1 device, so each sound should come from
its own place around the screen in the headset, and stay there as you turn
your head.

    /usr/bin/python3 tools/surround_test.py

Needs tkinter, PipeWire (pw-play), pactl and espeak-ng for the
voice (without it, only the noise bursts play).
"""

import array
import io
import json
import math
import os
import random
import shutil
import subprocess
import tempfile
import threading
import time
import tkinter as tk
import wave

RATE = 48000
LEVEL = 0.35  # about -9 dBFS peak

# pactl channel name -> (label, azimuth in degrees, 0 = screen, + = right).
# Angles match addons/nightfall-stream/src/audio/virtual_surround.h.
SPEAKERS_51 = {
    "front-left": ("Front left", -30), "front-right": ("Front right", 30),
    "front-center": ("Centre", 0), "lfe": ("Bass (LFE)", None),
    "rear-left": ("Rear left", -110), "rear-right": ("Rear right", 110),
    "side-left": ("Side left", -110), "side-right": ("Side right", 110),
}
SPEAKERS_71 = dict(SPEAKERS_51, **{
    "rear-left": ("Rear left", -150), "rear-right": ("Rear right", 150),
    "side-left": ("Side left", -90), "side-right": ("Side right", 90),
})


def default_sink():
    """(description, channel map list) of the default output."""
    try:
        name = subprocess.run(["pactl", "get-default-sink"], capture_output=True, text=True, timeout=3).stdout.strip()
        sinks = json.loads(subprocess.run(["pactl", "-f", "json", "list", "sinks"], capture_output=True, text=True, timeout=3).stdout)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        return "unknown output", ["front-left", "front-right"]
    for sink in sinks:
        if sink.get("name") == name:
            return sink.get("description") or name, sink.get("channel_map", "front-left,front-right").split(",")
    return name or "unknown output", ["front-left", "front-right"]


def speech(text):
    """Mono float samples at RATE, or [] without espeak-ng."""
    if not shutil.which("espeak-ng"):
        return []
    try:
        data = subprocess.run(["espeak-ng", "-s", "150", "--stdout", text], capture_output=True, timeout=10).stdout
        with wave.open(io.BytesIO(data)) as w:
            src_rate, raw = w.getframerate(), w.readframes(w.getnframes())
    except (OSError, subprocess.SubprocessError, wave.Error, EOFError):
        return []
    src = array.array("h", raw)
    if not src:
        return []
    n = int(len(src) * RATE / src_rate)
    out = []
    for i in range(n):
        pos = i * src_rate / RATE
        j = int(pos)
        frac = pos - j
        a = src[min(j, len(src) - 1)]
        b = src[min(j + 1, len(src) - 1)]
        out.append((a + (b - a) * frac) / 32768.0)
    peak = max(abs(x) for x in out) or 1.0
    return [x / peak for x in out]


def pink_noise(seconds, seed=1):
    """Pink noise bursts are easier to place than tones (Paul Kellet's filter)."""
    rng = random.Random(seed)
    b = [0.0] * 7
    out = []
    n = int(seconds * RATE)
    fade = int(0.01 * RATE)
    for i in range(n):
        white = rng.uniform(-1, 1)
        b[0] = 0.99886 * b[0] + white * 0.0555179
        b[1] = 0.99332 * b[1] + white * 0.0750759
        b[2] = 0.96900 * b[2] + white * 0.1538520
        b[3] = 0.86650 * b[3] + white * 0.3104856
        b[4] = 0.55000 * b[4] + white * 0.5329522
        b[5] = -0.7616 * b[5] - white * 0.0168980
        v = (sum(b[:6]) + b[6] + white * 0.5362) * 0.11
        b[6] = white * 0.115926
        env = min(1.0, i / fade, (n - i) / fade)
        out.append(v * env)
    return out


def bass(seconds):
    n = int(seconds * RATE)
    fade = int(0.05 * RATE)
    return [math.sin(2 * math.pi * 50 * i / RATE) * min(1.0, i / fade, (n - i) / fade) for i in range(n)]


def silence(seconds):
    return [0.0] * int(seconds * RATE)


# pactl channel names -> PipeWire's short names.
SHORT = {"front-left": "FL", "front-right": "FR", "front-center": "FC", "lfe": "LFE",
         "rear-left": "RL", "rear-right": "RR", "side-left": "SL", "side-right": "SR"}


class Player:
    """One sound at a time through pw-play, with the output's own channel map.

    Not paplay: PipeWire's PulseAudio layer folded a raw 5.1/7.1 stream into
    front left/right, so every speaker sounded like the front pair."""

    def __init__(self):
        self.proc = None
        self.lock = threading.Lock()
        self.dir = tempfile.mkdtemp(prefix="nf-surround-")

    def stop(self):
        with self.lock:
            if self.proc and self.proc.poll() is None:
                self.proc.kill()
            self.proc = None

    def play(self, channel_map, channel, mono, done=None):
        self.stop()
        count = len(channel_map)
        index = channel_map.index(channel)
        frames = array.array("h", [0]) * (len(mono) * count)
        for i, x in enumerate(mono):
            frames[i * count + index] = int(max(-1.0, min(1.0, x * LEVEL)) * 32767)
        path = os.path.join(self.dir, f"sound-{time.monotonic_ns()}.wav")
        with wave.open(path, "wb") as w:
            w.setnchannels(count)
            w.setsampwidth(2)
            w.setframerate(RATE)
            w.writeframes(frames.tobytes())
        cmd = ["pw-play", "--channels", str(count),
               "--channel-map", ",".join(SHORT.get(c, c.upper()) for c in channel_map),
               # Full volume every time, never a volume saved for this app.
               "--volume", "1.0", "-P", "{ application.name=\"Nightfall surround test\" state.restore-props=false }", path]
        with self.lock:
            self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            proc = self.proc

        def wait():
            proc.wait()
            try:
                os.remove(path)
            except OSError:
                pass
            if done:
                done(proc)
        threading.Thread(target=wait, daemon=True).start()
        return proc

    def close(self):
        self.stop()
        shutil.rmtree(self.dir, ignore_errors=True)


class App:
    BG, FG, DIM, ACCENT, ACTIVE, WARN = "#14141c", "#e8e8f0", "#6c6c80", "#7a6cff", "#ffb347", "#ff6b6b"

    def __init__(self, root):
        self.root = root
        self.player = Player()
        self.sounds = {}
        self.sink = ("", [])
        self.buttons = {}
        self.sequence = None
        self.looping = False
        root.title("Nightfall surround test")
        root.configure(bg=self.BG)
        root.geometry("1000x860")
        self.header = tk.Label(root, font=("Sans", 18, "bold"), bg=self.BG, fg=self.FG)
        self.header.pack(pady=(16, 0))
        self.note = tk.Label(root, font=("Sans", 14), bg=self.BG, fg=self.DIM, wraplength=940, justify="center")
        self.note.pack(pady=(4, 8))
        self.canvas = tk.Canvas(root, width=960, height=560, bg=self.BG, highlightthickness=0)
        self.canvas.pack()
        bar = tk.Frame(root, bg=self.BG)
        bar.pack(pady=14)
        self.all_btn = self._button(bar, "Play each speaker in turn", self.play_all)
        self.all_btn.pack(side="left", padx=8)
        self.loop_btn = self._button(bar, "Hold a sound at the screen", self.toggle_loop)
        self.loop_btn.pack(side="left", padx=8)
        self._button(bar, "Stop", self.stop).pack(side="left", padx=8)
        self.status = tk.Label(root, font=("Sans", 14), bg=self.BG, fg=self.DIM)
        self.status.pack()
        threading.Thread(target=self._prepare_sounds, daemon=True).start()
        self.refresh()

    def _button(self, parent, text, command):
        return tk.Button(parent, text=text, command=command, font=("Sans", 15), bg="#262636", fg=self.FG,
                         activebackground=self.ACCENT, activeforeground="white", relief="flat", padx=18, pady=12)

    def _prepare_sounds(self):
        for table in (SPEAKERS_51, SPEAKERS_71):
            for channel, (label, _) in table.items():
                if label in self.sounds:
                    continue
                if channel == "lfe":
                    mono = bass(1.5)
                else:
                    mono = speech(label) + silence(0.15) + pink_noise(0.8, seed=hash(label) & 0xffff)
                self.sounds[label] = mono
        self.sounds["tick"] = pink_noise(0.25, seed=7) + silence(0.45)
        self.sounds["screen"] = speech("Screen") + silence(0.2)
        self.root.after(0, lambda: self.status.config(text="Ready. Click a speaker."))

    def refresh(self):
        sink = default_sink()
        if sink != self.sink:
            self.sink = sink
            self.draw()
        self.root.after(1000, self.refresh)

    def table(self):
        return SPEAKERS_71 if len(self.sink[1]) >= 8 else SPEAKERS_51

    def draw(self):
        description, channel_map = self.sink
        count = len(channel_map)
        kind = {2: "stereo", 6: "5.1", 8: "7.1"}.get(count, f"{count} channels")
        self.header.config(text=f"Output: {description}  ·  {kind}")
        if count < 6:
            self.note.config(fg=self.WARN, text="This output is stereo. In Nightfall set Stream › Surround to 5.1 or 7.1 "
                             "(it reconnects); the host then switches this PC to a surround output and the speakers appear here.")
        else:
            self.note.config(fg=self.DIM, text="Click a speaker: you should hear its name from that direction around the "
                             "screen. Then turn your head: the sound should stay put, not turn with you.")
        c = self.canvas
        c.delete("all")
        self.buttons.clear()
        cx, cy, r = 480, 320, 220
        c.create_rectangle(cx - 170, 28, cx + 170, 46, fill=self.ACCENT, outline="")
        c.create_text(cx, 14, text="SCREEN", fill=self.FG, font=("Sans", 13, "bold"))
        c.create_oval(cx - 26, cy - 26, cx + 26, cy + 26, outline=self.DIM, width=2)
        c.create_polygon(cx - 8, cy - 24, cx + 8, cy - 24, cx, cy - 38, fill=self.DIM)
        c.create_text(cx, cy + 40, text="you", fill=self.DIM, font=("Sans", 12))
        table = self.table()
        for channel in channel_map:
            label, azimuth = table.get(channel, (channel, None))
            if azimuth is None:
                x, y = cx, cy + 115
            else:
                a = math.radians(azimuth)
                x, y = cx + r * 1.55 * math.sin(a), cy - r * math.cos(a)
            btn = tk.Button(c, text=label, font=("Sans", 15, "bold"), width=11, bg="#262636", fg=self.FG,
                            activebackground=self.ACCENT, activeforeground="white", relief="flat", pady=10,
                            command=lambda ch=channel: self.play_one(ch))
            c.create_window(x, y, window=btn)
            self.buttons[channel] = btn
        if count < 6:
            for btn in self.buttons.values():
                btn.config(fg=self.DIM)

    def _light(self, channel):
        for ch, btn in self.buttons.items():
            btn.config(bg=self.ACTIVE if ch == channel else "#262636", fg="black" if ch == channel else self.FG)

    def play_one(self, channel, done=None):
        self.looping = False
        self.loop_btn.config(bg="#262636")
        label = self.table().get(channel, (channel, None))[0]
        mono = self.sounds.get(label)
        if mono is None:
            self.status.config(text="Still preparing the sounds…")
            return
        self._light(channel)
        self.status.config(text=f"Playing: {label}")

        def finished(proc):
            def ui():
                if self.player.proc in (None, proc):
                    self._light(None)
                if done and proc.returncode == 0:
                    done()
            self.root.after(0, ui)
        self.player.play(self.sink[1], channel, mono, finished)

    def play_all(self):
        order = [ch for ch in ("front-left", "front-center", "front-right", "side-right", "rear-right",
                               "rear-left", "side-left", "lfe") if ch in self.sink[1]]
        self.sequence = list(order)

        def next_one():
            if not self.sequence:
                self.status.config(text="Done.")
                return
            ch = self.sequence.pop(0)
            self.play_one(ch, done=lambda: self.root.after(300, next_one))
        next_one()

    def toggle_loop(self):
        if self.looping:
            self.stop()
            return
        channel = "front-center" if "front-center" in self.sink[1] else self.sink[1][0]
        if "tick" not in self.sounds:
            self.status.config(text="Still preparing the sounds…")
            return
        self.sequence = None
        self.looping = True
        self.loop_btn.config(bg=self.ACTIVE)
        self._light(channel)
        self.status.config(text="Holding a sound at the screen: turn your head slowly left and right.")
        count = 0

        def again(proc=None):
            nonlocal count
            if not self.looping:
                return
            mono = (self.sounds["screen"] if count % 6 == 0 else []) + self.sounds["tick"] * 1
            count += 1
            self.player.play(self.sink[1], channel, mono, lambda p: self.root.after(0, again))
        again()

    def stop(self):
        self.looping = False
        self.sequence = None
        self.player.stop()
        self.loop_btn.config(bg="#262636")
        self._light(None)
        self.status.config(text="Stopped.")


def main():
    if not shutil.which("pw-play") or not shutil.which("pactl"):
        raise SystemExit("Needs pw-play (pipewire-utils) and pactl (pulseaudio-utils).")
    root = tk.Tk()
    app = App(root)
    root.protocol("WM_DELETE_WINDOW", lambda: (app.stop(), app.player.close(), root.destroy()))
    root.mainloop()


if __name__ == "__main__":
    main()
