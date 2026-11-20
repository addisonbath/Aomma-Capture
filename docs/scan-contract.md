# Scan and layer contract

Version: 0.3 (draft)

This is the interface between AommACapture (producer of scans) and AommA
(consumer of scans, producer of generated-object layers). The two projects live
in separate repositories and share nothing but this contract. Each side writes
only the files it owns and treats the other's as read-only.

"Current" below means what the capture app writes today. "Planned" marks
agreed direction that no code produces yet. Verify against the code before
relying on a planned item.

## Conventions

- **Units**: metres.
- **Up axis**: +Y (matches RoomPlan and `MeshUSDWriter`: `metersPerUnit = 1`, `upAxis = "Y"`).
- **Handedness**: right-handed, as in ARKit.
- **World frame**: every file in a scan is expressed in one ARKit world frame,
  the one the mesh pass relocalizes into. Layers written by other tools must
  be in this same frame.
- **Matrices**: flat arrays of 16 floats, column-major, as in `frames.json`,
  `shots.json` and `diagnostics.json`. `rooms.json` is RoomPlan's own encoding
  of `CapturedRoom`; read its matrices as column-major, flat or as four columns.
- **Alignment caveat**: `parametric.usdz` and `mesh.usda` agree to roughly 1 to 2 cm
  for one room, but 10 to 30 cm across a multi-room scan, not fixable by one
  rigid transform (see CLAUDE.md). A consumer must not assume the layers
  line up exactly. Prefer `mesh.usda` where accuracy matters.

## Scan folder

Written under the app's Documents directory as `Scan-<unix timestamp>/`.
"Send scan to AommA" zips the folder (holding the folder itself) and posts it to
AommA's `POST /scans`, which unpacks it into AommA's `scans/`. If a room name is
typed, the folder is named `Scan-<room>-<unix timestamp>` there, the form
`aomma import-capture` reads the room name from.

```
Scan-<timestamp>/
  manifest.json        planned
  capture.json         what made the scan and what it holds
  parametric.usdz      level 1: RoomPlan parametric geometry
  rooms.json           RoomPlan's CapturedRoom array, raw, in ARKit world space
  mesh.usda            level 2: LiDAR mesh, one Mesh prim per ARKit chunk
  diagnostics.json     alignment diagnostics (raw RoomPlan walls, pose samples)
  frames/
    frames.json        index of keyframes
    <nnnnnn>.jpg       colour image, sRGB, upright, quality 0.95, with EXIF
    <nnnnnn>.depth     raw little-endian Float32 metres, row-major, no header
    <nnnnnn>.conf      raw UInt8 ARConfidenceLevel (0 low, 1 medium, 2 high), row-major
  shots/
    shots.json         index of test shots
    <nnn>.jpg          full-resolution still, sRGB, upright, quality 0.95, with EXIF
    <nnn>.depth        as for keyframes
    <nnn>.conf         as for keyframes
```

`<nnnnnn>` is a six-digit zero-padded index, shared by a frame's three files;
shots use a three-digit index the same way. `.depth` and `.conf` are absent if
the device produced no scene depth.

Each JPEG carries ARKit's EXIF for its frame (`ARFrame.exifData`: exposure,
ISO, focal length, lens and so on) and TIFF make "Apple", model (the device
identifier, as in `capture.json`) and software "AommACapture <version>".
Because the pixels are stored upright, the orientation tag is always 1 and
`PixelXDimension`/`PixelYDimension` give the stored size. EXIF focal length
is the lens's nominal value; use `intrinsics` for geometry.

`frames/` and `shots/` are written during
the mesh pass; the files at the top level are written on export, which the
app does automatically after each room and after the mesh pass, overwriting
the previous export.

### `manifest.json` (planned)

Not written yet. It should be added before AommA depends on a scan:

```json
{
  "contractVersion": "0.1",
  "scanId": "Scan-1760000000",
  "createdAt": "2026-11-16T12:00:00Z",
  "producer": { "app": "AommACapture", "version": "0.1.0", "device": "iPad8,xx" },
  "files": { "parametric": "parametric.usdz", "mesh": "mesh.usda", "frames": "frames/frames.json" }
}
```

