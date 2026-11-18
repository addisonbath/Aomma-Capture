#!/usr/bin/env python3
"""Checks that test shots line up with the RoomPlan walls of the same scan.

For each shot in <scan>/shots/shots.json, projects its LiDAR depth into the
world with the shot's pose and intrinsics, assigns each point to the nearest
wall in <scan>/rooms.json that it lies within, and prints the median distance
to that wall's plane. Points on walls should be within a few centimetres; a
consistent offset means the room and mesh passes disagree.

Usage: check_shot_alignment.py <scan folder> [shot name ...]
Needs numpy.
"""

import json
import sys
from pathlib import Path

import numpy as np

# Points further than this from every wall plane are furniture or clutter.
MAX_DISTANCE = 0.3
# How far past a wall's edges a point may lie and still count for it.
EDGE_MARGIN = 0.1


def matrix(values):
    """A 4x4 matrix from 16 column-major floats, or from four columns."""
    flat = np.asarray(values, dtype=np.float64).reshape(-1)
    return flat.reshape(4, 4).T


def walls(rooms):
    for room_index, room in enumerate(rooms):
        for wall_index, wall in enumerate(room.get("walls", [])):
            yield f"room {room_index} wall {wall_index}", matrix(wall["transform"]), np.asarray(wall["dimensions"], dtype=np.float64)


def world_points(folder, shot):
    width, height = shot["depthSize"]
    depth = np.fromfile(folder / f"{shot['name']}.depth", dtype="<f4").reshape(height, width)
    confidence = np.fromfile(folder / f"{shot['name']}.conf", dtype=np.uint8).reshape(height, width)

    # Intrinsics are for the colour image; scale them to the depth map.
    k = np.asarray(shot["intrinsics"], dtype=np.float64).reshape(3, 3).T
    scale_x = width / shot["imageSize"][0]
    scale_y = height / shot["imageSize"][1]
    fx, fy = k[0, 0] * scale_x, k[1, 1] * scale_y
    cx, cy = k[0, 2] * scale_x, k[1, 2] * scale_y

    v, u = np.mgrid[0:height, 0:width]
    keep = (confidence >= 2) & np.isfinite(depth) & (depth > 0)
    d = depth[keep]
    # ARKit camera axes: x right, y up, looking down -z; image y points down.
    camera = np.stack([(u[keep] - cx) / fx * d, -(v[keep] - cy) / fy * d, -d, np.ones_like(d)])
    # The depth came from the frame at depthTransform, which may differ from the image's.
    return (matrix(shot["depthTransform"]) @ camera)[:3].T


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    scan = Path(sys.argv[1])
    rooms = json.loads((scan / "rooms.json").read_text())
    shots = json.loads((scan / "shots" / "shots.json").read_text())
    wanted = set(sys.argv[2:])
    wall_list = list(walls(rooms))
    if not wall_list:
        sys.exit("rooms.json has no walls")

    for shot in shots:
        if wanted and shot["name"] not in wanted:
            continue
        print(f"shot {shot['name']} {shot['label']!r} highResolution={shot['highResolution']} "
              f"depth gap {abs(shot['timestamp'] - shot['depthTimestamp']) * 1000:.0f} ms")
        if not shot["depthSize"]:
            print("  no depth")
            continue
        points = world_points(scan / "shots", shot)

        # Distance of every point to every wall plane, ignoring walls it lies beside rather than on.
        distances = np.full((len(points), len(wall_list)), np.inf)
        for index, (_, transform, dimensions) in enumerate(wall_list):
            local = (np.linalg.inv(transform) @ np.c_[points, np.ones(len(points))].T)[:3].T
            within = (np.abs(local[:, 0]) <= dimensions[0] / 2 + EDGE_MARGIN) & (np.abs(local[:, 1]) <= dimensions[1] / 2 + EDGE_MARGIN)
            distances[within, index] = np.abs(local[within, 2])
        nearest = distances.argmin(axis=1)
        nearest_distance = distances[np.arange(len(points)), nearest]

        for index, (name, _, _) in enumerate(wall_list):
            on_wall = (nearest == index) & (nearest_distance <= MAX_DISTANCE)
            if on_wall.sum() < 50:
                continue
            print(f"  {name}: median {np.median(nearest_distance[on_wall]) * 100:.1f} cm over {on_wall.sum()} points")


if __name__ == "__main__":
    main()
