import simd

/// The floor height of a scan, from its mesh samples.
public enum FloorEstimate {
    /// The height of the floor: the median height of upward-facing points
    /// classified as floor when there are enough, otherwise the lowest strong peak in a
    /// histogram of upward-facing points' heights (tables and beds are higher and smaller).
    public static func height(of samples: SurfaceSamples) -> Float? {
        let up = samples.normals.indices.filter { samples.normals[$0].y > 0.9 }
        guard !up.isEmpty else { return nil }

        let floors = up.filter { samples.classes[$0] == .floor }.map { samples.points[$0].y }.sorted()
        if floors.count >= 50 {
            return floors[floors.count / 2]
        }

        let heights = up.map { samples.points[$0].y }
        let binSize: Float = 0.02
        let low = heights.min()!
        let binCount = Int((heights.max()! - low) / binSize) + 1
        var bins = [Int](repeating: 0, count: binCount)
        for h in heights {
            bins[Int((h - low) / binSize)] += 1
        }
        // Smooth over three bins, so a floor that straddles two still forms one peak.
        var smoothed = [Int](repeating: 0, count: binCount)
        for i in 0..<binCount {
            let lower = max(0, i - 1)
            let upper = min(binCount - 1, i + 1)
            smoothed[i] = bins[lower...upper].reduce(0, +)
        }
        let strongest = smoothed.max()!
        let threshold = max(10, strongest * 3 / 10)
        var floorBin: Int?
        for i in 0..<binCount {
            let value = smoothed[i]
            let isPeak = value >= smoothed[max(0, i - 1)] && value >= smoothed[min(binCount - 1, i + 1)]
            if value >= threshold, isPeak {
                floorBin = i
                break
            }
        }
        guard let floorBin else { return nil }
        // Refine to the mean height of the points in the peak.
        let centre: Float = low + (Float(floorBin) + 0.5) * binSize
        let inPeak: [Float] = heights.filter { abs($0 - centre) <= 1.5 * binSize }
        let sum: Float = inPeak.reduce(0, +)
        return sum / Float(max(1, inPeak.count))
    }
}
