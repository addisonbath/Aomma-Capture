// Checks environment probe orientation: renders each probe EXR in a scan to PNG,
// marks the shot camera's forward direction (red circle) and up (orange), world
// -Z (blue) and +X (yellow), and puts the shot photo underneath. What is at the
// red circle should be the centre of the photo, in the same left-to-right order.
// Usage: swift Tools/check_probe_orientation.swift <scan folder> <output folder>
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let scan = URL(fileURLWithPath: CommandLine.arguments[1])
let out = URL(fileURLWithPath: CommandLine.arguments[2])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let shots = try JSONSerialization.jsonObject(with: Data(contentsOf: scan.appendingPathComponent("shots/shots.json"))) as! [[String: Any]]

func load(_ url: URL) -> CGImage {
    let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
    return CGImageSourceCreateImageAtIndex(src, 0, nil)!
}

/// Pixel of a world direction in the EXR lat-long layout used by CubeMap.latLongDirection.
func pixel(_ d: SIMD3<Double>, w: Int, h: Int) -> CGPoint {
    let n = d / (d * d).sum().squareRoot()
    let lon = atan2(n.x, n.z), lat = asin(n.y)
    return CGPoint(x: (Double.pi - lon) / (2 * .pi) * Double(w), y: (Double.pi / 2 - lat) / .pi * Double(h))
}

for shot in shots {
    guard let probe = shot["environmentProbe"] as? [String: Any], let file = probe["file"] as? String else { continue }
    let name = shot["name"] as! String
    let t = (shot["transform"] as! [NSNumber]).map(\.doubleValue)
    let forward = -SIMD3(t[8], t[9], t[10])
    let up = SIMD3(t[4], t[5], t[6])

    let exr = load(scan.appendingPathComponent(file))
    let photo = load(scan.appendingPathComponent("shots/\(name).jpg"))
    let w = exr.width, h = exr.height
    let photoH = Int(Double(photo.height) * Double(w / 2) / Double(photo.width))
    let H = h + photoH
    // Draw the EXR into an extended-range float context, then tone map by drawing to 8-bit sRGB.
    let ctx = CGContext(data: nil, width: w, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(gray: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: H))
    ctx.draw(exr, in: CGRect(x: 0, y: photoH, width: w, height: h))
    ctx.draw(photo, in: CGRect(x: w / 4, y: 0, width: w / 2, height: photoH))
    // CG origin is bottom-left; image rows run from the top.
    func mark(_ d: SIMD3<Double>, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, size: CGFloat) {
        let p = pixel(d, w: w, h: h)
        ctx.setStrokeColor(red: r, green: g, blue: b, alpha: 1); ctx.setLineWidth(3)
        let c = CGPoint(x: p.x, y: CGFloat(H) - p.y)
        ctx.strokeEllipse(in: CGRect(x: c.x - size, y: c.y - size, width: 2 * size, height: 2 * size))
    }
    mark(forward, 1, 0, 0, size: 18)            // camera forward
    mark(forward + 0.3 * up, 1, 0.5, 0, size: 6) // camera up from there
    mark([0, 0, -1], 0, 0.4, 1, size: 8)        // world -Z
    mark([1, 0, 0], 1, 1, 0, size: 8)           // world +X
    let dest = CGImageDestinationCreateWithURL(out.appendingPathComponent("\(name).png") as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    let p = pixel(forward, w: w, h: h)
    print(name, "forward", forward, "-> pixel", Int(p.x), Int(p.y), "of", w, "x", h)
}
