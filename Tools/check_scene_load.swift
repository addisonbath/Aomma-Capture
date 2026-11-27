// Loads an AommA result's scene.usdz with RealityKit on the Mac, as the visionOS review app
// does, and checks what the app relies on: each object in result.json is found by its prim
// name, has geometry under it, and sits where aomma.usda put it.
//
//     swift Tools/check_scene_load.swift <folder with result.json and scene.usdz> [out.json]
//
// It prints one line per object and writes, to out.json, each object's transform relative
// to the scene's root as RealityKit composed it (column-major), so AommA's side can compare
// it with aomma.usda. Exits 1 if any object is missing or has no geometry.
//
// `entity(forPrimPath:in:)` is a copy of `ReviewModel.entity(forPrimPath:in:)` in
// Apps/CaptureVision; keep the two the same.

import Foundation
import RealityKit

struct Result: Decodable {
    struct Object: Decodable { let objectId: String; let primPath: String; let label: String? }
    let runId: String
    let scene: String
    let objects: [Object]
}

func entity(forPrimPath path: String, in root: Entity) -> Entity? {
    let names = path.split(separator: "/").map(String.init)
    guard let last = names.last else { return nil }
    var candidates: [Entity] = []
    var stack = [root]
    while let entity = stack.popLast() {
        if entity.name == last { candidates.append(entity) }
        stack.append(contentsOf: entity.children)
    }
    func score(_ entity: Entity) -> Int {
        var remaining = Array(names.dropLast())
        var ancestor = entity.parent
        var matched = 0
        while let current = ancestor, !remaining.isEmpty {
            if current.name == remaining.last {
                remaining.removeLast()
                matched += 1
            }
            ancestor = current.parent
        }
        return matched
    }
    return candidates.max { score($0) < score($1) }
}

func models(under entity: Entity) -> (count: Int, materials: Int) {
    var count = 0, materials = 0
    var stack = [entity]
    while let current = stack.popLast() {
        if let model = current.components[ModelComponent.self] {
            count += 1
            materials += model.materials.count
        }
        stack.append(contentsOf: current.children)
    }
    return (count, materials)
}

func tree(_ entity: Entity, depth: Int = 0, limit: Int = 3) -> String {
    guard depth <= limit else { return "" }
    var out = String(repeating: "  ", count: depth) + "\(entity.name.isEmpty ? "(unnamed)" : entity.name)\n"
    for child in entity.children.prefix(4) { out += tree(child, depth: depth + 1, limit: limit) }
    if entity.children.count > 4 { out += String(repeating: "  ", count: depth + 1) + "... \(entity.children.count - 4) more\n" }
    return out
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: swift check_scene_load.swift <result folder> [out.json]\n".utf8))
    exit(2)
}
let folder = URL(filePath: arguments[1])
let result = try JSONDecoder().decode(Result.self, from: Data(contentsOf: folder.appending(path: "result.json")))
let scene = try await Entity(contentsOf: folder.appending(path: result.scene))
print("loaded \(result.scene) of \(result.runId); top of the entity tree:")
print(tree(scene), terminator: "")

var failures = 0
var transforms: [String: [Float]] = [:]
for object in result.objects {
    guard let found = entity(forPrimPath: object.primPath, in: scene) else {
        print("MISSING  \(object.primPath)")
        failures += 1
        continue
    }
    let (count, materials) = models(under: found)
    let m = found.transformMatrix(relativeTo: scene)
    transforms[object.primPath] = [m.columns.0, m.columns.1, m.columns.2, m.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
    let p = m.columns.3
    let status = count > 0 ? "ok      " : "NO MESH "
    if count == 0 { failures += 1 }
    print("\(status)\(object.primPath)  meshes \(count), materials \(materials), at (\(String(format: "%.3f, %.3f, %.3f", p.x, p.y, p.z)))")
}
if arguments.count >= 3 {
    try JSONSerialization.data(withJSONObject: transforms, options: [.prettyPrinted, .sortedKeys])
        .write(to: URL(filePath: arguments[2]))
}
print("\(result.objects.count - failures) of \(result.objects.count) objects found with geometry")
exit(failures == 0 ? 0 : 1)