A consumer must reject a manifest whose major `contractVersion` it does not
know, and ignore unknown fields. Until the manifest exists, treat a scan with
no `manifest.json` as version 0.1.

### `capture.json`

Written on every export (`captureInfo()` in `CaptureModel.swift`):

| Field | Type | Meaning |
| --- | --- | --- |
| `app` | object | `version` (`CFBundleShortVersionString`) and `build` (`CFBundleVersion`) |
| `device` | string | model identifier, e.g. "iPhone16,1" |
| `os` | string | iOS version |
| `created` | string | the scan's start time, ISO 8601 |
| `rooms` | number | rooms in `rooms.json` |
| `shots` | number | entries in `shots/shots.json` |
| `keyframes` | number | entries in `frames/frames.json` |
| `marker` | object | the printed marker board for reference shots (below) |
| `files` | [string] | every file in the scan folder at export, relative to it, except `capture.json` |

`marker` describes the ChArUco board printed by `Tools/make_marker_board.py`
(`MarkerBoard.swift`). It is written for every scan. Older scans have no `marker`.
Whether the board is in a shot is found by detecting it in the image, not from
`markerUp`.

```json
"marker": {"type": "charuco", "dictionary": "DICT_5X5_100", "squaresX": 5, "squaresY": 7,
           "squareMillimetres": 35.0, "markerMillimetres": 26.0, "measuredSquareMillimetres": 34.8}
```

`dictionary` is an OpenCV `cv2.aruco` dictionary name. `squaresX` counts squares
across the board's short side, as passed to `cv2.aruco.CharucoBoard((squaresX, squaresY), ...)`.
`squareMillimetres` and `markerMillimetres` are the board as designed (175 x 245 mm);
`measuredSquareMillimetres` is one printed square measured with a ruler, or `null`.
Use the measured value for scale when present. The app keeps the last value typed
as the default for the next scan, and starts from the designed size, so a value equal
to `squareMillimetres` may not have been measured.

### `rooms.json`

The `[CapturedRoom]` array from RoomPlan, encoded with `JSONEncoder`, before
`StructureBuilder` places the rooms. Walls, doors, windows, openings and
objects carry their transform, dimensions and category, in ARKit world space:
the same space as keyframe and shot poses. Each room may still be in its own
frame (see the alignment caveat); with a single RoomPlan run there is one.
Prefer this to `parametric.usdz` for measurements.

### `frames/frames.json`

A JSON array, one object per keyframe (`RecordedFrame` in `FrameRecorder.swift`):

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string | base name of the frame's files |
| `timestamp` | number | ARKit frame timestamp, seconds |
| `transform` | 16 floats | camera-to-world, column-major, in the scan's world frame |
| `intrinsics` | 9 floats | 3x3 intrinsics, column-major, in pixels of the colour image |
| `exposureDuration` | number | seconds |
| `estimatedBlur` | number | estimated motion blur in colour-image pixels |
| `imageSize` | [w, h] | colour image size |
| `depthSize` | [w, h] | depth and confidence size; empty array if no depth |

Camera axes: x right, y up, looking down -z, relative to the stored (upright)
image. Image, depth, confidence, intrinsics and pose are rotated together, so
each frame is self-consistent. The depth map is lower resolution than the
image: scale intrinsics by `depthSize / imageSize` to unproject it.

"Upright" is chosen from gravity: the rotation that puts world up (+Y) nearest
the top of the image. When the camera points within 15 degrees of straight up
or down, it falls back to the interface orientation. Scans made before
version 0.2 used the interface orientation only, and some came out sideways.

### `shots/shots.json`

Test shots: stills taken on demand during the mesh pass, from where a person
would take a photo, as ground truth for AommA. A JSON array; each object has
every field of `frames.json`, with the same conventions, plus:

| Field | Type | Meaning |
| --- | --- | --- |
| `label` | string | short description typed in the app, or "" |
| `role` | string | "input" (where a person would take a photo; given to a run) or "reference" (other positions; only for judging) |
| `markerUp` | bool | whether the user marked the printed marker as up in the room. Planned: removed; AommA does not read it |
| `highResolution` | bool | whether `captureHighResolutionFrame` gave the image; if false it is the video frame |
| `depthTimestamp` | number | timestamp of the frame the depth and confidence came from |
| `depthTransform` | 16 floats | that frame's camera-to-world transform, turned like the image |
| `rotation` | string | rotation applied: "none", "clockwise", "half", "counterclockwise" |
| `trackingState` | string | ARKit tracking state when taken |
| `worldMappingStatus` | string | "notAvailable", "limited", "extending" or "mapped" |

