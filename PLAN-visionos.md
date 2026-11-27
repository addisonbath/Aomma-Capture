# Plan: visionOS app for capture, alignment and review

## Status (2026-11-26)

All four phases are built. The iOS app, the visionOS app and the package build;
the package's 13 tests pass on the Mac, including alignment against synthetic
rooms (ICP recovers yaw within 0.1 degree and position within 5 mm from a
20 cm, 8 degree start; the automatic placement finds an L-shaped room with no
guess; about 0.2 s per room in release). Nothing has run on a device yet.

Still to do:

- On iPad: export a scan before and after Phase 0 and diff the folders. The mesh
  writer's unclassified output is tested byte for byte against the old one, but
  the classified mesh (`.meshWithClassification`) is new and its effect on
  meshing is unchecked.
- On Vision Pro: everything under "Risks to check early", plus whether gestures
  feel right (handle drag and turn, object drag and turn, taps for measuring).
- AommA's endpoints exist (27 Nov) and were checked from the Mac with the app's
  own client: `LiveAommATests` (opt-in, `AOMMA_ADDRESS` and `AOMMA_SCAN`) lists
  scans, fetches a result, `scene.usdz` and `mesh.usda`, and sends a review that
  AommA composes over `aomma.usda`; `Tools/check_scene_load.swift` loads
  `scene.usdz` with RealityKit and finds every object by prim name (36 of 36 on an
  OfficeScan run, transforms within 1e-6 of `aomma.usda`). That found
  `edits.usda`'s layer header written as `customData`, which USD refuses to
  parse; it is `customLayerData` now.
- The person chooses which run to review (contract 0.5): the newest run is often a
  shell-only one, walls and floor without furniture.

Where the build differs from the plan below:

- Deployment target visionOS 26.0, not 2.0: the Xcode 27 SDK deprecates the
  older classification enums in favour of `SurfaceClassification` (visionOS 26).
- The result endpoint answers JSON (`result.json`) and serves files under it,
  instead of a zip: visionOS has no public unzip API, and a USDZ is already a
  package. The scan's mesh comes from a general `GET /scans/<scan>/files/<path>`.
  `scene.usdz` holds AommA's objects only. See `docs/scan-contract.md`.
- Distance colours are per object (median distance), not per vertex: RealityKit's
  standard materials take no vertex colours. Each object's median and 90th
  percentile go into the review.
- Automatic rough placement (`CoarseAligner`) was added alongside the handle, so
  the marker board is not needed to skip manual placement.
- No hand tracking authorization: system gestures need none.
- The `ImageRotation` launch self-check became package tests.

## Why

AommA turns a photo into a 3D scene laid out in a scan's world frame. Today the
only way to judge a result is offline: tools in AommA score it against the scan's
LiDAR depth and RoomPlan walls. Nobody checks it in the real room.

A Vision Pro is the right device for that. It can show AommA's scene in place, at
true scale, over the room it describes. A person standing in the room sees at once
what metrics miss: a sofa 20 cm out from the wall, a table at the wrong height. It
can also capture a light scan of its own.

The iPad stays the scanner. visionOS has no RoomPlan, exposes no LiDAR depth, and
gives camera images only through the Enterprise API (see "Enterprise access" below),
so it cannot produce levels 2 and 3 to the iPad's standard. RoomPlan is **not**
removed from the iOS app. It stays there, and the visionOS app is a separate target
that never links it.

## What visionOS provides

visionOS has no `ARSession`. It has `ARKitSession` with data providers, which
deliver data only while the app has an immersive space open, and only on a device
(none of the providers below is supported in the simulator).

| Need | iPad (today) | Vision Pro |
| --- | --- | --- |
| Room shell | RoomPlan | `PlaneDetectionProvider`: planes labelled wall, floor, ceiling, table, seat, door, window. `RoomTrackingProvider` (visionOS 2+): the current room's boundary and which planes and meshes belong to it. No parametric objects. |
| Mesh | `ARMeshAnchor` | `SceneReconstructionProvider`: `MeshAnchor` with a label per face. Coarser, and only within a few metres of the wearer. |
| Device pose | `ARFrame.camera.transform` | `WorldTrackingProvider.queryDeviceAnchor(atTimestamp:)` (head pose) |
| Camera images | yes | Enterprise API only |
| LiDAR depth | `sceneDepth` | not exposed |
| Re-entering a frame | `ARWorldMap` | `WorldAnchor`s, persisted by the system per location |
| Marker detection | `ARImageAnchor` (unused) | `ImageTrackingProvider` |

## Enterprise access

Not needed for this plan, and not available for a hobby development app.

