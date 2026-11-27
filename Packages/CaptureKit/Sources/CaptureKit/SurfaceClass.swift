/// What a mesh face or plane is, as the scan contract numbers it. Both platforms
/// classify surfaces, with different enums: each app maps its own by case, never
/// by raw value. The first eight match iOS's `ARMeshClassification`; the rest
/// only come from visionOS.
public enum SurfaceClass: UInt8, Codable, Sendable, CaseIterable {
    case none = 0
    case wall = 1
    case floor = 2
    case ceiling = 3
    case table = 4
    case seat = 5
    case window = 6
    case door = 7
    case stairs = 8
    case bed = 9
    case cabinet = 10
    case homeAppliance = 11
    case tv = 12
    case plant = 13

    /// The name written in JSON files, such as "homeAppliance".
    public var name: String { String(describing: self) }

    /// Room structure, which does not move between captures, unlike furniture.
    /// Alignment fits to these when the mesh is classified.
    public var isStructure: Bool {
        switch self {
        case .wall, .floor, .ceiling, .door, .window, .stairs: true
        default: false
        }
    }
}