`role` and `markerUp` are absent from scans made before version 0.3; read
such shots as `"input"`. The app guides reference shots with the marker up first,
then input shots with it down, and warns but does not block an input shot taken with
`markerUp` true. `markerUp` is what the user said, not a detection, and adds nothing
the role does not: a consumer that needs to know whether the board is in a shot
detects it (OpenCV `CharucoDetector` with the `marker` definition). Planned: the
app drops the toggle and the field, keeping the prompt to take the board down
before input shots.

A high-resolution frame often has no depth of its own, so the depth may come
from the latest video frame: `timestamp` and `depthTimestamp` then differ, and
the depth should be unprojected with `depthTransform`, not `transform`. Both
frames come from the same camera, so `intrinsics` scaled by
`depthSize / imageSize` apply to the depth.

### `diagnostics.json`

Debug data for checking alignment (`CaptureDiagnostics`): `rawWalls` (per room,
each wall's `transform` and `dimensions` as RoomPlan returned them) and
`switchSamples` (camera poses across the pass change), and `sessionEvents`
(mesh-pass session events: `time` in seconds since boot, `kind`, `detail`,
`meshAnchors`; kinds include `interrupted`, `interruptionEnded`,
`trackingState`, `meshAnchorRemoved`, `meshAnchorCountDropped`, `failed` and
`memoryWarning`). During the mesh pass it is rewritten within a second of a
new event, so it survives the app being killed. Consumers should not depend
on it.

### USD files

- `parametric.usdz`: RoomPlan's built-in export. Its prim structure is
  RoomPlan's, not ours; do not rely on prim names yet.
- `mesh.usda`: `/Mesh` Xform containing `Mesh` prims `Chunk_<index>`, with
  points already in world space. Y up, metres.

Both are stopgaps until the OpenUSD core replaces them; the file names and the
conventions above are what to rely on.

## Layers

AommACapture treats USD layers as the unit of ownership and merge. Each layer
has one writer.

| Layer | Writer | Reader | Status |
| --- | --- | --- | --- |
| `parametric.usdz`, `mesh.usda` | AommACapture | AommA | current |
| `aomma.usda` | AommA | AommACapture | planned |
| `edits.usda` | AommACapture | AommA | planned |

Composition order, strongest first: `edits.usda`, `aomma.usda`, scan layers.
A user edit therefore always wins over generated content, and a re-run of
AommA never overwrites `edits.usda`.

### `aomma.usda` (planned)

Generated objects, laid out in the scan's world frame (same units, up axis and
origin). Each generated prim, and the layer's root, carries provenance as USD
`customData`:

```
customData = {
    string aomma:runId = "<run folder name>"
    string aomma:source = "<source image or scan id>"
    string aomma:contractVersion = "0.1"
}
```

Each object prim's own `customData` adds `aomma:objectId`, a stable ID that
survives re-runs when AommA regenerates the same object, so edits can refer to it.

### `edits.usda` (planned)

Overrides written by the user in AommACapture: moved, deleted or approved
prims, authored as `over` on the `aomma.usda` prim paths. AommA reads it as
hard constraints on the next run and must not write it.

## Compatibility

- Additive changes (new optional fields, new files) bump the minor version.
- Changed or removed fields, or changed conventions (units, axes, frames), bump the major version.
- Test fixture: one real scan folder, kept small, is checked in under
  `fixtures/` in this repo (planned). AommA's tests should load a copy, and
  this repo's exporter should be checked against the same layout.

## Open questions

- Where the canonical copy of this document lives once AommA depends on it
  (this repo for now).
- Whether the world frame should be anchored to a real-world location (the
  Location aligned requirement) before the first consumer, and how that is recorded in the manifest.
- Whether `parametric.usdz` and `mesh.usda` stay separate files or become
  variants of one layered scene.
