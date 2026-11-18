# Plan: test shots with ground truth

## Why

AommA turns a single photo into a 3D scene. It is now built in stages: first the
room shell (floor, walls, built-ins), then large furniture, then everything
else. Each stage has to be scored against a reference that comes from neither
the old pipeline nor the new one. Until now, that reference has been a hand-written
description of eight phone photos and a depth map that MoGe estimates from the
photo itself.

A capture with this app can supply a measured reference instead:

- **RoomPlan:** walls, doors, windows, built-ins and furniture, with categories and sizes in metres.
- **LiDAR:** real depth.
- **ARKit:** the camera's pose and intrinsics.

What is missing is a proper **test photo**: a full-resolution still, taken where
a person would take a photo, saved with its pose, intrinsics and depth in the same
world frame as RoomPlan. Keyframes don't qualify. They are 1920×1440 video frames,
mostly taken mid-sweep and close up. "Photo for AommA" doesn't qualify either: it
has no pose and no depth.

AommA will use a test shot as follows. The photo alone starts a normal run, as if
it came from any phone. Everything else is kept beside the run, for scoring only.

## Scope

In this repo only, under `Apps/Capture/AommACapture/`:

1. A **test shot** button during the mesh pass.
2. The rooms exported as **raw RoomPlan JSON**, in ARKit world space.
3. A **capture.json** describing the capture.
4. Images turned upright from **gravity**, not from the interface orientation.

Out of scope:
- the AommA importer (`aomma import-capture`), which is built in the other repo against the format below;
- uploading scans to AommA (keep using Files or AirDrop for now);
- any change to the room or mesh passes beyond what is listed here.

Note: the working tree has uncommitted changes, a modified `project.pbxproj`
and an untracked `Assets.xcassets/` (the app icon). Keep them, and don't
overwrite them.

## 1. Test shot during the mesh pass

Shots are taken in the mesh pass because that is when LiDAR depth is on
(`frameSemantics` includes `.sceneDepth`) and the session has relocalized into
the room pass's world frame.

**UI** (`ContentView.controls`, phase `.scanningMesh`): add a "Test shot" button
next to "Finish mesh".
- Enabled only while `isTrackingNormal` and not `isMovingTooFast`.
- Show the number of shots taken in the status line ("Shots: N").
- Give brief feedback when a shot has been saved.
- Optional: a text field for a short label (such as "kitchen wide"), remembered between shots.

**Model** (`CaptureModel`): `func takeTestShot() async`.
- Use `ARSession.captureHighResolutionFrame` (iOS 16+). For this to give a
  full-resolution still, the mesh pass configuration must set `videoFormat` to
  `ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing`,
  when that is non-nil. Check on the device that this does not break meshing,
  relocalization or keyframe recording. If it does, say so and fall back to
  the current frame at its normal resolution, recording which was used.
- The high-resolution frame may have no `sceneDepth`. If so, take the depth and
  confidence from the latest regular frame (`arSession.currentFrame`), and record
  both timestamps so the gap is known. Also record both poses, so a gap that
  matters can be seen.
- Before taking the shot, require that tracking has been normal for about one
  second, the same check as keyframes (`stableTrackingChecks`).

**Writing:** add a `ShotRecorder`, or extend `FrameRecorder` with a second
folder and index. Write to `<scan>/shots/`:
- `<name>.jpg`: the still, upright (see section 4), sRGB, quality 0.95;
- `<name>.depth`, `<name>.conf`: as for keyframes (raw little-endian Float32
  metres and raw UInt8 `ARConfidenceLevel`, row-major, no header), turned the
  same way as the image;
- `shots.json`: one entry per shot, written after every shot so an app crash
  loses nothing.

Each entry in `shots.json` has the fields of `RecordedFrame` (`name`, `timestamp`,
`transform`, `intrinsics`, `exposureDuration`, `estimatedBlur`, `imageSize`,
`depthSize`), with the same conventions, plus:

