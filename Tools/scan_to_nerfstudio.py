# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "pillow", "pycolmap"]
# ///
"""Convert an AommA Capture scan folder into a Nerfstudio-format dataset for
Gaussian splat training.

    uv run Tools/scan_to_nerfstudio.py <scan folder> <output folder>

Writes `transforms.json`, an `images/` folder and `points.ply`. The point
cloud seeds the splat: it is the LiDAR depth of every keyframe unprojected
into the scan's world frame and coloured from the image, thinned to one point
per voxel. Poses and points stay in the scan's world frame (metres, Y up), so
the trained splat lines up with the scan's mesh and parametric model.

ARKit's camera poses are refined by bundle adjustment first (measured on a
whole-home scan: they disagree with the images by 1 to 3 pixels between
neighbouring keyframes and more across a room, which blurs the splat). Pass
`--arkit-poses` to skip this.
"""

import argparse
import json
import shutil
import tempfile
from pathlib import Path

import numpy as np
import pycolmap
from PIL import Image

# ARConfidenceLevel.high
HIGH_CONFIDENCE = 2
# LiDAR depth beyond this is too noisy to seed from.
MAX_DEPTH = 4.0
# Turns ARKit camera axes (x right, y up, looking down -z) into COLMAP's
# (x right, y down, looking down +z) and back.
FLIP_YZ = np.diag([1.0, -1.0, -1.0, 1.0])
# Keyframes are matched against this many of their nearest neighbours.
MATCH_NEIGHBOURS = 40


def match_pairs(names: list[str], transforms: np.ndarray) -> list[str]:
    """Pairs of keyframes likely to see the same surfaces, judged from the
    ARKit poses: close together and facing a similar way."""
    centers = transforms[:, :3, 3]
    forward = -transforms[:, :3, 2]
    distance = np.linalg.norm(centers[:, None] - centers[None], axis=2)
    angle = np.arccos(np.clip(forward @ forward.T, -1, 1))
    # A metre apart counts the same as turning 30 degrees.
    cost = distance + angle / np.radians(30)
    cost[(distance > 4) | (angle > np.radians(75))] = np.inf
    np.fill_diagonal(cost, np.inf)
    pairs = set()
    for i, row in enumerate(cost):
        for j in np.argsort(row)[:MATCH_NEIGHBOURS]:
            if np.isfinite(row[j]):
                pairs.add((min(i, int(j)), max(i, int(j))))
    return [f"{names[i]}.jpg {names[j]}.jpg" for i, j in sorted(pairs)]


