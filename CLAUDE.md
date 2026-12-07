# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project status

The repository is at an early stage: it holds the iOS capture app (`Apps/Capture`), a visionOS capture and review app (`Apps/CaptureVision`) and the Swift package they share (`Packages/CaptureKit`). Most of what follows describes intent, not existing implementation. Do not assume a component or command exists until it is in the repo, and update this file as decisions are made.

## What AommACapture is

AommACapture (renamed from Mantis) is a cross-platform, multi-device project for creating, viewing, and modifying an interactive scene that can be aligned to a physical location. It is not a single app: it spans applications, tools, and a framework.

## Target platforms

The initial targets are iOS, visionOS, and macOS. These are the starting point, not the full scope: the project is meant to be cross-platform, so avoid design choices that would lock core scene, collaboration, or versioning logic to Apple-only platforms.

## Current focus

The first piece of work is `Apps/Capture`, an iOS app (LiDAR required) that generates a 3D representation of a physical space. The reference space size is a 1,700 sq ft single-level home.

A scan serves both as reference geometry and as a realistic twin, at three detail levels held as separate USD layers (possibly selected by a variant set):

1. Simple parametric geometry. Was RoomPlan; removed in contract 0.8, since AommA now solves walls from the mesh and depth itself.
2. LiDAR mesh and photogrammetry. LiDAR mesh implemented; photogrammetry not started.
3. Gaussian splat produced from a hybrid of the first two. Not started; rendering it may need R&D. It will need raw camera frames, depth and poses recorded during capture.

All levels must be captured in one world coordinate frame so they line up. `CaptureModel` therefore owns a single `ARSession`, and from contract 0.8 capture is one pass in it: scene reconstruction (classified where supported), scene depth, keyframes and shots from the start. It used to be two passes, a RoomPlan room pass then a mesh pass, because RoomPlan runs its session with LiDAR meshing off (tested on device: no mesh anchors appear, and re-running the session with scene reconstruction during a RoomPlan scan had no effect); the second pass restarted tracking and relocalized from the room pass's world map, which put rooms in separate frames (see below). The view is an `ARSCNView`, SceneKit because RealityKit's `ARView` rendered black on the test device.

While scanning `FrameRecorder` also writes keyframes (JPEG, LiDAR depth, confidence, camera pose and intrinsics; formats documented in `FrameRecorder.swift`) to `frames/` in the scan folder, as raw input for mesh colour and level 3. Each keyframe is stored upright: `ImageRotation(gravityFrom:)` picks the rotation from the camera pose (world up nearest the top of the image), falling back to the interface orientation when the camera points nearly straight up or down, and turns the image, depth, confidence, intrinsics and pose together, so frames stay self-consistent whichever way the device is held. Choosing from the interface orientation alone stored some frames sideways when the interface was locked. Each keyframe and shot also records ARKit's ambient light estimate (intensity and colour temperature, contract 0.9) and the focus (contract 0.11). Scans run with autofocus off, so the lens stays put and AommA can fit one lens distortion per scan: the stills carry radial distortion ARKit's pinhole intrinsics leave out, which biased the marker scale check by 1 to 4% for boards near the frame edge. A keyframe is taken when the camera has moved 5 cm or turned 5 degrees since the last one, and only while the estimated motion blur (from turn rate, speed and exposure time) is under `CaptureModel.maximumBlur` pixels.

Keyframe and shot poses are saved in ARKit's final world map, not as they were at capture (contract 0.7). ARKit can shift its map by several centimetres partway through a scan with tracking "normal" throughout (scan Living3: shots 4 seconds apart disagreed by about 5 cm), so capture-time poses taken before and after such a shift disagree. Every shot, and a keyframe at least 0.5 m or 2 s from the last anchored one, gets an `ARAnchor` at its camera pose. When the scan ends, before export, each anchor's change since placement (`AnchorCorrection`, CaptureKit) is applied to its poses; keyframes without one take the nearest anchored keyframe's in time. The capture-time pose, the source, the movement and a note are kept per frame. `diagnostics.json` logs `poseAnchorsMoved` events and a `finalPoses` summary. Not yet checked on device that ARKit actually moves plain anchors when it corrects its map.