| Field | Meaning |
|---|---|
| `label` | the optional label, or "" |
| `highResolution` | whether `captureHighResolutionFrame` gave the image |
| `depthTimestamp` | timestamp of the frame the depth came from |
| `depthTransform` | that frame's camera-to-world transform, column-major, turned like the image |
| `rotation` | which `ImageRotation` was applied: "none", "clockwise", "half", "counterclockwise" |
| `trackingState` | as a string |
| `worldMappingStatus` | as a string |

The transform and intrinsics must describe the stored (turned) image, exactly
as `ImageRotation` already ensures for keyframes. The intrinsics are those of
the image actually saved: a high-resolution frame has its own.

## 2. Raw RoomPlan export

`CapturedRoom` is `Codable`. In `export()`, write `<scan>/rooms.json`: the
array `rooms`, encoded with `JSONEncoder`, before `StructureBuilder` runs.

These are in ARKit world space, the same space as the shot poses. `parametric.usdz`
stays as it is, but AommA will read `rooms.json`: `CaptureDiagnostics` exists
because the export was suspected of moving walls.

Check on the device that the JSON contains walls, doors, windows, openings and
objects, each with its transform, dimensions and category, and that a wall's
transform agrees with the `rawWalls` entry in `diagnostics.json`.

## 3. capture.json

`<scan>/capture.json`, written on export:

| Field | Meaning |
|---|---|
| `app` | `CFBundleShortVersionString` and `CFBundleVersion`; the git commit if it can be embedded at build time, otherwise leave it out |
| `device` | the device model identifier, e.g. "iPhone16,1" |
| `os` | iOS version |
| `created` | the scan's start time, ISO 8601 |
| `rooms` | count |
| `shots` | count |
| `keyframes` | count |
| `files` | the files written, relative to the scan folder |

## 4. Upright images from gravity

`ImageRotation(orientation)` takes the interface orientation. When the interface
is locked, or reports landscape while the phone is held upright, frames are
stored sideways. Two scans from 10 November came out that way.

For shots, and for keyframes too, choose the rotation from the camera pose
instead. Express world up (ARKit +Y) in the camera's frame; the image axis
(±x, ±y) it lies closest to says which way is up in the image. Pick the
`ImageRotation` that makes that axis "up" in the stored image. Put this in a
small pure function, so that it can be unit-tested with hand-made transforms:
held upright, held upside down, landscape both ways, and tilted 30° down.

If the camera points nearly straight up or down, so that up is ambiguous
(world up within about 15° of the viewing axis), fall back to the interface
orientation.

## Checking it

There is no test target. Add a unit test target if that is cheap; otherwise test
the pure functions from a debug-only self-check. Build with:

```sh
xcodebuild -project Apps/Capture/AommACapture.xcodeproj -scheme AommACapture -destination 'generic/platform=iOS' build
```

Everything else needs the device. Write a checklist for the user to run:

1. Scan a room with RoomPlan, then "Scan mesh".
2. Take 3 test shots: phone upright, phone landscape, and one with the interface
   locked in portrait while the phone is held landscape.
3. Finish, export and share the scan folder to the Mac.
4. Check that:
   - every `shots/*.jpg` is upright;
   - `shots.json` has 3 entries, and records whether each shot is high resolution;
   - `rooms.json` and `capture.json` exist;
   - keyframes are still recorded, and the mesh still builds.

On the Mac, a quick consistency check: for one shot, project the depth map's
points into the world with the shot's transform and intrinsics (ARKit camera
axes: x right, y up, looking down −z), and measure their distance to the nearest
wall plane in `rooms.json`. Points on walls should be within a few centimetres.
Report the median for each wall. This checks the alignment between the room pass
and the mesh pass, which the existing diagnostics were added to find; a 13 cm
offset was seen once.

## Capture to make once this is in

Cover the rooms of the existing test photos (kitchen, office, bedroom, garage,
bookshelf wall), so the new and old results can be compared. For each room:

1. A RoomPlan pass of the room.
2. A mesh pass, with 3-4 test shots from where a person would naturally take a
   photo: one wide view of the room, one into a corner, one of a wall straight
   on, and one including the built-ins where there are any.

For each shot, hold the phone at normal height, still, and label it.
