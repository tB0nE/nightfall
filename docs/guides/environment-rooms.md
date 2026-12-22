# Making environments for Nightfall

An environment (a "room") is a `.glb` file. Users get one in the **Background**
menu (the Display tab's Background button, or the grab bar's right-most
button):

- **Environments** lists the website's catalogue
  ([nightfallvr.com/environments](https://nightfallvr.com/environments/)), where
  rooms are uploaded and approved. Download, then Apply.
- **Custom** has rooms the user imported from a file on the headset: Import,
  name it, then Apply.

Nightfall seats the user in it, puts their screens on the room's screens,
lights the room from the picture, and plays its animations and sounds.

This guide is the contract between a room and the app: what to model, what to
name things, and what the app does with them. Code:
`src/environment_manager.gd`, `src/shaders/room_screen_light.gdshader`; sounds
are packed by `tools/pack_room_sounds.py`.

Contents:

1. [Rules at a glance](#1-rules-at-a-glance)
2. [Scale and axes](#2-scale-and-axes)
3. [The seat: `NF_Viewer`](#3-the-seat-nf_viewer)
4. [Screen slots](#4-screen-slots)
5. [Lighting](#5-lighting)
6. [Motion and sound](#6-motion-and-sound)
7. [Budget](#7-budget)
8. [Exporting from Blender](#8-exporting-from-blender)
9. [Testing on the headset](#9-testing-on-the-headset)
10. [Examples](#10-examples)
11. [Reference](#11-reference)

## 1. Rules at a glance

Must:

- One `.glb` (glTF binary), textures embedded, **under 64 MB** and
  **under 300,000 triangles**.
- Real-world scale in metres, Y-up (Blender's exporter converts from Z-up).
- An empty named **`NF_Viewer`** at the seated eye position.
- A mesh named **`NF_Screen_1`** where the main screen goes: a flat plane, or
  a curved strip for a curved screen, with its front facing the seat.
- Custom properties exported (Blender: **Include › Custom Properties**), so
  the app can read the room's settings.

Should:

- Bake the room's own lighting into its textures and mark those materials
  `nf_light = "baked"` (§5). This looks best and costs least.
- Aim for under 50,000 triangles and under 20 materials (§7).
- Give each extra slot (`NF_Screen_2`, …) a mesh that looks like a switched-off
  screen: it shows until a screen fills it.
- Put a black backing behind every slot, for screens of a different shape
  (§4.3).

Don't:

- Rely on real-time lights other than one sun and up to four `NF_Glow`
  lights; the app removes the rest (§5.4, §6.4).
- Rely on normal, roughness or metallic maps for the look: the app doesn't use
  them. Bake the look into the base colour instead.
- Export cameras, preview light rigs or hidden helper objects.

## 2. Scale and axes

- **Model at real size**, in metres. The app shows every room at **80%**
  around the viewer's eyes, because real-size seats and screens felt too big
  in the headset. Seats, walls and screens shrink together; the eyes stay put.
- **Up is Y** in glTF. Blender's glTF exporter converts from Blender's Z-up
  when **+Y Up** is on (the default).
- **The room's origin doesn't matter** when it has an `NF_Viewer`: the app
  moves the room so the viewer marker is at the user's head.
- The room's floor won't line up with the user's real floor. That's
  intentional: whether the user sits or stands, their eyes are at the seat.

## 3. The seat: `NF_Viewer`

An empty (or any node) whose name starts with `NF_Viewer`. Its **position** is
the user's eyes; its rotation is ignored.

- **Facing:** when the room appears, and whenever the user recenters, the room
  turns so `NF_Screen_1` is straight ahead.
- **Turning:** dragging a screen's grab bar turns the whole room left or right
  around the user. It never moves the room nearer, further, up or down.
- **Eye height:** about 1.15–1.25 m above the seat cushion for a seated adult.
  A little too low feels better than too high.
- **Clearance:** keep 0.5 m clear in front of and around the eyes. Heads move,
  and a seat back or desk closer than that feels like it's inside your face.

The viewer marker also carries the **room settings**, as custom properties
(Blender: Object Properties › Custom Properties):

| Property | Type | Default | What it does |
|---|---|---|---|
| `nf_ambient` | float, or float array `[r, g, b]` | `0.02` | The base light on "lit" materials (§5). Linear values: `0.02` is a dark cinema, `0.15` a dim lounge, `0.5` a bright daytime room. |
| `nf_screen_light` | float | `1.0` | How strongly the screen lights the room. `0` turns the glow off, `0.5` is half, `2.0` double. |

**A room without `NF_Viewer`** is a backdrop: it stands on the user's real
floor, centred on them, and the screens stay where the user put them.

## 4. Screen slots

A screen slot is a node whose name starts with `NF_Screen_` and a number:
`NF_Screen_1`, `NF_Screen_2`, …. Anything after the number is ignored, so
`NF_Screen_2_Left` works. The numbers set the order; where the nodes are in
the file doesn't matter.

### 4.1 How slots fill

- The user's **main screen** goes on `NF_Screen_1`.
- Their other screens (extra monitors, browser windows) go on `NF_Screen_2`,
  `NF_Screen_3`, … in order. A screen added from the menus while the room
  shows goes straight to the next free slot; its usual placement is ignored.
- **A slot with no screen** shows its own mesh as modelled. Make it look like
  a switched-off monitor (dark glass): that's what the user sees until they
  add a screen there.
- **A slot with a screen** hides its mesh. The stream is drawn there as an
  OpenXR layer, at full sharpness, in front of the room.
- **More screens than slots:** the extra screens stay where the user put them,
  floating in the room.
- **Leaving the room** (another Background, or passthrough) gives every screen
  back its own place, size, curve and layout.

While a room holds a screen, its grab bar turns the room (§3), its corner
handles are hidden (the slot sets the size), and it can't be pinned.

### 4.2 What the slot mesh tells the app

Model the slot as the visible picture area only: no bezel, no frame. The frame
is a separate mesh.

| From the mesh | Used as |
|---|---|
| Its centre | The screen's centre |
| Width and height | The space the picture fits into (§4.3) |
| Facing (the side towards `NF_Viewer`) | The way the screen faces. An angled side monitor stays angled. |
| A bow (middle further from the seat than the edges) | A curved screen (§4.4) |

The side of the slot facing the seat is its front, whatever its normals say.
Keep slots upright: the app keeps screens vertical, and shows a tilted slot
upright at the same centre.

**A slot without a mesh** (an empty): the screen goes at that point, turned to
face the viewer, at its own size, and flat unless `nf_curve` is set.

### 4.3 Screen shapes: 4:3, 21:9 and so on

The picture always keeps the stream's own shape, as large as fits the slot,
centred:

- A 16:9 stream in a **4:3 slot** fills the width, with bands above and below.
- A 4:3 stream in a **16:9 slot** fills the height, with bands left and right.
- A 21:9 stream in a 16:9 slot fills the width.

The bands show whatever is behind the slot, because the slot's mesh is hidden
while a screen fills it. **Put a black backing 1–2 cm behind each slot** (a
separate, slightly larger dark plane) so the bands look like the screen's
black border, not a hole in the wall.

### 4.4 Curved screens

Two ways:

1. **Model the curve** (recommended). Make the slot a strip with at least 8
   columns, bent into an arc with the edges towards the seat (Blender: Simple
   Deform › Bend around the up axis, then apply it). The app measures the
   radius from the bow, and uses the length along the arc as the width.
2. **Give the radius**: the custom property `nf_curve` on the slot (float,
   metres, at real size). It works on a flat plane or an empty, and wins over
   a modelled curve.

A bow under 1 cm counts as flat, so a slightly uneven or tilted plane stays
flat. For comfort, keep the radius between the viewing distance and about
three times it: a screen 4 m away suits a radius of 4–12 m.

### 4.5 Older names

Rooms made before these names still work: a node starting with `Viewer_Eye`
is the viewer, and `Screen_Centre` with a mesh named `…VIDEO_TARGET` is screen
1. New rooms should use `NF_` names.

## 5. Lighting

Each material is drawn in one of three ways, set by the material's custom
property `nf_light`:

| `nf_light` | What you see | Use it for |
|---|---|---|
| `baked` | The base colour (texture) as it is, **plus** the screen's glow. Room settings and the sun don't apply. | Anything whose lighting you baked: walls, floors, seats. The best-looking choice. |
| `lit` | The base colour lit by the room's base light (`nf_ambient`), the sun and the screen's glow. | Quick tests without baking, or surfaces that should stay dark until the film lights them. |
| `static` | The material exactly as exported, untouched by the screen. | Signs, the view through a window, anything that should never change. |

Without `nf_light`: materials exported **unlit** (`KHR_materials_unlit`) count
as `baked`, and all others as `lit`.

Emission adds to all three: an exit sign glows the same with or without a film
playing.

### 5.1 The screen's glow

The main screen lights the room in real time. The app splits the picture into
six patches (three across, two down) and lights the room with each patch's
average colour, 15 times a second. A red left half of a scene lights the left
wall red; a dark scene leaves the room dark.

- Light falls off with distance and angle: surfaces close to the screen and
  facing it light most.
- There are no shadows: a seat doesn't block the light to the seat behind.
  Rooms read best when most surfaces can see the screen.
- Only the main screen (slot 1) glows; extra screens don't light the room.
- Before the stream starts, the glow is a dim grey.

### 5.2 Baked rooms (recommended)

Baking gives a sunny room, lamps, soft shadows and bounced light, and costs
the headset nothing. In Blender, with Cycles:

1. Light the room the way it should look **with the screen off**: sun through
   the windows, lamps, house lights. Leave out any light standing in for the
   screen; the app adds the screen's glow itself.
2. UV-unwrap each object into a lightmap UV, or one shared atlas, without
   overlapping islands.
3. Bake **Combined** (or **Diffuse** with Direct, Indirect and Color) to an
   image: 1024–2048 px for large surfaces.
4. Use the baked image as each material's **Base Color**, and nothing else.
5. Give each baked material the custom property `nf_light` = `baked`
   (Material Properties › Custom Properties).

For a cinema, bake with the house lights very dim, so the screen's glow is
what lights the room. For a sunny lounge, bake it bright: the screen's glow is
a small extra on top, as in a real sunny room.

### 5.3 Unbaked rooms

Without baking, `lit` materials get one flat base light everywhere
(`nf_ambient`), plus the sun and the screen. Set `nf_ambient` on `NF_Viewer`:
0.02–0.05 for a cinema, 0.2–0.5 for a day room. Flat lighting looks flat; use
it to block out a room, then bake.

### 5.4 The sun

The **first sun lamp** in the file (a glTF directional light, exported with
**Include › Punctual Lights**) lights every `lit` material by its angle, in
its colour and strength. Strength 1–3 (Blender's sun strength) suits most
rooms; Blender's exporter writes it in lux and the app converts it back. It
casts no shadows.

Every other light in the file (point, spot, area, further suns) is removed
when the room loads: on the Quest each real light would cost another pass of
the whole room. Bake them instead, or, for a light that moves or flickers,
make it a glow (§6.4).

### 5.5 What isn't used

Normal maps, roughness, metallic, clearcoat, sheen, transmission, vertex
colours and reflections are ignored, and transparency isn't supported yet:
everything is drawn opaque. Bake the look of these into the base colour.

## 6. Motion and sound

Five ways to bring a room to life, all cheap enough for the Quest.

### 6.1 Animation

**Every animation in the file plays, looping, all at once**, from the moment
the room appears. Use it for a ceiling fan, a slowly turning planet, a
swinging lamp or drifting asteroids.

- Animate **objects** (location, rotation, scale). Skinned characters and
  shape keys work, but cost the headset's CPU every frame: keep them few and
  low-poly.
- Make each loop seamless: the last frame should lead back into the first.
  For a spin, key 0° and 360° with linear interpolation.
- Animated material values (colours, strengths) aren't used: use `nf_flicker`
  and `nf_scroll` instead.
- Don't animate `NF_Viewer` or the screen slots: they're read once, when the
  room loads.
- In Blender, export with **Animation** on. Each object's action becomes its
  own looping animation.

### 6.2 Scrolling textures: `nf_scroll`

A material custom property `nf_scroll` = `[u, v]` slides the material's
texture by that much per second; `[0, 0.25]` moves it a quarter of the
texture upwards every second. The texture must tile.

Use it for stars streaking past a spaceship window, clouds, flowing water, a
scrolling sign. A starfield is usually `nf_light` = `static` with the texture
also used as emission, so it glows on its own.

### 6.3 Flicker: `nf_flicker`

A material custom property `nf_flicker` (0–1) makes its emission flicker like
a flame: `0` is steady, `0.5` dips to half, `1` dips to black. Use it on
flames, candles, a failing neon tube. Each object flickers on its own
rhythm.

### 6.4 Glows: `NF_Glow`

A glow is a point of light that lights the room around it: the firelight on
the logs and floor around a campfire, a desk lamp, a reading light by the
bed. Up to **four** per room; any more are ignored.

Make one of these, named `NF_Glow…` (`NF_Glow_Fire`):

- **A point light** in Blender. Its colour is used, and its radius if it has
  a custom distance. It's drawn by the room's shader, not as a real light,
  so it costs almost nothing.
- **An empty**, with the settings as custom properties.

| Property | Default | Meaning |
|---|---|---|
| `nf_color` | `[1.0, 0.75, 0.5]` (warm white) | Linear colour. Wins over the light's colour. |
| `nf_strength` | `1` | Brightness: `1` lights a white surface right next to it fully. |
| `nf_range` | `3` | Metres at real size; the light fades to nothing at this distance. |
| `nf_flicker` | `0` | 0–1, as `nf_flicker` above. |

A glow lights `lit` and `baked` materials, facing surfaces most, with no
shadows. It can be animated: put it on a moving object and the light moves
with it. For a campfire, use a flickering flame mesh (`nf_flicker`) and a
flickering `NF_Glow` just above it.

### 6.5 Sound: `NF_Sound`

A room can play looping sounds while it shows: rain on the window, a
crackling fire, a ship's engine hum. They stop when the room is switched off
or passthrough comes on.

Blender's exporter can't put sound in a `.glb`, so it's packed in after
export by `tools/pack_room_sounds.py` (Nightfall repo). The room stays one
file.

1. In Blender, add an empty named `NF_Sound…` (`NF_Sound_Rain`), with these
   custom properties:

   | Property | Default | Meaning |
   |---|---|---|
   | `nf_sound` | — | The sound file, relative to the exported `.glb`: `audio/rain.ogg` |
   | `nf_volume` | `0` | dB; `-6` is half as loud |
   | `nf_spatial` | `false` | `true`: the sound comes from the empty, so it moves as you turn. `false`: it plays everywhere, in stereo, as ambience. |
   | `nf_range` | `10` | With `nf_spatial`: metres at real size it carries |

2. Export as usual, then pack:

   ```sh
   python3 pack_room_sounds.py room.glb
   ```

   Each `NF_Sound`'s file goes into the `.glb`. Run it once per export: it
   replaces `nf_sound` with the packed data, so a second run finds nothing to
   pack.

To add a sound without changing the Blender file:

```sh
python3 pack_room_sounds.py room.glb --add rain.ogg --volume -6
python3 pack_room_sounds.py room.glb --add fire.ogg --at 1.2 0.3 -2 --range 4
```

`--at` is in glTF metres (Y up, −Z forward; Blender's X, Z, −Y).

Sounds:

- **Ogg Vorbis** (`.ogg`) is best: small and loops without a gap. MP3 and
  WAV (16-bit PCM) work too; WAV is large.
- Make the loop seamless: the end must run straight into the start.
- Keep it quiet. The stream's own sound plays on top; ambience should sit
  well under it. Start at `-6` dB and adjust on the headset.
- Sounds count towards the 64 MB file limit. A 60-second stereo Ogg is about
  1 MB.
- Use only sound you made or may use.

## 7. Budget

The room shares the Quest's GPU with the stream and AI 3D, and is drawn at
full resolution for both eyes.

| | Limit | Aim for |
|---|---|---|
| Triangles | 300,000 (refused above) | under 50,000 |
| File size | 64 MB (refused above) | under 25 MB |
| Materials | none | under 20; each is a separate draw |
| Textures | none | 2048 px at most, 1024 px for most |
| Objects | none | join static objects that share a material |

Linked duplicates (Alt+D in Blender) are fine, but every copy counts towards
the triangles.

## 8. Exporting from Blender

**File › Export › glTF 2.0**:

| Section | Setting |
|---|---|
| Format | glTF Binary (`.glb`) |
| Include › Limit to | Selected Objects, or Visible Objects with helper collections hidden |
| Include › Data | **Custom Properties** on; **Punctual Lights** on if there's a sun or a glow light; Cameras off |
| Transform | +Y Up on |
| Data › Mesh | Apply Modifiers, UVs and Normals on |
| Data › Material | Export; Images: Automatic |
| Data › Compression | off (Draco isn't supported) |
| Animation | on, if the room has any (§6.1) |

Then check:

- `NF_Viewer` and every `NF_Screen_N` are in the export: Selected Objects
  leaves out empties that aren't selected.
- The custom properties survived: re-import the `.glb` into an empty Blender
  scene and look at them.
- The file name has no spaces (`zigzag_cinema.glb`). A file with a space in
  its name didn't show in the Quest's file picker in testing.

## 9. Testing on the headset

1. Copy the `.glb` to the headset's `Download` folder, over USB or with
   `adb push my_room.glb /sdcard/Download/`.
2. In Nightfall, open **Background › Custom › Import** and pick the file
   (open **Downloads** in the picker). Type a name, then press Enter.
3. Select it and press **Apply**. **Rename** and **Remove** are there too.
4. To share it, upload it at
   [nightfallvr.com/environments](https://nightfallvr.com/environments/). Once
   approved, it appears under **Background › Environments** for everyone.

Check in the headset:

- Your eyes are at the seat, not inside the chair or floating above it.
- `NF_Screen_1` is straight ahead and the picture fills its frame.
- Extra slots show their "off" look, and fill as you add screens from the
  menu.
- A bright, colourful scene lights the room; a dark scene leaves it dark.

With a dev build, the light can be tuned live without re-importing, through
`tools/nf.py eval` (see [agent-testing.md](agent-testing.md)):

```
environment_manager.set("room_ambient", Color(0.1, 0.1, 0.1))
environment_manager.set("room_screen_light", 1.5)
```

Copy the values you like into `nf_ambient` and `nf_screen_light`.

## 10. Examples

### 10.1 A three-monitor desk

A home office with a curved main monitor and two 4:3 side monitors angled in:

```
NF_Viewer               (0, 1.15, 0)          nf_ambient = [0.06, 0.05, 0.045]
NF_Screen_1_Centre      curved strip 1.2 × 0.5 m, 1.5 m radius, at (0, 1.2, -0.85)
NF_Screen_2_Left        plane 0.64 × 0.48 m at (-0.9, 1.2, -0.6), turned 40° in
NF_Screen_3_Right       plane 0.64 × 0.48 m at (0.9, 1.2, -0.6), turned 40° in
Screen_Backings         black planes 1 cm behind each slot
Monitor_Frames          bezels and stands          material nf_light = baked
Desk, Walls, Window     baked                      material nf_light = baked
Window_View             a sky texture              material nf_light = static
Sun                     sun lamp through the window, strength 2
```

In the app:

- The main screen fills the curved centre monitor.
- The side monitors show dark glass until the user adds a second and third
  screen from the menu. Each then appears in its monitor, angled as modelled.
- A 16:9 stream in a 4:3 side monitor fills its width, with the black backing
  above and below.
- Dragging any screen's grab bar turns the whole desk around the user.

### 10.2 A spaceship lounge with a campfire

```
NF_Viewer               seat on the deck          nf_ambient = 0.03
NF_Screen_1             plane 3.2 × 1.8 m, hanging in front of the window
Window_Stars            a tiling star texture     nf_light = static, nf_scroll = [0, 0.35]
Hull, Deck              baked                     nf_light = baked
Logs                    baked                     nf_light = baked
Flame                   orange emission           nf_light = static, nf_flicker = 0.5
NF_Glow_Fire            point light above the flame, orange
                        nf_range = 3.5, nf_strength = 1.5, nf_flicker = 0.5
Beacon                  a light on the ceiling, turning once every 4 s (animation)
```

Stars stream past the window behind the screen, the fire flickers and lights
the logs and deck around it, and the film lights the room as usual.

### 10.3 A bedroom for lying down

Rooms are always upright, and lying down in one works as it is: put
`NF_Viewer` at the eyes of someone lying on the bed, and leave out the screen
slots. The user's screens then float wherever they put them, for example
above them on the ceiling, and move as usual. A bedside lamp is a good
`NF_Glow`, and rain at the window a good `NF_Sound` (§6.5).

Recentering turns the room to the way the user's head faces left or right.
Looking straight up at the ceiling, that direction is unreliable, so recenter
while looking along the bed towards its foot, then lie back.

Lying down, it's easier to turn the room with the right thumbstick (push it
left or right): it turns the room smoothly around the user, and floating
screens stay where they are.

## 11. Reference

| Name or property | On | Meaning |
|---|---|---|
| `NF_Viewer…` | empty | The user's eyes |
| `nf_ambient` | `NF_Viewer` | Base light for `lit` materials: float or `[r, g, b]`, linear |
| `nf_screen_light` | `NF_Viewer` | Screen glow multiplier |
| `NF_Screen_<n>…` | mesh or empty | Screen slot `n`, filled in order |
| `nf_curve` | `NF_Screen_<n>` | Curve radius in metres at real size; overrides a modelled curve |
| `nf_light` | material | `baked`, `lit` or `static` |
| `nf_scroll` | material | Texture scroll, `[u, v]` per second |
| `nf_flicker` | material | Emission flicker, 0–1 |
| `NF_Glow…` | point light or empty | A glow, up to four (`nf_color`, `nf_strength`, `nf_range`, `nf_flicker`) |
| `NF_Sound…` | empty | A looping sound, packed by `pack_room_sounds.py` (`nf_sound`, `nf_volume`, `nf_spatial`, `nf_range`) |
| Animations | file | All play, looping |
| Directional light | node | The room's sun (the first one only) |
| `Viewer_Eye…` | empty | Older name for `NF_Viewer` |
| `Screen_Centre` and a `…VIDEO_TARGET` mesh | empty and mesh | Older name for `NF_Screen_1` |

Names are matched by prefix, ignoring case. Custom properties are read from
the glTF `extras`.
