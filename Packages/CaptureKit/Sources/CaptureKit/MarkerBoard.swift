import Foundation

/// The printed ChArUco board placed in the room for reference shots, so AommA
/// can check the LiDAR's scale from the photos alone. Written to `capture.json`
/// as `marker`. `Tools/make_marker_board.py` prints the same board; change both together.
public struct MarkerBoard: Encodable, Sendable {
    public var type = "charuco"
    public var dictionary = "DICT_5X5_100"
    public var squaresX = 5
    public var squaresY = 7
    public var squareMillimetres = 35.0
    public var markerMillimetres = 26.0
    /// One printed square measured with a ruler, or nil if not measured.
    public var measuredSquareMillimetres: Double?

    public init(measuredSquareMillimetres: Double? = nil) {
        self.measuredSquareMillimetres = measuredSquareMillimetres
    }

    private enum CodingKeys: String, CodingKey {
        case type, dictionary, squaresX, squaresY, squareMillimetres, markerMillimetres, measuredSquareMillimetres
    }

    // Written by hand so an unmeasured square is `null` rather than left out.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(dictionary, forKey: .dictionary)
        try container.encode(squaresX, forKey: .squaresX)
        try container.encode(squaresY, forKey: .squaresY)
        try container.encode(squareMillimetres, forKey: .squareMillimetres)
        try container.encode(markerMillimetres, forKey: .markerMillimetres)
        try container.encode(measuredSquareMillimetres, forKey: .measuredSquareMillimetres)
    }

    /// Key under which the last measured square is kept as the next scan's default.
    public static let measuredSquareKey = "measuredSquareMillimetres"
}