def refine_poses(frames: list[dict], frames_dir: Path, transforms: np.ndarray) -> np.ndarray:
    """Bundle adjusts the camera-to-world transforms against feature matches
    between the images. Intrinsics are kept as ARKit reported them. The result
    is fitted back onto the ARKit camera positions, so it stays in the scan's
    world frame and at metric scale."""
    names = [frame["name"] for frame in frames]
    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        database_path = work / "database.db"
        pycolmap.extract_features(
            database_path, frames_dir, [f"{name}.jpg" for name in names], camera_mode=pycolmap.CameraMode.PER_IMAGE
        )

        # Give COLMAP the ARKit intrinsics and poses, as a model with no points yet.
        with pycolmap.Database.open(database_path) as database:
            images = {image.name: image for image in database.read_all_images()}
            cameras, poses = [], []
            for frame, transform in zip(frames, transforms):
                image = images[f"{frame['name']}.jpg"]
                k = np.array(frame["intrinsics"]).reshape(3, 3).T
                width, height = frame["imageSize"]
                camera = pycolmap.Camera(
                    camera_id=image.camera_id, model="PINHOLE", width=width, height=height,
                    params=[k[0, 0], k[1, 1], k[0, 2], k[1, 2]],
                )
                database.update_camera(camera)
                cameras.append(f"{image.camera_id} PINHOLE {width} {height} {k[0, 0]} {k[1, 1]} {k[0, 2]} {k[1, 2]}")
                world_to_camera = np.linalg.inv(transform @ FLIP_YZ)
                x, y, z, w = pycolmap.Rotation3d(world_to_camera[:3, :3]).quat
                tx, ty, tz = world_to_camera[:3, 3]
                poses.append(f"{image.image_id} {w} {x} {y} {z} {tx} {ty} {tz} {image.camera_id} {image.name}\n")
        model_dir = work / "arkit"
        model_dir.mkdir()
        (model_dir / "cameras.txt").write_text("\n".join(cameras) + "\n")
        (model_dir / "images.txt").write_text("\n".join(poses) + "\n")
        (model_dir / "points3D.txt").write_text("")

        pairs_path = work / "pairs.txt"
        pairs_path.write_text("\n".join(match_pairs(names, transforms)) + "\n")
        pycolmap.match_image_pairs(database_path, pairing_options=pycolmap.ImportedPairingOptions(match_list_path=pairs_path))

        options = pycolmap.BundleAdjustmentOptions(
            refine_focal_length=False, refine_principal_point=False, refine_extra_params=False, print_summary=False
        )
        reconstruction = pycolmap.Reconstruction(model_dir)
        # Poses that have moved let more matches triangulate, so go round twice.
        for _ in range(2):
            reconstruction = pycolmap.triangulate_points(reconstruction, database_path, frames_dir, work / "triangulated")
            pycolmap.bundle_adjustment(reconstruction, options)

        refined = transforms.copy()
        observed = np.zeros(len(frames), dtype=bool)
        by_name = {image.name: image for image in reconstruction.images.values()}
        for index, name in enumerate(names):
            image = by_name[f"{name}.jpg"]
            observed[index] = image.num_points3D >= 30
            world_to_camera = np.vstack([image.cam_from_world().matrix(), [0, 0, 0, 1]])
            refined[index] = np.linalg.inv(world_to_camera) @ FLIP_YZ
        print(
            f"bundle adjustment: {reconstruction.num_points3D()} points, "
            f"{reconstruction.compute_mean_reprojection_error():.2f} px mean reprojection error"
        )

    # Bundle adjustment is free to move, turn and scale the whole scene, so fit
    # it back onto the ARKit camera positions (Umeyama).
    source, target = refined[observed, :3, 3], transforms[observed, :3, 3]
    source_mean, target_mean = source.mean(axis=0), target.mean(axis=0)
    u, singular, vt = np.linalg.svd((target - target_mean).T @ (source - source_mean))
    sign = np.diag([1, 1, np.sign(np.linalg.det(u @ vt))])
    rotation = u @ sign @ vt
    scale = (singular * np.diag(sign)).sum() / ((source - source_mean) ** 2).sum()
    refined[:, :3, 3] = scale * (refined[:, :3, 3] - source_mean) @ rotation.T + target_mean
    refined[:, :3, :3] = rotation @ refined[:, :3, :3]
    # A keyframe matched to too little keeps its ARKit pose.
    refined[~observed] = transforms[~observed]

    moved = np.linalg.norm(refined[:, :3, 3] - transforms[:, :3, 3], axis=1) * 100
    print(
        f"poses moved {np.median(moved):.1f} cm median, {moved.max():.1f} cm at most; "
        f"scale {scale:.4f}; {int((~observed).sum())} keyframes kept their ARKit pose"
    )
    return refined


