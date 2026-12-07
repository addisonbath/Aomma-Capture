# Scan and layer contract

Version: 0.11 (draft)

0.11 (asked for by AommA, December 2026) runs scans with ARKit's autofocus off
and adds `focus` to each keyframe and shot: whether focus was locked and the
lens position. The stills carry radial distortion that ARKit's pinhole
intrinsics leave out, and it shifts as the lens moves; with the lens fixed,
one distortion fit (k1, k2 over a scan's board views) holds for the whole scan.
Additive; older scans lack `focus` and ran with autofocus on.

0.10 (agreed with AommA, December 2026) has the app write every shot's `role`
as `"auto"`: the person no longer chooses input or reference. AommA detects the
marker board in each shot; a shot that shows it is never given to a run and
counts toward scale, and which of the other shots are held back for judging is
chosen by AommA's seeded split code. `"auto"` rather than no `role`, because a
reader treats a missing role as `"input"`; a reader that does not know `"auto"`
should use such shots for neither. Scans up to 0.9 keep the roles the app wrote.

0.9 adds `lightEstimate` to each keyframe in `frames/frames.json` and each shot
in `shots/shots.json`: ARKit's ambient intensity and colour temperature when it
was taken. It also adds `shots.usda` (iOS, manifest role `shotCameras`): each
shot as a USD camera at its final pose, lined up with `mesh.usda`, with its
photo on a plane in front of it and its light estimate. Both additive; older
scans lack them. Not yet agreed with AommA, which reads neither.
Experimental in 0.9: an ARKit environment probe at each shot, saved as
`probes/<nnn>.exr` and described by the shot's `environmentProbe` (below).
Optional in the app at first (off by default), then always on from December 2026;
scans in between may lack them.

0.8 (agreed 4 December 2026 with AommA's chapter 2, `PLAN-pivot.md` there)
makes iOS capture one ARKit session: meshing, keyframes and shots from the start, no RoomPlan pass. Why: RoomPlan
runs with meshing off, so today's second pass restarts tracking and relocalizes from a world map, the cause of rooms
in separate frames and most of `diagnostics.json`; and AommA now solves walls from the mesh and depth itself.
- `rooms.json` and `parametric.usdz` are no longer written. They were already iOS-only (visionOS scans never had
  them) and `manifest.files` lists only what a scan holds, so their absence is a minor change. Old scans keep them;
  AommA reads none of it.
- `diagnostics.json` loses `rawWalls` and `switchSamples` (there is no pass change); `sessionEvents`, `finalPoses`
  and `meshPerformance` stay.
- Unchanged and relied on: keyframes and shots with depth and confidence, poses in the final world map (0.7's
  anchors), shot roles, `mesh.usda` with per-face class and coverage. AommA judges a scan by these contents, not by
  its version number: a scan missing one is refused for the inputs that need it.
- Open, not agreed: a live check that each input shot has two or three reference views; tagging surfaces (wall,
  built-in, window, mirror, door) and flagging mirrors and glass; a light estimate per shot (added in 0.9, for keyframes too); a held-out flag set at
  capture.

0.7 puts keyframe and shot poses in ARKit's final world map: `transform` (and
a shot's `depthTransform`) are corrected when the session ends, by an anchor
placed when the frame was taken, and new fields keep the capture-time pose and
say how far it moved. Names, frame and units are unchanged.

0.6 added `primvars:aomma:coverage` to iOS `mesh.usda`: how well each face was
measured by LiDAR depth during the mesh pass (from 0.8, during the scan).

0.5 added `GET /scans/<scan>/runs` and a chosen run's result, so a review can be of any
run of a scan, not only the newest.

This is the interface between AommACapture (producer of scans and reviews) and AommA
(consumer of scans and reviews, producer of generated-object layers). The two projects live
in separate repositories and share nothing but this contract. Each side writes
only the files it owns and treats the other's as read-only.

"Current" below means what the capture app writes today. "Planned" marks
agreed direction that no code produces yet. Verify against the code before
relying on a planned item.

## Conventions

- **Units**: metres.
- **Up axis**: +Y (matches ARKit and `MeshUSDWriter`: `metersPerUnit = 1`, `upAxis = "Y"`).
- **Handedness**: right-handed, as in ARKit.
- **World frame**: every file in a scan is expressed in one ARKit world frame:
  on iOS the session's world frame (from 0.8 its origin is where the scan
  started; before, the frame the mesh pass relocalized into), on visionOS the
  session's world frame while recording (its origin is near where the app opened).
  Layers written by other tools must be in this same frame. Both platforms'
  frames are gravity-aligned (+Y up), so two scans of one room differ by a turn
  about +Y and a translation only.
- **Matrices**: flat arrays of 16 floats, column-major, as in `frames.json`,
  `shots.json` and `diagnostics.json`. `rooms.json` (before 0.8) is RoomPlan's own encoding
  of `CapturedRoom`; read its matrices as column-major, flat or as four columns.
- **Alignment caveat** (iOS scans before 0.8): `parametric.usdz` and `mesh.usda` agree to roughly 1 to 2 cm
  for one room, but 10 to 30 cm across a multi-room scan, not fixable by one
  rigid transform (see CLAUDE.md). A consumer must not assume the layers
  line up exactly. Prefer `mesh.usda` where accuracy matters.

## Scan folder

Written under the app's Documents directory as `Scan-<unix timestamp>/`, by the
iOS app or the visionOS app. `manifest.json` says which (`producer.platform`);
the files each writes differ, as marked below.
"Send scan to AommA" zips the folder (holding the folder itself) and posts it to
AommA's `POST /scans`, which unpacks it into AommA's `scans/`. If a room name is
typed, the folder is named `Scan-<room>-<unix timestamp>` there, the form
`aomma import-capture` reads the room name from.

```
Scan-<timestamp>/
  manifest.json        both: contract version, producer, files by role
  capture.json         both: what made the scan and what it holds
  parametric.usdz      iOS before 0.8: level 1, RoomPlan parametric geometry
  rooms.json           iOS before 0.8: RoomPlan's CapturedRoom array, raw, in ARKit world space
  mesh.usda            both: level 2 mesh, one Mesh prim per ARKit chunk, faces classified
  shots.usda           iOS from 0.9, if there are shots: one Camera prim per shot, with its photo and light estimate
  probes/              iOS from 0.9, experimental: one environment map per shot
    <nnn>.exr          lat-long, half-float linear RGB, OpenEXR orientation, world +Y up
  diagnostics.json     iOS: session diagnostics (events, load, final-pose summary)
  planes.json          visionOS: plane anchors
  roomsVision.json     visionOS: room anchors
  poses.json           visionOS: head-pose trajectory
  frames/              iOS only, as is shots/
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

`frames/` and `shots/` are written while scanning; the files at the top
level are written on export, which the iOS app does automatically when the
scan ends (before 0.8, after each room and after the mesh pass, overwriting
the previous export). The visionOS app writes everything once, when recording ends.

### `manifest.json`

Written on every export, before `capture.json` (`ScanFolder.writeManifest` in `CaptureKit`):

```json
{
  "contractVersion": "0.8",
  "scanId": "Scan-1760000000",
  "createdAt": "2026-11-16T12:00:00Z",
  "producer": { "app": "AommACapture", "version": "0.1", "build": "1", "device": "iPad8,9", "platform": "iOS" },
  "files": { "mesh": "mesh.usda", "frames": "frames/frames.json", "shots": "shots/shots.json", "diagnostics": "diagnostics.json" }
}
```

`platform` is "iOS" or "visionOS". `files` maps each role the scan holds to its
path; the roles are `parametric`, `rooms`, `mesh`, `frames`, `shots`,
`shotCameras` (`shots.usda`, from 0.9), `diagnostics`, `planes`, `roomsVision` and `poses` (`parametric` and `rooms`
only in iOS scans before 0.8). A consumer must reject a
manifest whose major `contractVersion` it does not know, and ignore unknown
fields. Treat a scan with no `manifest.json` (made before 0.4) as version 0.3
from iOS.

### `capture.json`

Written on every export (`CaptureInfo` in `CaptureKit`). Counts a platform does not produce are left out:

| Field | Type | Meaning |
| --- | --- | --- |
| `app` | object | `version` (`CFBundleShortVersionString`) and `build` (`CFBundleVersion`) |
| `device` | string | model identifier, e.g. "iPhone16,1" |
| `os` | string | OS version |
| `platform` | string | "iOS" or "visionOS" (from 0.4) |
| `created` | string | the scan's start time, ISO 8601 |
| `rooms` | number | visionOS: rooms in `roomsVision.json`; iOS before 0.8: rooms in `rooms.json` |
| `shots` | number | iOS: entries in `shots/shots.json` |
| `keyframes` | number | iOS: entries in `frames/frames.json` |
| `planes` | number | visionOS: entries in `planes.json` |
| `poses` | number | visionOS: entries in `poses.json` |
| `marker` | object | iOS: the printed marker board for reference shots (below) |
| `files` | [string] | every file in the scan folder at export, relative to it, except `capture.json` |

`marker` describes the ChArUco board printed by `Tools/make_marker_board.py`
(`MarkerBoard.swift`). It is written for every iOS scan. Older scans have no `marker`.
Whether the board is in a shot is found by detecting it in the image.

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

### `rooms.json` (iOS before 0.8)

Not written from 0.8; older scans keep it. The `[CapturedRoom]` array from RoomPlan, encoded with `JSONEncoder`, before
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
| `captureTransform` | 16 floats | from 0.7: `transform` as it was when the frame was taken |
| `poseSource` | string | from 0.7: "anchor" (`transform` is the final, anchor-corrected pose) or "capture" (it is `captureTransform`) |
| `poseCorrection` | object | from 0.7, when `poseSource` is "anchor": `translationCm` and `rotationDegrees`, how far the pose moved from `captureTransform` |
| `poseAnchor` | string | from 0.7, when `poseSource` is "anchor": `name` of the keyframe or shot whose anchor gave the correction |
| `poseNote` | string | from 0.7, optional: why the pose is not, or may not be, final: "notCorrected" (the session did not finish), "anchorMissing", or "tracking: <state>" (the session ended without normal tracking; the pose is still corrected) |
| `focus` | object | from 0.11: `locked` (bool, true when the scan ran with autofocus off) and `lensPosition` (`AVCaptureDevice.lensPosition`, 0 nearest to 1 farthest, when the frame was recorded; absent if ARKit gave no capture device). Scans before 0.11 lack it and ran with autofocus on |
| `lightEstimate` | object | from 0.9, absent if ARKit gave none: `ambientIntensity` (lumens; about 1000 is a well-lit scene), `ambientColorTemperature` (kelvin; 6500 is neutral) and `timestamp` (the frame it came from; for a shot, its own, or the latest video frame's if the high-resolution frame had none). An all-zero estimate, which ARKit gives before it has estimated, is treated as none; shots from earlier builds may record zeros, which mean no estimate |

Poses are in ARKit's final world map (from 0.7). ARKit refines its map as the
scan goes on and can shift it by several centimetres partway through (scan
Living3: about 5 cm between two shots 4 seconds apart, with normal tracking
throughout), so a pose recorded at capture time can disagree with poses
recorded after the shift, and with the mesh. The app places an `ARAnchor` at
the camera's pose when it takes a shot, and at a keyframe at least 0.5 m or
2 s from the last keyframe that got one. ARKit keeps anchors in step with its
map. When the scan ends (before 0.8, the mesh pass), before export, each anchor's change since it was
placed (a world-side transform, `now * placed⁻¹`) is applied to its pose; a
keyframe without an anchor takes the change of the anchored keyframe nearest in
time. The change multiplies from the left, so it commutes with the image
rotation. Until then the file holds the capture-time poses with `poseSource`
"capture" and `poseNote` "notCorrected", which is what a scan keeps if the app
stops before the scan ends. A scan made before 0.7 has none of these
fields: read it as `poseSource` "capture".

Camera axes: x right, y up, looking down -z, relative to the stored (upright)
image. Image, depth, confidence, intrinsics and pose are rotated together, so
each frame is self-consistent. The depth map is lower resolution than the
image: scale intrinsics by `depthSize / imageSize` to unproject it.

"Upright" is chosen from gravity: the rotation that puts world up (+Y) nearest
the top of the image. When the camera points within 15 degrees of straight up
or down, it falls back to the interface orientation. Scans made before
version 0.2 used the interface orientation only, and some came out sideways.

### `shots/shots.json`

Test shots: stills taken on demand while scanning, from where a person
would take a photo, as ground truth for AommA. A JSON array; each object has
every field of `frames.json`, with the same conventions, plus:

| Field | Type | Meaning |
| --- | --- | --- |
| `label` | string | short description typed in the app, or "" |
| `role` | string | from 0.10 always "auto" (AommA assigns the role, see below); up to 0.9 "input" (where a person would take a photo; given to a run) or "reference" (other positions, showing the board; only for judging) |
| `highResolution` | bool | whether `captureHighResolutionFrame` gave the image; if false it is the video frame |
| `depthTimestamp` | number | timestamp of the frame the depth and confidence came from |
| `depthTransform` | 16 floats | that frame's camera-to-world transform, turned like the image; from 0.7 corrected with `transform` by the same anchor |
| `captureDepthTransform` | 16 floats | from 0.7: `depthTransform` as it was when the shot was taken |
| `rotation` | string | rotation applied: "none", "clockwise", "half", "counterclockwise" |
| `trackingState` | string | ARKit tracking state when taken |
| `worldMappingStatus` | string | "notAvailable", "limited", "extending" or "mapped" |
| `environmentProbe` | object | from 0.9, experimental, absent if the shot has no probe: `file` (the EXR, relative to the scan folder; absent if none was written), `center` (3 floats, world, final map), `extent` (3 floats, metres), `cubeSize` (texels per cube face), `pixelFormat` (ARKit's texture format), `note` ("noTexture" or "failed: <error>" when there is no file) |

From 0.10 `role` is `"auto"`: the app asks for 4 to 6 shots of the board from
different spots and distances, then shots around the room, and records no
role of its own. A shot that shows the board must not be given to a run; which
of the rest are held back is the consumer's choice. Up to 0.9 the person chose:
reference shots were assumed to show the board and input shots not to.
`role` is absent from scans made before version 0.3; read such shots as
`"input"`. A consumer that needs to know whether the
board is in a shot detects it (OpenCV `CharucoDetector` with the `marker`
definition). Scans up to early 0.4 also have a `markerUp` bool, what the user
said rather than a detection; ignore it.

An environment probe (experimental, from 0.9) is an `AREnvironmentProbeAnchor`
the app places at the shot's camera position, aligned with the world axes, with
a 4 m extent. ARKit fills its cube map in the background from what the camera
has seen, and guesses directions it has not (with a learned model). When the
scan ends, the app reads each probe's latest texture and writes it as a
lat-long EXR twice as wide as high (height twice the cube face size, at most
512), in OpenEXR's orientation, which UsdLux's `DomeLight` uses with +Y up:
the image centre is world +Z, a quarter of the width left of centre +X, the
top row +Y. Values are linear and HDR when ARKit gives a half-float texture,
but in no calibrated unit, and depend on the camera's exposure: use them for
the direction and relative strength of light, not absolute brightness. The map
covers everything seen until the scan ended, not only at the shot. ARKit's
cube texture is addressed with the probe's z negated; maps from builds before
that was corrected (December 2026) are mirrored left to right, every direction
(x, y, z) appearing where (x, y, -z) belongs. `Tools/check_probe_orientation.swift`
marks each shot camera's direction on its map, beside the shot photo, to check
this.

A high-resolution frame often has no depth of its own, so the depth may come
from the latest video frame: `timestamp` and `depthTimestamp` then differ, and
the depth should be unprojected with `depthTransform`, not `transform`. Both
frames come from the same camera, so `intrinsics` scaled by
`depthSize / imageSize` apply to the depth.

### `diagnostics.json`

Debug data (`CaptureDiagnostics`): `sessionEvents`
(session events while scanning: `time` in seconds since boot, `kind`, `detail`,
`meshAnchors`; kinds include `interrupted`, `interruptionEnded`,
`trackingState`, `meshAnchorRemoved`, `meshAnchorCountDropped`, `failed`,
`memoryWarning` and, from 0.7, `poseAnchorsMoved`: ARKit moved pose anchors by
at least 2 mm or 0.1 degrees since the last check, about once a second, with
the largest move and the shots moved), from 0.7 `finalPoses` (the last frame's
`trackingState`, `poseAnchors` in it, and for `keyframes` and `shots`: `total`,
`anchored`, `maxTranslationCm`, `maxRotationDegrees`), from 0.9 `environmentProbes` (whether the scan placed
environment probes at shots; always true once the app stopped making them optional), and from 0.6 `meshPerformance` (about every 5 seconds of the
scan: mesh anchor updates, recolours, vertices coloured, colouring time
off the render thread and time putting meshes on screen on it, rendered frames, depth maps added to coverage and their time, coverage cells
and the share well measured). While scanning it is rewritten within a second of a
new event, so it survives the app being killed. Consumers should not depend
on it. Scans before 0.8 also have `rawWalls` (per room, each wall's
`transform` and `dimensions` as RoomPlan returned them) and `switchSamples`
(camera poses across the change from room pass to mesh pass).

### `planes.json` (visionOS)

A JSON array, one object per plane anchor seen while recording:

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | string | anchor UUID |
| `transform` | 16 floats | plane-to-world; the plane lies in its x-z plane, normal +Y |
| `alignment` | string | "horizontal", "vertical" or "slanted" |
| `classification` | string | surface class name, such as "wall" |
| `extent` | object | `width`, `height` (metres) and `transform` (extent-to-plane, 16 floats) |
| `vertices` | [[x, y, z]] | the plane's outline mesh, world space |
| `faces` | [int] | triangle indices into `vertices`, three per face |
| `room` | string or absent | the room anchor listing this plane |

### `roomsVision.json` (visionOS)

A JSON array, one object per room anchor (`RoomTrackingProvider`): `id`,
`transform` (16 floats), `isCurrentRoom`, `planeAnchorIDs`, `meshAnchorIDs`, and
the room's boundary mesh as `vertices` (world space) and `faces`. These are
the system's room outlines, not parametric walls: there are no doors, windows
or objects as in `rooms.json`.

### `poses.json` (visionOS)

A JSON array of head poses sampled at 10 Hz while recording: `timestamp`
(seconds since boot) and `transform` (device-to-world, 16 floats; x right,
y up, looking down -z). They show where a person stood and looked.

### USD files

- `parametric.usdz` (iOS before 0.8): RoomPlan's built-in export. Its prim structure is
  RoomPlan's, not ours; do not rely on prim names yet.
- `mesh.usda`: `/Mesh` Xform containing `Mesh` prims `Chunk_<index>`, with
  points already in world space. Y up, metres. From 0.4, each prim whose mesh
  was classified also has `int[] primvars:aomma:classification` with
  `interpolation = "uniform"`: one value per face, numbered as below. iOS scans
  get it when the device supports classified meshing; visionOS scans always.
  From 0.6, iOS scans also have `float[] primvars:aomma:coverage` with
  `interpolation = "uniform"`: one value per face from 0 (never measured) to
  1 (well measured), to two decimals. ARKit's mesh has no confidence of its own,
  so this stands in for one: `CoverageGrid` in `CaptureKit` adds up, in 5 cm
  cells, the scan's LiDAR depth samples by confidence (high 1, medium 0.25,
  low 0), range (full to 2 m, none beyond 5 m) and angle to the surface (none
  beyond about 73 degrees). A face scores 1 once its cell has the equivalent of
  five good views from at least two directions, and at most 0.6 from one.
  Depth taken while tracking was settling or the camera moved fast is not
  counted. Low values mark surfaces ARKit filled in or saw poorly; prefer
  high-coverage faces for measurement. visionOS scans have no coverage, as
  visionOS gives no depth.
  `MeshUSDReader` in `CaptureKit` reads this file back.

- `shots.usda` (iOS, from 0.9; `ShotUSDWriter` in `CaptureKit`): `/Shots`
  Xform containing a `Camera` prim `Shot_<name>` per shot in `shots.json`,
  written on export, after poses are corrected. Y up, metres, the scan's world
  frame, so it composes with `mesh.usda` as is. `xformOp:transform` is the
  shot's final `transform`: a USD camera looks down -z with y up, as ARKit's
  camera axes for the upright image. The lens comes from `intrinsics`:
  `horizontalAperture` 36, `focalLength` `fx * 36 / width`, `verticalAperture`
  `height * focalLength / fy`, and aperture offsets for the principal point
  (`(width/2 - cx) * 36 / width` and `(cy - height/2) * focalLength / fy`), so
  USD's projection gives the same pixels as `intrinsics`; only these ratios
  matter. Custom attributes: `aomma:shot:name`, `role`, `label`, `image` (asset
  path, relative to the scan folder), `timestamp`, `poseSource`, and, when the
  shot has a light estimate, `aomma:light:ambientIntensity` (lumens) and
  `aomma:light:ambientColorTemperature` (kelvin), and, when it has an
  environment probe (experimental), `aomma:light:environment`, the asset path
  of its EXR. That is a texture to make a `DomeLight` from when rendering from
  that shot; the layer authors no lights, since every dome light in a stage
  adds to the others. A child `Mesh` `Image` shows
  the photo on a quad 0.3 m in front of the camera that exactly fills its view
  (unlit: a `UsdPreviewSurface` emitting a `UsdUVTexture` of the JPEG), with
  `purpose = "guide"`, so viewers hide it unless guides are shown and
  consumers should skip it. It is for looking at, not measuring; `shots.json` is the full record. The light
  values are ARKit's per-view ambient estimate, not a scene light, so they are
  not authored as UsdLux.

Surface classes (`SurfaceClass` in `CaptureKit`; each app maps its platform's
enum by case, not raw value): 0 none, 1 wall, 2 floor, 3 ceiling, 4 table,
5 seat, 6 window, 7 door, 8 stairs, 9 bed, 10 cabinet, 11 homeAppliance, 12 tv,
13 plant. Values 8 and up only come from visionOS.

These are stopgaps until the OpenUSD core replaces them; the file names and the
conventions above are what to rely on.

## Layers

AommACapture treats USD layers as the unit of ownership and merge. Each layer
has one writer.

| Layer | Writer | Reader | Status |
| --- | --- | --- | --- |
| `mesh.usda` | AommACapture | AommA | current |
| `parametric.usdz` | AommACapture | AommA | before 0.8 only |
| `shots.usda` | AommACapture | AommA, viewers | from 0.9; not yet read by AommA |
| `aomma.usda` | AommA | AommACapture | current (AommA side); read through `scene.usdz` and `result.json` |
| `edits.usda` | AommACapture (visionOS review) | AommA | current (AommACapture side) |

Composition order, strongest first: `edits.usda`, `aomma.usda`, scan layers.
A user edit therefore always wins over generated content, and a re-run of
AommA never overwrites `edits.usda`.

### `aomma.usda`

Generated objects, laid out in the scan's world frame (same units, up axis and
origin). Each generated prim, and the root prim `/AommA`, carries provenance as USD
`customData` (the layer itself carries the same as `customLayerData`):

```
customData = {
    string aomma:runId = "<run folder name>"
    string aomma:source = "<source image or scan id>"
    string aomma:contractVersion = "0.5"
}
```

Each object prim's own `customData` adds `aomma:objectId`, a stable ID that
survives re-runs when AommA regenerates the same object, so edits can refer to it,
and `aomma:label`. Today the ID is the run's placement name (such as `chair_2`), which
is not yet guaranteed to survive a re-run.

AommA writes it into the run folder (`scanapi.write_layer` in AommA): root `/AommA`
(the default prim), objects at `/AommA/Objects/<name>`, each referencing its asset and
carrying one `matrix4d xformOp:transform` relative to `/AommA/Objects`, so an edit's
override of that op replaces exactly what AommA wrote. The run's floor and walls are
included: they are AommA's guesses, not the scan's, and can be judged in a review.

### `edits.usda`

Overrides written by the user in the visionOS app's review (`EditsUSDWriter` in
`CaptureKit`), authored as `over`s on the `aomma.usda` prim paths, nested by
path. It is written into the review folder (below), not the scan folder, and
holds only edited or approved objects:

- moved or turned: `matrix4d xformOp:transform` (the new transform relative to
  the parent prim) and `uniform token[] xformOpOrder = ["xformOp:transform"]`;
- deleted: `active = false`;
- approved: `customData = { bool "aomma:approved" = 1 }`.

The layer's own metadata, `customLayerData` (USD allows `customData` only on
prims), carries `aomma:contractVersion`, `aomma:runId` and `aomma:source` (the scan). AommA reads it as hard constraints on the next
run and must not write it.

## Reviews

A review is one person's verdict on one AommA run, made in the room on Apple
Vision Pro after aligning the result to it. The app writes
`Documents/Reviews/<scan>-<unix timestamp>/` holding `review.json` and
`edits.usda`, and posts the folder, zipped, to `POST /scans/<scan>/reviews`.

### `review.json`

| Field | Type | Meaning |
| --- | --- | --- |
| `contractVersion` | string | "0.8" |
| `scan` | string | AommA's scan folder name |
| `runId` | string | the run reviewed |
| `created` | string | ISO 8601 |
| `device`, `app` | string | model identifier and app version |
| `alignment` | object or absent | `headsetFromScan` (16 floats: scan frame to the headset's world), `report` (below), `placement` ("auto" or "manual"), `scope` ("whole" or "room") |
| `objects` | [object] | one per object in the result (below) |
| `note` | string | free text on the whole result |

`report`: `rms` (metres, point-to-plane, of inliers within 10 cm), `inlierFraction`,
`coverage`, `wellConstrained`, `iterations`, `sourcePoints`. An alignment is only
accepted at `rms` under 0.03 and `inlierFraction` of at least 0.4.

Each object: `objectId`, `primPath`, `judgment` ("notJudged", "approved",
"wrongPosition", "wrongSize", "wrongType", "shouldNotExist"), `note`, `deleted`,
and when moved `parentFromObject` and `scanFromObject` (16 floats each: relative
to the parent prim, and to the scan frame), and when measured `distance`
(`median` and `p90`, metres: over the object's vertices, the distance to the
nearest point of the headset's live mesh, capped at 0.15).

## AommA endpoints

The apps call AommA's dashboard server (`aomma dashboard`). All of these exist on
the AommA side (`scanapi.py` and `dashboard.py` in AommA). `POST /scans` refuses a
scan whose manifest has an unknown major `contractVersion` (400). A result is built on
request from a run of the scan that has a scene, and rebuilt when that run changes or was
built under another contract version: `GET /scans/<scan>/result` is the newest such run's,
`GET /scans/<scan>/runs/<run>/result` the one the person chose from `GET /scans/<scan>/runs`
(from 0.5). Reviews are kept in AommA's `reviews/<scan>/<review folder>/`;
a review whose `review.json` names another scan, or an unknown major version, gets 400.
Reading `edits.usda` as constraints on the next run is planned on the AommA side.

| Endpoint | Request | Answer |
| --- | --- | --- |
| `POST /runs` | `image/jpeg` | 201, `{"run": "<run folder>"}` |
| `POST /scans` | `application/zip` of a scan folder, optional `?name=` | 201, `{"scan": "<scan folder>"}` |
| `GET /scans` | | 200, `[{"scan", "created" (ISO 8601), "platform", "latestRun" (or null)}]` |
| `GET /scans/<scan>/files/<path>` | | 200, a file of the scan folder, such as `mesh.usda` |
| `GET /scans/<scan>/runs` | | 200, the scan's runs with a result, newest first: `[{"run", "created" (ISO 8601), "shot", "objects" (count, floor and walls included)}]` (from 0.5) |
| `GET /scans/<scan>/result` | | 200, `result.json` for the latest run with a result (below), 404 if none |
| `GET /scans/<scan>/result/<path>` | | 200, a file of that result, such as `scene.usdz` |
| `GET /scans/<scan>/runs/<run>/result` | | 200, `result.json` for that run, 404 if it is not a run of this scan with a result (from 0.5) |
| `GET /scans/<scan>/runs/<run>/result/<path>` | | 200, a file of that run's result (from 0.5) |
| `POST /scans/<scan>/reviews` | `application/zip` of a review folder | 201, `{"review": "<review folder>"}` |

`result.json`:

```json
{
  "scan": "Scan-Office-1760000000",
  "runId": "<run folder name>",
  "contractVersion": "0.8",
  "scene": "scene.usdz",
  "objects": [ { "objectId": "sofa-1", "primPath": "/AommA/Objects/Sofa_01", "label": "sofa" } ]
}
```

`scene.usdz` is `aomma.usda` flattened for display: AommA's generated objects
only (not the scan's layers, which the app fetches itself), in the scan's world
frame, metres, Y up, with prim names unchanged so the app can find each object
by the last component of its `primPath`. RealityKit cannot compose layers or
read `customData`, which is why the object list travels in `result.json`.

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
  The visionOS app keeps a world anchor per aligned scan on the headset, which is
  local to that device, not a shared location.