Main camera access needs the `com.apple.developer.arkit.main-camera-access.allow`
entitlement **and** an `Enterprise.license` file in the bundle. Apple issues the
license only after approving a request, and even a development build needs both.
Apple's forum answers say accounts enrolled as an individual or sole proprietor are
not eligible: it takes an Apple Developer Program membership as an organization, or
the Enterprise Program.

Everything below works without it. Camera frames would add keyframes from the
headset (for mesh colour and level 3); revisit if the project is ever enrolled as
an organization.

## Scope

In this repo:

- Phase 0: a shared Swift package, and the iOS app moved onto it.
- Phase 1: `Apps/CaptureVision`, a visionOS app that writes a light scan.
- Phase 2: loading AommA's scene for a scan and aligning it to the room on the Vision Pro.
- Phase 3: comparing and editing it there, writing `edits.usda` and a review.
- Contract changes in `docs/scan-contract.md`, in the same change as the code.

In the AommA repo (specified here, built there): the endpoints the app calls,
listed under "AommA endpoints".

Out of scope: camera frames on visionOS (Enterprise), an iPad overlay of AommA's
result, the OpenUSD core.

## Phase 0: shared code

Add a local Swift package, `Packages/CaptureKit`, for code that depends on no
capture API:

- the scan folder layout and `capture.json` writing (from `CaptureModel.captureInfo()`);
- `MeshUSDWriter`, taking plain vertex, face and optional per-face label arrays
  rather than `ARMeshAnchor`;
- the maths in `ImageRotation` (the `UIImage` parts stay in the app);
- `AommAClient` and the zip-and-upload code from `ScanSendView`;
- `MarkerBoard`;
- the JSON record types shared by both apps (poses as 16 column-major floats).

`RoomPlan`, `ARSession`, SceneKit and `UIImagePickerController` stay in the iOS
app. Each app adapts its own capture types into the package's.

Done when the iOS app builds on the package with no change to its output: export a
scan before and after and diff the folders (timestamps aside). The package is also
where the C++ core will later sit behind, so it must not import ARKit, RealityKit
or UIKit.

## Phase 1: visionOS capture

New target `Apps/CaptureVision` (bundle ID suffix `.vision`), deployment target
visionOS 26.0.

**Structure:** a window with the controls, and a mixed `ImmersiveSpace` that runs
one `ARKitSession` with world tracking, scene reconstruction, plane detection and
room tracking. Usage string: `NSWorldSensingUsageDescription`.

**Capture:** while recording, show the reconstructed mesh as a wireframe so the
wearer sees coverage, and sample the head pose at 10 Hz.

**Export** to `Documents/Scan-<timestamp>/`, through the shared writer:

- `mesh.usda`: one `Mesh` prim per `MeshAnchor`, world-space points, with a
  `primvars:aomma:classification` uniform int array (per face).
- `planes.json`: every plane anchor (transform, extent, boundary polygon,
  classification, and which room it belongs to).
- `roomsVision.json`: each `RoomAnchor`'s boundary geometry and its plane and mesh IDs.
- `poses.json`: the head-pose trajectory (timestamp, camera-to-world).
- `capture.json`, with `os` reading visionOS and a new `platform` field.

No `parametric.usdz`, `rooms.json`, `frames/` or `shots/`. "Send scan to AommA"
works as on iOS.

**Contract** (bumps to 0.4, or 1.0 if AommA treats the iOS files as required):
write `manifest.json` (already planned) with `producer.platform`; mark
`parametric.usdz`, `rooms.json`, `frames/` and `shots/` as present only for iOS
scans; document the new files.

Also on iOS, while touching `MeshUSDWriter`: record `ARMeshAnchor`'s face
classification into the same primvar. It is free ground truth for AommA's
room-shell and furniture stages, and iOS scans do not record it today.

Build without signing:

```sh
xcodebuild -project Apps/CaptureVision/AommACaptureVision.xcodeproj -scheme AommACaptureVision \
  -destination 'generic/platform=visionOS' CODE_SIGNING_ALLOWED=NO build
```

## Phase 2: load AommA's scene and align it

**Loading:** the app lists scans from AommA (`GET /scans`) and fetches a scan's
result (`GET /scans/<id>/result`): `result.json` naming the run, the flattened
`scene.usdz` of AommA's objects in the scan's world frame, and each object's
prim path and `aomma:objectId`. RealityKit cannot compose USD layers or read
`customData`, so the object list travels as JSON and the app maps entities back
to prims by name. The scan's own `mesh.usda` comes from
`GET /scans/<id>/files/mesh.usda`. Downloads are cached per scan and run.

**Alignment:** find the rigid transform from the scan's world frame to the
headset's. Both frames have gravity along +Y, so there are four unknowns (x, y, z,
and yaw), not six. This is what makes it robust.

