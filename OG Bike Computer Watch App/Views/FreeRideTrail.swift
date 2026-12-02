//
//  FreeRideTrail.swift
//  OG Bike Computer Watch App
//

import CoreLocation
import SwiftUI

/// A free ride's trail as MapKit polylines, built so hour ten costs about
/// what minute ten does.
///
/// - Only every `every`th fix is kept. `every` is a power of two, so it
///   changes a handful of times a ride and the kept fixes stay put between.
/// - Every polyline but the last is finished and never changes, so a new fix
///   only touches the last one. Changing `every` or the rainbow grouping
///   rebuilds the lot.
/// - Past `maxRainbowSegments` hue steps the rainbow merges neighbouring
///   steps. Group sizes divide a full cycle, so each rainbow keeps its colors
///   in order, just fewer of them.
enum FreeRideTrail {
    static let maxPoints = 500
    static let maxRainbowSegments = 240
    /// Kept fixes per polyline in a solid color.
    static let solidSegmentPoints = 50
    static let stepsPerCycle = 24
    private static let groupSizes = [1, 2, 3, 4, 6, 8, 12, 24]

    private struct Layout: Equatable {
        let start: Date?
        let every: Int
        let stepsPerGroup: Int
        let color: RouteColor
        let hueOffset: Double
    }

    private static var layout: Layout?
    private static var finished: [RouteRainbow.MapSegment] = []
    private static var open: [CLLocationCoordinate2D] = []
    private static var openGroup = 0
    /// Next trail index to fold in, always a multiple of `every`.
    private static var nextIndex = 0
    private static var builtCount = 0
    private static var cached: [RouteRainbow.MapSegment] = []

    static func segments(_ trail: [CLLocation], color: RouteColor) -> [RouteRainbow.MapSegment] {
        guard trail.count >= 2 else { return [] }
        let rainbow = color == .rainbow
        let cycles = rainbow ? RouteRainbow.cycles(for: trail) : []
        let next = Layout(
            start: trail.first?.timestamp,
            every: thinning(for: trail.count),
            stepsPerGroup: rainbow ? stepsPerGroup(totalSteps: step(cycles[trail.count - 1]) + 1) : 1,
            color: color,
            hueOffset: rainbow ? RouteRainbow.hueOffset : 0)
        if next == layout && trail.count == builtCount { return cached }
        if next != layout || trail.count < builtCount {
            layout = next
            finished = []
            open = []
            nextIndex = 0
        }

        func group(_ i: Int) -> Int {
            rainbow ? step(cycles[i]) / next.stepsPerGroup : i / next.every / solidSegmentPoints
        }
        func segment(_ group: Int, _ coordinates: [CLLocationCoordinate2D]) -> RouteRainbow.MapSegment {
            let spg = Double(next.stepsPerGroup)
            return RouteRainbow.MapSegment(
                id: group, coordinates: coordinates,
                color: rainbow
                    ? RouteRainbow.color(cycle: (Double(group) * spg + spg / 2) / Double(stepsPerCycle))
                    : color.color)
        }

        while nextIndex < trail.count {
            let coordinate = trail[nextIndex].coordinate
            // Never step back, or two polylines would share an id.
            let g = open.isEmpty ? group(nextIndex) : max(group(nextIndex), openGroup)
            if open.isEmpty {
                openGroup = g
            } else if g != openGroup {
                finished.append(segment(openGroup, open + [coordinate]))
                open = []
                openGroup = g
            }
            open.append(coordinate)
            nextIndex += next.every
        }

        // Fixes since the last kept one, so the trail reaches the rider.
        var tip = open
        let lastKept = nextIndex - next.every
        if lastKept < trail.count - 1 {
            tip += trail[(lastKept + 1)...].map(\.coordinate)
        }
        cached = finished
        if tip.count >= 2 { cached.append(segment(openGroup, tip)) }
        builtCount = trail.count
        return cached
    }

    private static func step(_ cycle: Double) -> Int {
        Int((cycle * Double(stepsPerCycle)).rounded(.down))
    }

    /// Keeps at most `maxPoints` fixes, between half that and all of them.
    private static func thinning(for count: Int) -> Int {
        let every = (count + maxPoints - 1) / maxPoints
        return every <= 1 ? 1 : 1 << (Int.bitWidth - (every - 1).leadingZeroBitCount)
    }

    private static func stepsPerGroup(totalSteps: Int) -> Int {
        groupSizes.first { (totalSteps + $0 - 1) / $0 <= maxRainbowSegments }
            ?? stepsPerCycle * (totalSteps / (stepsPerCycle * maxRainbowSegments) + 1)
    }
}
