//
//  FreeRideTrail.swift
//  OG Bike Computer Watch App
//

import CoreLocation
import SwiftUI

/// A free ride's trail as one MapKit polyline, with the rainbow as a
/// gradient along it. Every extra polyline is another overlay MapKit renders
/// on its own, and dozens of them ran the watch out of memory.
///
/// Only every `every`th fix is kept. `every` is a power of two, so it changes
/// a handful of times a ride and the kept fixes stay put between, which lets
/// a new fix extend the kept line instead of rebuilding it.
enum FreeRideTrail {
    static let maxPoints = 500

    struct Line {
        let coordinates: [CLLocationCoordinate2D]
        /// Nil for a solid color.
        let rainbow: Gradient?
    }

    private static var start: Date?
    private static var every = 1
    private static var kept: [CLLocation] = []
    private static var keptIndices: [Int] = []
    private static var keptDistances: [Double] = []
    /// Next trail index to fold in, always a multiple of `every`.
    private static var nextIndex = 0

    static func line(_ trail: [CLLocation], rainbow: Bool) -> Line? {
        guard trail.count >= 2 else { return nil }
        let thinning = thinning(for: trail.count)
        if trail.first?.timestamp != start || thinning != every || trail.count < nextIndex - every + 1 {
            start = trail.first?.timestamp
            every = thinning
            kept = []
            keptIndices = []
            keptDistances = []
            nextIndex = 0
        }

        while nextIndex < trail.count {
            let location = trail[nextIndex]
            keptDistances.append(kept.last.map { keptDistances[keptDistances.count - 1] + location.distance(from: $0) } ?? 0)
            kept.append(location)
            keptIndices.append(nextIndex)
            nextIndex += every
        }

        // Fixes since the last kept one, so the line reaches the rider.
        var locations = kept
        var indices = keptIndices
        var distances = keptDistances
        if let lastKept = keptIndices.last, lastKept < trail.count - 1 {
            for i in (lastKept + 1)...(trail.count - 1) {
                distances.append(distances[distances.count - 1] + trail[i].distance(from: locations[locations.count - 1]))
                locations.append(trail[i])
                indices.append(i)
            }
        }

        let coordinates = locations.map(\.coordinate)
        guard rainbow else { return Line(coordinates: coordinates, rainbow: nil) }
        let cycles = RouteRainbow.cycles(for: trail)
        return Line(coordinates: coordinates,
                    rainbow: RouteRainbow.gradient(distances: distances, cycles: indices.map { cycles[$0] }))
    }

    /// Keeps at most `maxPoints` fixes, between half that and all of them.
    private static func thinning(for count: Int) -> Int {
        let every = (count + maxPoints - 1) / maxPoints
        return every <= 1 ? 1 : 1 << (Int.bitWidth - (every - 1).leadingZeroBitCount)
    }
}
