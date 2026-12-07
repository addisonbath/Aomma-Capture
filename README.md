# AommACapture

Capture apps for AommA:

- `Apps/Capture`, an iOS app (LiDAR required) that scans a space into a scan folder.
- `Apps/CaptureVision`, a visionOS app for capture and for reviewing AommA's results in place.
- `Packages/CaptureKit`, the Swift package the two apps share.

The scan folder format is specified in [`docs/scan-contract.md`](docs/scan-contract.md). [`CLAUDE.md`](CLAUDE.md) describes the design and its current state.

## Building

```sh
# iOS app, without signing (scanning needs a LiDAR device, not the simulator)
xcodebuild -project Apps/AommACapture.xcodeproj -scheme AommACapture \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build

# Shared package tests, on the Mac
cd Packages/CaptureKit && swift test
```

## Capturing with the marker board

The marker board is a printed ChArUco board, 5 x 7 squares of 35 mm. Print it from
[`marker_board.pdf`](marker_board.pdf), or make it with `uv run Tools/make_marker_board.py`, at 100% scale, not fit to page.
It gives AommA a scale check that does not depend on LiDAR. You don't mark shots as reference or input:
AommA finds the board in each shot, keeps those shots away from its runs and uses them for scale, and chooses
for itself which of the other shots to hold back for judging.

### When to use it

Use the board on every scan you will send to AommA, and always in the test and dev rooms.
AommA judges its own scans by rendering the twin at held-back reference shots and comparing the result with those shots' LiDAR depth.
That depth comes from the same sensor as the inputs, so a LiDAR scale error would go unnoticed. The scans have no laser
to give true scale, so the board is the only independent scale check. A test room is captured once,
so the board cannot be added later, and it costs a few seconds per room. AommA's scan check has so far
rejected scans with no marker scale. Whether that still applies is not yet decided.

The board can be skipped for app tests that won't be scored, such as probe or performance checks.

### Where to put it

- Lay the board flat on a table or the floor before you start scanning the room. Leave it there until the room is done.
  Moving it between rooms is fine.
- Don't hold it or prop it up, and don't move it partway through a room. The mesh is built over the whole
  session, reference depth is compared with a twin built from the inputs, and input frames that show the board are
  dropped, so the room is assumed not to change during the scan. A board that moves, or stands up from a surface,
  puts errors into all three. A board lying flat changes only a few millimetres of a small patch.
- Keep it out of the path of the main sweep: keyframes and shots that show it are never given to a run.

### Shots

1. Take 4 to 6 shots with the board clearly in view. Vary the angle and distance by moving where you stand,
   not by moving the board.
   - The scale check measures each view on its own, comparing the distance from the board's printed size with the
     LiDAR depth at its corners. Then it takes the median.
   - One view alone scatters by about 1% (0.994 to 1.015 over 12 views in one scan), so more clear views give a better result.
2. Then take shots around the whole room, where a person would take a photo. The board stays where it is; try to keep
   it out of these shots.

The order doesn't matter to AommA; the app's hint just asks for the board shots first.

### Measure the print

Measure one printed square with a ruler and type it in the app's **Square** field.
The field is shown while scanning, and the app remembers the value for later scans.
It is written to `capture.json` as `marker.measuredSquareMillimetres`. Without it, the scale check compares against
the size the board was designed to print at (35 mm), not the size it actually printed at.

`Tools/check_marker_scale.py <scan folder>` runs the same check on the Mac.
