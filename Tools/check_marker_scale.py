# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "opencv-contrib-python-headless>=4.7"]
# ///
"""Checks LiDAR scale against the printed marker board in a scan's test shots.

    uv run Tools/check_marker_scale.py <scan folder> [shot name ...]

For each shot in <scan>/shots/shots.json, detects the ChArUco board described
by `marker` in <scan>/capture.json, solves its pose from the photo alone, and
prints the median ratio of LiDAR depth to the board's depth at the detected
corners (high-confidence depth only). A ratio of 1 means the LiDAR and the
board agree on scale. The board's size is the measured square when present,
else the designed one, so an unmeasured print can hide a print-scale error.
"""

import json
import sys
from pathlib import Path

import cv2
import numpy as np

# Fewer corners than this give an unreliable board pose.
MIN_CORNERS = 6


def board(marker):
    square = marker["squareMillimetres"]
    # A print at the wrong scale scales the markers with the squares.
    scale = (marker.get("measuredSquareMillimetres") or square) / square
    dictionary = cv2.aruco.getPredefinedDictionary(getattr(cv2.aruco, marker["dictionary"]))
    return cv2.aruco.CharucoBoard(
        (marker["squaresX"], marker["squaresY"]),
        square * scale / 1000,
        marker["markerMillimetres"] * scale / 1000,
        dictionary,
    )


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    scan = Path(sys.argv[1])
    marker = json.loads((scan / "capture.json").read_text()).get("marker")
    if not marker:
        sys.exit("capture.json has no marker")
    shots = json.loads((scan / "shots" / "shots.json").read_text())
    wanted = set(sys.argv[2:])
    charuco = board(marker)
    detector = cv2.aruco.CharucoDetector(charuco)

    for shot in shots:
        if wanted and shot["name"] not in wanted:
            continue
        image = cv2.imread(str(scan / "shots" / f"{shot['name']}.jpg"), cv2.IMREAD_GRAYSCALE)
        corners, ids, _, _ = detector.detectBoard(image)
        count = 0 if ids is None else len(ids)
        line = f"shot {shot['name']} {shot['role']}: {count} corners"
        if count < MIN_CORNERS:
            print(line)
            continue

        k = np.asarray(shot["intrinsics"], dtype=np.float64).reshape(3, 3).T
        object_points, image_points = charuco.matchImagePoints(corners, ids)
        _, rotation, translation = cv2.solvePnP(object_points, image_points, k, None)
        rotation, _ = cv2.Rodrigues(rotation)
        # OpenCV camera space looks down +z, so z is the depth LiDAR would measure.
        board_depth = (rotation @ object_points.reshape(-1, 3).T + translation)[2]
        line += f", board at {np.linalg.norm(translation) * 100:.0f} cm"
        if not shot["depthSize"]:
            print(f"{line}, no depth")
            continue

        width, height = shot["depthSize"]
        depth = np.fromfile(scan / "shots" / f"{shot['name']}.depth", dtype="<f4").reshape(height, width)
        confidence = np.fromfile(scan / "shots" / f"{shot['name']}.conf", dtype=np.uint8).reshape(height, width)
        uv = image_points.reshape(-1, 2) * [width / shot["imageSize"][0], height / shot["imageSize"][1]]
        ratios = [
            depth[v, u] / z
            for (u, v), z in zip(uv.astype(int), board_depth)
            if 0 <= u < width and 0 <= v < height and confidence[v, u] >= 2
        ]
        if ratios:
            print(f"{line}, LiDAR/board depth {np.median(ratios):.4f} over {len(ratios)} corners")
        else:
            print(f"{line}, no high-confidence depth at the corners")


if __name__ == "__main__":
    main()