def unproject(frame: dict, frames_dir: Path, transform: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Returns world-space points and their colours for one keyframe."""
    width, height = frame["depthSize"]
    name = frame["name"]
    depth = np.fromfile(frames_dir / f"{name}.depth", dtype="<f4").reshape(height, width)
    confidence = np.fromfile(frames_dir / f"{name}.conf", dtype=np.uint8).reshape(height, width)
    image = np.asarray(Image.open(frames_dir / f"{name}.jpg").convert("RGB").resize((width, height)))

    # Stored column-major; intrinsics are in colour-image pixels.
    intrinsics = np.array(frame["intrinsics"]).reshape(3, 3).T
    scale = width / frame["imageSize"][0]
    fx, fy = intrinsics[0, 0] * scale, intrinsics[1, 1] * scale
    cx, cy = intrinsics[0, 2] * scale, intrinsics[1, 2] * scale

    v, u = np.nonzero((confidence == HIGH_CONFIDENCE) & (depth > 0) & (depth < MAX_DEPTH))
    z = depth[v, u]
    # ARKit camera axes: x right, y up, looking down -z; image rows run downwards.
    camera = np.stack([(u - cx) / fx * z, -(v - cy) / fy * z, -z, np.ones_like(z)], axis=1)
    return (camera @ transform.T)[:, :3], image[v, u]


def voxel_downsample(points: np.ndarray, colors: np.ndarray, voxel: float) -> tuple[np.ndarray, np.ndarray]:
    keys = np.floor(points / voxel).astype(np.int64)
    _, index = np.unique(keys, axis=0, return_index=True)
    return points[index], colors[index]


def write_ply(path: Path, points: np.ndarray, colors: np.ndarray) -> None:
    vertices = np.empty(len(points), dtype=[("x", "<f4"), ("y", "<f4"), ("z", "<f4"), ("red", "u1"), ("green", "u1"), ("blue", "u1")])
    vertices["x"], vertices["y"], vertices["z"] = points.T
    vertices["red"], vertices["green"], vertices["blue"] = colors.T
    header = "\n".join([
        "ply",
        "format binary_little_endian 1.0",
        f"element vertex {len(points)}",
        "property float x",
        "property float y",
        "property float z",
        "property uchar red",
        "property uchar green",
        "property uchar blue",
        "end_header",
        "",
    ])
    with open(path, "wb") as file:
        file.write(header.encode())
        file.write(vertices.tobytes())


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("scan", type=Path, help="scan folder containing frames/frames.json")
    parser.add_argument("output", type=Path, help="dataset folder to create")
    parser.add_argument("--voxel", type=float, default=0.02, help="seed point spacing in metres (default 0.02)")
    parser.add_argument("--arkit-poses", action="store_true", help="use ARKit's camera poses as recorded, without refining them")
    args = parser.parse_args()

    frames_dir = args.scan / "frames"
    frames = json.loads((frames_dir / "frames.json").read_text())
    images_dir = args.output / "images"
    images_dir.mkdir(parents=True, exist_ok=True)

    # Camera-to-world, in ARKit camera axes.
    transforms = np.array([np.array(frame["transform"], dtype=np.float64).reshape(4, 4).T for frame in frames])
    if not args.arkit_poses:
        transforms = refine_poses(frames, frames_dir, transforms)

    points, colors, entries = [], [], []
    for frame, transform in zip(frames, transforms):
        name = frame["name"]
        shutil.copyfile(frames_dir / f"{name}.jpg", images_dir / f"{name}.jpg")
        intrinsics = np.array(frame["intrinsics"]).reshape(3, 3).T
        entries.append({
            "file_path": f"images/{name}.jpg",
            # ARKit's camera axes already match Nerfstudio's (OpenGL) convention.
            "transform_matrix": transform.tolist(),
            "fl_x": float(intrinsics[0, 0]),
            "fl_y": float(intrinsics[1, 1]),
            "cx": float(intrinsics[0, 2]),
            "cy": float(intrinsics[1, 2]),
            "w": frame["imageSize"][0],
            "h": frame["imageSize"][1],
        })
        if frame["depthSize"]:
            frame_points, frame_colors = unproject(frame, frames_dir, transform)
            points.append(frame_points)
            colors.append(frame_colors)

    dataset = {"camera_model": "OPENCV", "frames": entries}
    if points:
        seed_points, seed_colors = voxel_downsample(np.concatenate(points), np.concatenate(colors), args.voxel)
        write_ply(args.output / "points.ply", seed_points, seed_colors)
        dataset["ply_file_path"] = "points.ply"
        print(f"{len(seed_points)} seed points")
    (args.output / "transforms.json").write_text(json.dumps(dataset, indent=1))
    print(f"{len(entries)} frames written to {args.output}")


if __name__ == "__main__":
    main()