The scan view shows how well each part of the space has been measured, since ARKit's mesh carries no confidence of its own. `CoverageGrid` (CaptureKit) adds up the LiDAR depth maps, about ten a second, in 5 cm cells, weighted by depth confidence, range and angle to the surface, counting each cell once per depth map and noting the direction it was seen from. Depth is only added while tracking is settled and the camera is not moving too fast. `MeshRenderer` draws the mesh as a wireframe coloured from red (unseen) to green (well measured) (see-through filled faces were hard to see), colouring on a background queue (each vertex looks up its cell and, if unseen, the six neighbours, as the export does; one cell alone turned green areas red as ARKit refined the mesh) and keeping a chunk's old geometry on screen until its new colours are ready, and recolours chunks whose coverage changed when ARKit has not updated them. Coverage accepts more motion blur (8 pixels) than keyframes (2). The first device test, with colouring on SceneKit's render thread in a Debug build, dropped to 30 to 45 fps and once stalled for about 9 seconds, after which ARKit lost tracking and dropped the mesh. Hints show when the view is too far, too close or low confidence. A depth-confidence tint over the camera image was tried and removed: it lagged and showed little the hints and wireframe did not. Each face's score is exported to `mesh.usda`, and `diagnostics.json` samples the renderer's and grid's load every 5 seconds. The scoring constants are first guesses, not yet tuned on device.

The "Take Photo" button while scanning has `ShotRecorder` write a still to `shots/`, with the same files and conventions as keyframes plus label, depth source and tracking fields, as ground truth for scoring AommA. It uses `ARSession.captureHighResolutionFrame`, for which the session sets the video format to `recommendedVideoFormatForHighResolutionFrameCapturing`; this is not yet checked on device for effects on meshing, relocalization or keyframes. A high-resolution frame may have no depth, so depth then comes from the latest video frame and both timestamps and poses are recorded. A shot's light estimate likewise comes from the latest video frame if the high-resolution frame has none or an all-zero one (seen on the first shot of a scan). Experimentally, and always (it was a start-screen option, off by default, until checked on device), each shot also gets an ARKit environment probe (`EnvironmentProbe`, session `environmentTexturing = .manual`, HDR); when the scan ends its cube map is converted (`CubeMap`, CaptureKit) to a lat-long EXR in `probes/`, in UsdLux's dome-light orientation, and recorded in `shots.json` and `shots.usda`. On device (iPhone 17 Pro, 4 shots): probes filled at 256-texel half-float faces, room lighting clearly placed, no measurable frame-rate cost and no noticeable export delay. ARKit's cube is addressed with z negated (`EnvironmentProbe.cubeFromProbe`); without it maps were mirrored. `Tools/check_probe_orientation.swift` marks each shot's camera direction on its map beside the photo. Shots carry no role chosen in the app (contract 0.10, `"role": "auto"`; up to 0.9 the person picked "reference" or "input"). The hint asks for 4 to 6 shots of the printed ChArUco board (`MarkerBoard`, printed by `Tools/make_marker_board.py`) from different spots and distances, then shots around the room. AommA detects the board in each shot: a shot that shows it is kept from runs and counts toward the LiDAR scale check, and AommA's seeded split code chooses which of the rest are held back for judging. One printed square, measured with a ruler, is typed in the app and written to `capture.json`. `Tools/check_shot_alignment.py` projects a shot's depth onto the walls in `rooms.json` to measure room-to-mesh-pass alignment (scans before 0.8 only). `Tools/check_marker_scale.py` detects the board in shots and compares LiDAR depth with the board pose at its corners, to check LiDAR scale.

Export runs automatically when the scan ends (there is no export button; "Share USD" only sends copies, and "New scan", in review, starts a fresh folder; the old one stays in Documents). It writes into the scan folder under Documents (`Scan-<timestamp>`) `shots.usda` when there are shots (`ShotUSDWriter`: each shot as a USD camera at its final pose, lined up with the mesh, with its photo on a guide-purpose quad in front of it and its light estimate as attributes), `mesh.usda` from a hand-written text USD writer (`MeshUSDWriter`), with each face's class when the device supports `.meshWithClassification` and each face's coverage score (a stopgap: the OpenUSD core is not integrated yet), `diagnostics.json` (`CaptureDiagnostics`: session events, load samples, final-pose summary), `manifest.json` (contract version, producer, files by role), and `capture.json`, describing the app, device, platform, counts and files. Scans before 0.8 also have `parametric.usdz` (RoomPlan's export) and `rooms.json` (RoomPlan's raw `CapturedRoom` array).