1. **Floor:** match the height of the headset's largest floor plane to the scan's
   floor (the lowest large horizontal region of `mesh.usda`). Fixes y.
2. **Rough placement:** the wearer grabs the scan's mesh, shown as a translucent
   ghost, and drops it roughly in place (within about 30 cm and 15 degrees).
   Optional and faster when available: detect the printed ChArUco board with
   `ImageTrackingProvider` (needs the board's pose in the scan frame; see "Later").
3. **Refine:** point-to-plane ICP, 4-DOF, from points sampled on the headset's
   live mesh to `mesh.usda`, in Swift with `simd` and a voxel hash of the target.
   Drop correspondences over 10 cm and faces labelled anything but wall, floor,
   ceiling or door (furniture moves between captures). Run until the update is
   under 1 mm and 0.05 degrees.
4. **Report:** the RMS residual, the inlier fraction, and how much of the scan the
   live mesh covers. Refuse to accept above 3 cm RMS or under 40% inliers, and say
   which (usually: walk around more to grow the live mesh).
5. **Persist:** add a `WorldAnchor` at the scan's origin and store its ID against
   the scan ID and the transform. On a later launch in the same place, the system
   returns the anchor and the scene appears aligned without step 2. The wearer can
   rerun step 3 at any time.

The iOS whole-home scans disagree with themselves by 10 to 30 cm between rooms
(see CLAUDE.md). One rigid transform cannot fit such a scan everywhere, so allow
aligning per room (fit only to the room the wearer is in, via `RoomAnchor`) and
show which room the current fit belongs to.

## Phase 3: compare and edit

**Compare:**
- Colour AommA's objects by distance from their surface to the nearest live mesh
  point (green under 3 cm, red over 15 cm), per object (see Status). Toggle the scan mesh, AommA's
  objects and the heat map independently.
- Pinch-to-pinch measuring, snapping to the live mesh.

**Edit:** with hand gestures, move or rotate an object (on the floor plane by
default), delete it, or approve it. Each edit becomes an `over` on the object's
`aomma.usda` prim path in `edits.usda`, written by a text writer in `CaptureKit`
(a stopgap like `MeshUSDWriter`, until the OpenUSD core). The app applies the
edits to its own entities, because RealityKit will not compose them.

**Review:** for each object, a judgment: approved, wrong position, wrong size,
wrong type, shouldn't exist, or not judged. Also record a free note and the
alignment report. Write `reviews/<timestamp>/review.json` and `edits.usda`, and
send them with `POST /scans/<id>/reviews`. These judgments, tied to `runId` and
`aomma:objectId`, are labelled evaluation data that no offline metric gives AommA.

**Contract:** specify `edits.usda` (from planned to current) and `review.json`.

## AommA endpoints (AommA repo)

The app depends on these. Their shape is fixed here, and recorded in the contract
as planned until AommA implements them:

| Endpoint | Returns or takes |
| --- | --- |
| `GET /scans` | JSON array: scan folder name, created, platform, latest run ID or null |
| `GET /scans/<id>/files/<path>` | a file of the scan folder, such as `mesh.usda` |
| `GET /scans/<id>/result` | `result.json`: scan, `runId`, `contractVersion`, `scene` path, objects (`objectId`, `primPath`, `label`) |
| `GET /scans/<id>/result/<path>` | a file of the result, such as `scene.usdz` (flattened, AommA's objects only, scan frame) |
| `POST /scans/<id>/reviews` | `application/zip` of the review folder; answers `{"review": "<folder>"}` with 201 |

The authoritative version is in `docs/scan-contract.md`.

## Later

- **Marker pose in the scan frame:** in the iOS mesh pass, detect the ChArUco board
  with `ARImageAnchor` and record its pose in `capture.json`. Any later device that
  sees the board then aligns without manual placement. Two or three boards in a
  large home keep angle error down: 1 degree at 5 m is about 9 cm.
- **Drift map:** aligning each room separately on the Vision Pro measures how far
  each room of an iOS scan has drifted from the others, a second check on the
  multi-room disagreement.
- **Eye-height viewpoints:** the head-pose trajectory shows where people stand and
  look, which suggests where "input" shots should be taken on the iPad.
- **Camera frames** if Enterprise access ever becomes available.

## Risks to check early

- Live mesh range: if it covers too little of a room from one spot, ICP needs the
  wearer to walk first. Measure in Phase 1.
- Mesh density differs (headset coarser than iPad). Point-to-plane ICP tolerates
  it; check residuals on a single-room scan first, where the iOS scan is accurate to
  1 to 2 cm.
- `Entity(contentsOf:)` on a flattened USDZ from AommA: check materials and prim
  names survive, as the object ID mapping relies on names.
- World anchor persistence after the room changes (furniture moved): check that it
  still relocalizes.