History of the two-pass design, for reading older scans: reconfiguring the session for the mesh pass restarted ARKit tracking with a new world origin (measured on device: tracking state went to `initializing` and the camera position snapped to zero), so the mesh pass was seeded with the room pass's `ARWorldMap` to relocalize into the original frame, and `diagnostics.json` carried RoomPlan's raw walls and camera poses across the reconfiguration. Measured alignment between `parametric.usdz` and `mesh.usda` (wall planes versus nearest mesh surface): about 1 to 2 cm for a single room; for a four-room whole-home scan, about 10 cm typical and 30 cm worst, not correctable by one rigid transform. In that scan each RoomPlan room came back in its own coordinate frame (every `RoomCaptureSession.run` restarts tracking), and `StructureBuilder` placed the rooms relative to each other itself. Only the last room, whose frame the mesh pass relocalizes into, agreed with the mesh to a few centimetres. Do not assume the raw `CapturedRoom` transforms share a frame. Scanning the whole home in a single RoomPlan run avoids this (one frame, raw and exported walls identical) and improved agreement: about half the walls within 5 cm, most of the rest 7 to 15 cm, still not one rigid offset. The wall-plane comparison cannot resolve much below 5 cm at whole-home scale, because interior wall thickness and cabinets confound it.

The shared Xcode scheme disables Metal API Validation, because RealityKit (used by RoomPlan's view, before 0.8) tripped a validation assertion on the 2020 iPad Pro test device.

The scan folder layout, conventions and layer ownership shared with the separate AommA project are specified in `docs/scan-contract.md`. Update it in the same change as any exporter change.

The idle screen also has "Photo for AommA": it takes a plain photo with the system camera (`PhotoCamera`) and `PhotoSendView` posts it as `image/jpeg` to `POST /runs` on AommA's dashboard server (`AommAClient`), which starts `aomma run` on it and answers the run folder name. The server address is typed in the app and the dashboard must listen on a reachable address (`aomma dashboard --host <ip>`). Not yet tied to a scan or its world frame, and no result comes back to the app.

In review, "Send scan to AommA" (`ScanSendView`) zips the current scan folder with `NSFileCoordinator`'s `.forUploading` option and posts it as `application/zip` to `POST /scans`, which unpacks it into AommA's `scans/` (skipping Apple's `._*` metadata entries) and answers the folder name. An optional room name makes that `Scan-<room>-<timestamp>`. It sends only the scan open in the app, not earlier ones, and does not run `aomma import-capture`.

## Shared code: `Packages/CaptureKit`

Code that depends on no capture API: the scan folder format (`ScanFolder`, `CaptureInfo`, `Manifest`), `MeshChunk` with `MeshUSDWriter` and `MeshUSDReader`, `ShotUSDWriter`, `CubeMap`, `ImageRotation`'s maths, `CoverageGrid`, `MarkerBoard`, `SurfaceClass`, `AommAClient`, the review types and `EditsUSDWriter`, and the alignment maths (`YawTransform`, `VoxelGrid`, `SurfaceSamples`, `FloorEstimate`, `CoarseAligner`, `YawICP`). The `CaptureKit` target must not import ARKit, RealityKit or UIKit, so it builds and tests on the Mac; each app adapts its own capture types into it (for example `MeshChunk.init(_: ARMeshAnchor)` lives in the iOS app). `CaptureKitUI` holds SwiftUI views both apps use (`ScanSendView`, `AddressField`). This is the seam the C++ core will later sit behind.

## visionOS app: `Apps/CaptureVision`

Plan and status in `PLAN-visionos.md`. Built, never yet run on a device. visionOS has no RoomPlan, no LiDAR depth, and camera images only through the Enterprise API (an entitlement plus a license file Apple grants to organization accounts, even for development builds), so this app does not produce levels 1 or 3. ARKit data arrives only while the app's mixed `ImmersiveSpace` is open, and none of the providers runs in the simulator. `SpatialSession` owns the one `ARKitSession` (world tracking, scene reconstruction with classification, planes, rooms).

- **Capture** (`VisionCapture`): writes a scan folder with `mesh.usda` (faces classified), `planes.json`, `roomsVision.json`, `poses.json` (head poses at 10 Hz), `manifest.json` and `capture.json`, in the session's world frame. It keeps mesh and plane anchors that ARKit drops out of range.
- **Review** (`ReviewModel`): lists scans from AommA, downloads the latest result (`result.json` and `scene.usdz`) and the scan's `mesh.usda`, and shows them under one `scanRoot` entity whose transform is the scan frame in the headset's world. Alignment has four unknowns (yaw and translation; both frames are gravity-aligned): the floor height from the largest floor plane against `FloorEstimate`, a rough placement found by `CoarseAligner` (5-degree, 20 cm search of the wall floor plan) or by dragging the orange handle, then `YawICP` (point-to-plane, gates 50, 25, 10 cm, fitted to structure-classified surfaces). A fit is accepted only under 3 cm RMS with 40% of the live mesh matching; it is saved as a `WorldAnchor` placed near the wearer plus the scan's offset from it (`AlignmentStore`), and restored when the system relocalizes. "Current room only" fits to the current `RoomAnchor`'s meshes, for multi-room scans that disagree between rooms. Then objects can be moved along the floor, turned, deleted, approved and judged; distances to the live mesh are measured per object (median and 90th percentile) and shown as colours; two taps on the live mesh measure a length. "Send review" writes `review.json` and `edits.usda` to `Documents/Reviews/` and posts them.
- The review depends on AommA endpoints (`GET /scans`, `GET /scans/<scan>/runs`, `GET /scans/<scan>/runs/<run>/result` and files under it, `GET /scans/<scan>/files/<path>`, `POST /scans/<scan>/reviews`), specified in `docs/scan-contract.md` and served by AommA's dashboard. The person picks a scan, then which of its runs to review. `LiveAommATests` (opt-in, `AOMMA_ADDRESS` and `AOMMA_SCAN`) runs the client against a live dashboard, and `Tools/check_scene_load.swift` loads a result's `scene.usdz` with RealityKit on the Mac and finds each object by prim name.

## Commands

Build the capture app without signing (scene reconstruction needs a LiDAR device, so it cannot run in the simulator):

```sh
xcodebuild -project Apps/AommACapture.xcodeproj -scheme AommACapture \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

Build the visionOS app without signing:

```sh
xcodebuild -project Apps/AommACapture.xcodeproj -scheme AommACaptureVision \
  -destination 'generic/platform=visionOS' CODE_SIGNING_ALLOWED=NO build
```

Test the shared package on the Mac (image rotation, USD write and read, edits, manifest, and alignment against synthetic rooms; add `-c release` for realistic alignment timings):

```sh
cd Packages/CaptureKit && swift test
```

Both apps are targets of one Xcode project, `Apps/AommACapture.xcodeproj`, each with its own shared scheme, `Info.plist` and source folder. It uses file-system-synchronized groups: files added under `Apps/Capture/AommACapture/` or `Apps/CaptureVision/AommACaptureVision/` are picked up by their target without editing `project.pbxproj`. It references `Packages/CaptureKit` as a local package. The apps have no test targets and there is no lint setup; tests live in the package.

## Decisions made

- **Collaboration**: both live co-editing and asynchronous commit-and-merge. USD layers are the unit of ownership and merge.
- **USD runtime**: full OpenUSD, not Apple's built-in USD support.
- **Languages**: C++ core, Swift apps. Git is used for code.
- **Renderer**: RealityKit first, with the intent to later support any Hydra render delegate. Keep the render bridge free of RealityKit assumptions outside its own module.
- **Alignment (v1)**: indoor, centimetre accuracy.
- **Interactivity (v1)**: manipulation only. Behaviours and scripting are engine specific and deferred; the core should carry such data without interpreting it.
- **Hosting**: self-hosted first. Do not foreclose open-sourcing or a cloud-integrated product.

Still open: the version control system for scene content (Git, even with LFS, is ruled out for large content).

## Defining requirements

These shape every design decision and should be weighed in any architectural proposal:

- **USD based**: OpenUSD is the scene representation.
- **Location aligned**: a scene can be anchored to a real-world physical location.
- **Multi-user and collaborative**: several users work on the same scene.
- **Version controlled**: scene changes are tracked and versioned.
- **Scalable**: in scene size and in number of users and devices.
- **Cross-platform, multi-device**: shared code must not assume one OS, device class, or input model.
