//
//  NavigationTracker.swift
//  OG Bike Computer
//
//  Created by Aidan Weinberg on 2/28/26.
//

import Foundation
import CoreLocation
import Combine

struct RejoinCandidate {
    let segmentIndex: Int
    let coordinate: CLLocationCoordinate2D
    let distance: Double // GPS distance from rider
}

class NavigationTracker: ObservableObject {
    @Published var distanceAlongRoute: Double = 0
    @Published var distanceToNextTurn: Double = 0
    @Published var nextTurn: TurnPoint?
    @Published var currentSegmentIndex: Int = 0
    @Published var isOffRoute: Bool = false
    @Published var isRouteComplete: Bool = false
    @Published var distanceRemaining: Double = 0
    @Published var currentBearing: Double = 0
    @Published var distanceToEndpoint: Double = 0
    @Published var missedTurn: TurnPoint?
    @Published var nearestRouteDistance: Double = 0
    @Published var bearingToRoute: Double = 0
    @Published var rejoinCandidates: [RejoinCandidate] = []
    @Published var isDrifting: Bool = false
    @Published var turnMode: TurnMode = .calculated

    /// The active turn list based on the current turn mode.
    var activeTurnPoints: [TurnPoint] {
        guard let route = route else { return [] }
        return route.turnPoints(for: turnMode)
    }

    private var wasOffRoute = false
    private var lastPassedTurn: TurnPoint?
    private var offRouteLocation: CLLocation?
    let missedTurnProximity: Double = 150

    var offRouteThreshold: Double = 100
    let rejoinThreshold: Double = 30
    let driftingThreshold: Double = 20

    // Grace period: require consecutive off-route samples before firing
    private var offRouteSampleCount: Int = 0
    var offRouteGraceSamples: Int = 3

    // Grace period: require consecutive drifting samples before alerting
    private var driftingSampleCount: Int = 0
    private let driftingGraceSamples: Int = 3

    let turnWarningDistance: Double = 500
    let turnAlertDistance: Double = 50
    let turnConfirmationBuffer: Double = 40

    let endZoneOuter: Double = 75
    let endZoneInner: Double = 30
    var canCompleteRoute: Bool = false
    var hasJoinedRoute: Bool = false
    let minDistanceForCompletion: Double = 402

    private(set) var route: ProcessedRoute?
    var processedRoute: ProcessedRoute? { route }
    private var lastSearchIndex: Int = 0
    private var endpointLocation: CLLocation?

    private static let wrongWayMinSpeed: Double = 2            // m/s, course is noise below this
    private static let wrongWayHeading: Double = 135           // degrees off the current leg
    private static let rightWayHeading: Double = 45            // degrees off the other leg
    private static let wrongWayMaxLegGap: Double = 60          // metres between the two legs

    // Ride progress: where the rider should be along the route is the last
    // sure match plus the distance ridden since. Sections far from that lose,
    // so a loop's start wins early in the ride and its finish wins late.
    private struct ProgressBase {
        var routeDistance: Double
        /// Filled on the next update when the base comes from an anchor.
        var riderDistance: Double?
    }
    /// Nil until the rider joins the route. Until then the start is favored.
    private var progressBase: ProgressBase?
    private static let progressSlack: Double = 150          // metres either side of the expected spot
    private static let progressDriftRate: Double = 0.05     // GPS vs route distance drift per metre ridden
    private static let progressWeight: Double = 0.5         // score per metre outside the window
    private static let progressPenaltyCap: Double = 300
    /// A single pass inside `candidateRadius` spans about this much route at most.
    /// A wider section is a tangle (tight laps, switchbacks), so its match isn't sure.
    private static let sureSectionSpan: Double = 600

    // Section jump confirmation: tracks sustained match to a different route section
    private var jumpCandidate: (segmentIndex: Int, sampleCount: Int)?
    private let jumpConfirmationThreshold = 4 // consecutive samples before jumping (~4s at 1Hz)

    func load(_ processedRoute: ProcessedRoute) {
        // Swapping routes while off route stays off route until the rider is
        // within the rejoin distance of the new one.
        let carryOffRoute = isOffRoute
        route = processedRoute
        turnMode = processedRoute.hasWaypoints ? .provided : .calculated
        lastSearchIndex = 0
        distanceAlongRoute = 0
        distanceToNextTurn = 0
        nextTurn = nil
        currentSegmentIndex = 0
        isOffRoute = carryOffRoute
        isRouteComplete = false
        distanceRemaining = processedRoute.totalDistance
        currentBearing = processedRoute.points.first?.bearingToNext ?? 0
        distanceToEndpoint = 0
        canCompleteRoute = false
        hasJoinedRoute = false
        wasOffRoute = carryOffRoute
        lastPassedTurn = nil
        missedTurn = nil
        offRouteLocation = nil
        nearestRouteDistance = 0
        bearingToRoute = 0
        rejoinCandidates = []
        jumpCandidate = nil
        offRouteSampleCount = carryOffRoute ? offRouteGraceSamples : 0
        driftingSampleCount = 0
        progressBase = nil

        if let last = processedRoute.points.last {
            endpointLocation = CLLocation(
                latitude: last.coordinate.latitude,
                longitude: last.coordinate.longitude)
        }
    }

    func anchorToLocation(_ location: CLLocation) {
        guard let route = route, route.points.count >= 2 else { return }

        // With no progress yet the start is favored, so standing between a
        // loop's start and finish anchors at the start.
        progressBase = nil
        let found = scoredSections(location: location, route: route, riderDistance: 0)
        let best = found.sections.first.map { (index: $0.index, distance: $0.gpsDist) } ?? found.nearest

        lastSearchIndex = best.index
        currentSegmentIndex = best.index
        distanceAlongRoute = route.points[best.index].distanceFromStart
        distanceRemaining = route.totalDistance - distanceAlongRoute

        if best.distance <= offRouteThreshold {
            hasJoinedRoute = true
            progressBase = ProgressBase(routeDistance: distanceAlongRoute, riderDistance: nil)
        }

        DiagnosticsLog.event("Route", "anchored segment=\(best.index) along=\(Int(distanceAlongRoute))m away=\(Int(best.distance))m sections=\(found.sections.map { "\(Int($0.routeDist))m" }.joined(separator: ",")) joined=\(hasJoinedRoute) offRoute=\(isOffRoute)")
    }

    func reset() {
        route = nil
        lastSearchIndex = 0
        endpointLocation = nil
        distanceAlongRoute = 0
        distanceToNextTurn = 0
        nextTurn = nil
        currentSegmentIndex = 0
        isOffRoute = false
        isRouteComplete = false
        distanceRemaining = 0
        currentBearing = 0
        distanceToEndpoint = 0
        canCompleteRoute = false
        hasJoinedRoute = false
        wasOffRoute = false
        lastPassedTurn = nil
        missedTurn = nil
        offRouteLocation = nil
        nearestRouteDistance = 0
        bearingToRoute = 0
        isDrifting = false
        lastAlertedTurnIndex = nil
        lastAlertLevel = nil
        rejoinCandidates = []
        jumpCandidate = nil
        offRouteSampleCount = 0
        driftingSampleCount = 0
        progressBase = nil
    }

    private func logRouteState(_ change: String, location: CLLocation, nearest: Double,
                               index: Int, riderDistance: Double, extra: String = "") {
        DiagnosticsLog.event("Route", "\(change) nearest=\(Int(nearest))m threshold=\(Int(offRouteThreshold))m rejoin=\(Int(rejoinThreshold))m samples=\(offRouteSampleCount)/\(offRouteGraceSamples) segment=\(index) rider=\(Int(riderDistance))m hAcc=\(Int(location.horizontalAccuracy))m speed=\(String(format: "%.1f", location.speed))m/s \(extra)")
    }

    func update(location: CLLocation, riderDistance: Double = 0) -> TurnAlert? {
        guard let route = route, route.points.count >= 2 else { return nil }

        if progressBase != nil && progressBase?.riderDistance == nil {
            progressBase?.riderDistance = riderDistance
        }

        let match = findNearest(location: location, in: route, riderDistance: riderDistance)
        var nearestIndex = match.index
        var nearestDistance = match.distance

        if nearestDistance > rejoinThreshold,
           let segment = nearestSegmentAround(location: location, route: route),
           segment.distance < nearestDistance {
            nearestIndex = segment.index
            nearestDistance = segment.distance
        }

        nearestRouteDistance = nearestDistance

        let samplesBefore = offRouteSampleCount

        // Grace period: require consecutive off-route samples before triggering
        if nearestDistance > offRouteThreshold {
            offRouteSampleCount += 1
            isOffRoute = offRouteSampleCount >= offRouteGraceSamples
        } else {
            offRouteSampleCount = 0
            isOffRoute = false
        }

        // Hysteresis: once off-route, must come much closer to rejoin
        if wasOffRoute && nearestDistance > rejoinThreshold {
            isOffRoute = true
        }

        lastSearchIndex = nearestIndex
        currentSegmentIndex = nearestIndex

        // Off-route transition detection
        let rejoined = !isOffRoute && wasOffRoute
        if isOffRoute && !wasOffRoute {
            offRouteLocation = location
            missedTurn = findMissedTurn(at: location, in: route)
            if progressBase != nil {
                progressBase = ProgressBase(routeDistance: distanceAlongRoute, riderDistance: riderDistance)
            }
            logRouteState("off route", location: location, nearest: nearestDistance,
                          index: nearestIndex, riderDistance: riderDistance,
                          extra: "missed=\(missedTurn.map { "\($0.index)" } ?? "none")")
        } else if !isOffRoute && wasOffRoute {
            missedTurn = nil
            offRouteLocation = nil
            logRouteState("back on route", location: location, nearest: nearestDistance,
                          index: nearestIndex, riderDistance: riderDistance)
        } else if !isOffRoute && samplesBefore > 0 && offRouteSampleCount == 0 {
            logRouteState("off route grace reset", location: location, nearest: nearestDistance,
                          index: nearestIndex, riderDistance: riderDistance,
                          extra: "after=\(samplesBefore)")
        }
        wasOffRoute = isOffRoute

        // Always compute bearing to route for drifting/off-route alerts
        if nearestDistance > 10 {
            bearingToRoute = RouteProcessor.bearing(
                from: location.coordinate,
                to: closestCoordinate(to: location, near: nearestIndex, in: route))
        }

        // Drifting detection: between normal and off-route (with grace period)
        if !isOffRoute && nearestDistance > driftingThreshold {
            driftingSampleCount += 1
            isDrifting = driftingSampleCount >= driftingGraceSamples
        } else {
            driftingSampleCount = 0
            isDrifting = false
        }

        // Compute rejoin candidates when off-route
        if isOffRoute {
            rejoinCandidates = computeRejoinCandidates(location: location, route: route)
            // distanceAlongRoute stays frozen for turn and halfway logic, but
            // remaining follows the rider: back to the route, then the rest of it.
            let matchedAlong = interpolateDistance(location: location, nearestIndex: nearestIndex, route: route)
            distanceRemaining = nearestDistance + max(0, route.totalDistance - matchedAlong)
            return nil
        } else {
            if !rejoinCandidates.isEmpty { rejoinCandidates = [] }
        }

        distanceAlongRoute = interpolateDistance(
            location: location,
            nearestIndex: nearestIndex,
            route: route)

        distanceRemaining = route.totalDistance - distanceAlongRoute
        currentBearing = route.points[nearestIndex].bearingToNext

        let joinedNow = progressBase == nil && hasJoinedRoute
        if joinedNow || rejoined || (match.isSure && nearestDistance <= driftingThreshold) {
            if joinedNow || rejoined {
                DiagnosticsLog.event("Route", "progress base along=\(Int(distanceAlongRoute))m rider=\(Int(riderDistance))m \(joinedNow ? "joined" : "rejoined")")
            }
            progressBase = ProgressBase(routeDistance: distanceAlongRoute, riderDistance: riderDistance)
        }

        if let endpoint = endpointLocation {
            distanceToEndpoint = location.distance(from: endpoint)
        }

        if distanceToEndpoint <= endZoneOuter && distanceToEndpoint > endZoneInner {
            canCompleteRoute = true
        }

        if canCompleteRoute && distanceToEndpoint <= endZoneInner && distanceAlongRoute >= minDistanceForCompletion {
            isRouteComplete = true
            nextTurn = nil
            distanceToNextTurn = 0
            return nil
        }

        let previousTurn = nextTurn
        let previousDistance = distanceToNextTurn

        let newNextTurn = activeTurnPoints.first { $0.distanceFromStart > distanceAlongRoute - turnConfirmationBuffer }
        if let prev = nextTurn, newNextTurn?.index != prev.index {
            lastPassedTurn = prev
        }
        nextTurn = newNextTurn
        distanceToNextTurn = nextTurn.map { max(0, $0.distanceFromStart - distanceAlongRoute) } ?? 0

        return checkTurnAlert(
            previousTurn: previousTurn,
            previousDistance: previousDistance
        )
    }

    func resetCompletion() {
        canCompleteRoute = false
        isRouteComplete = false
    }

    /// Change the turn mode mid-ride and recompute the next turn.
    func setTurnMode(_ mode: TurnMode) {
        turnMode = mode
        let turns = activeTurnPoints
        let newNext = turns.first { $0.distanceFromStart > distanceAlongRoute - turnConfirmationBuffer }
        nextTurn = newNext
        distanceToNextTurn = newNext.map { max(0, $0.distanceFromStart - distanceAlongRoute) } ?? 0
        lastPassedTurn = nil
        lastAlertedTurnIndex = nil
        lastAlertLevel = nil
        VoiceNavigator.shared.resetForRouteSwap()
    }

    /// Returns the turn immediately after `turn` if it's within `threshold` meters, using the active turn list.
    func nearbyFollowingTurn(after turn: TurnPoint, threshold: Double = 150) -> TurnPoint? {
        let turns = activeTurnPoints
        guard let idx = turns.firstIndex(where: { $0.index == turn.index }),
              idx + 1 < turns.count else { return nil }
        let next = turns[idx + 1]
        let gap = next.distanceFromStart - turn.distanceFromStart
        return gap <= threshold ? next : nil
    }

    private let candidateRadius: Double = 200
    private let clusterGap: Double = 200

    /// Perpendicular distance from a point to the segment a→b, in meters.
    /// `withinBounds` is true if the projection falls inside the segment
    /// (i.e. the perpendicular foot lies between a and b, not past either end).
    /// `t` is how far along a→b the closest point sits, from 0 to 1.
    private static func perpendicularDistance(
        point: CLLocationCoordinate2D,
        a: CLLocationCoordinate2D,
        b: CLLocationCoordinate2D
    ) -> (distance: Double, withinBounds: Bool, t: Double) {
        let R = 6_371_000.0
        let toRad = Double.pi / 180
        let cosLat = cos(a.latitude * toRad)
        let bx = (b.longitude - a.longitude) * toRad * cosLat * R
        let by = (b.latitude - a.latitude) * toRad * R
        let px = (point.longitude - a.longitude) * toRad * cosLat * R
        let py = (point.latitude - a.latitude) * toRad * R
        let segLen2 = bx * bx + by * by
        if segLen2 < 1e-6 {
            return (sqrt(px * px + py * py), true, 0)
        }
        let t = (px * bx + py * by) / segLen2
        let tClamped = max(0, min(1, t))
        let cx = tClamped * bx
        let cy = tClamped * by
        let dx = px - cx
        let dy = py - cy
        return (sqrt(dx * dx + dy * dy), t >= 0 && t <= 1, tClamped)
    }

    private static func interpolate(
        _ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ t: Double
    ) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: a.latitude + (b.latitude - a.latitude) * t,
            longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    /// Closest spot on the segments either side of route point `index`.
    private func closestCoordinate(to location: CLLocation, near index: Int, in route: ProcessedRoute) -> CLLocationCoordinate2D {
        let points = route.points
        var best = (distance: Double.infinity, coordinate: points[index].coordinate)
        for i in [index - 1, index] where i >= 0 && i < points.count - 1 {
            let r = NavigationTracker.perpendicularDistance(
                point: location.coordinate, a: points[i].coordinate, b: points[i + 1].coordinate)
            if r.distance < best.distance {
                best = (r.distance, NavigationTracker.interpolate(points[i].coordinate, points[i + 1].coordinate, r.t))
            }
        }
        return best.coordinate
    }

    /// Given a nearest point-index and a fallback point-to-point distance,
    /// refine by computing perpendicular distance to the two adjacent
    /// segments. Handles the GPX-decimation case where the rider sits on a
    /// long straight segment between two widely-spaced nodes.
    private func refinedSegmentDistance(
        index: Int,
        fallback: Double,
        location: CLLocation,
        route: ProcessedRoute
    ) -> Double {
        var best = fallback
        let p = location.coordinate
        if index > 0 {
            let r = NavigationTracker.perpendicularDistance(
                point: p,
                a: route.points[index - 1].coordinate,
                b: route.points[index].coordinate)
            if r.withinBounds && r.distance < best { best = r.distance }
        }
        if index < route.points.count - 1 {
            let r = NavigationTracker.perpendicularDistance(
                point: p,
                a: route.points[index].coordinate,
                b: route.points[index + 1].coordinate)
            if r.withinBounds && r.distance < best { best = r.distance }
        }
        return best
    }

    private let segmentSearchWindow: Double = 2000

    /// Closest segment within ±2 km along the route of the current match.
    /// `findNearest` works from route points, so on a long straight with far
    /// apart points a closer point on another leg can win and read as off
    /// route. The window keeps a parallel leg later in the route from hiding
    /// a real off route.
    private func nearestSegmentAround(
        location: CLLocation,
        route: ProcessedRoute
    ) -> (index: Int, distance: Double)? {
        let points = route.points
        guard points.count >= 2 else { return nil }
        let current = points[max(0, min(currentSegmentIndex, points.count - 1))].distanceFromStart
        let lowerBound = current - segmentSearchWindow
        let upperBound = current + segmentSearchWindow

        var lo = 0, hi = points.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].distanceFromStart < lowerBound { lo = mid + 1 } else { hi = mid }
        }

        // Start one back so the segment that straddles the window's edge counts.
        var i = max(0, lo - 1)
        var best: (index: Int, distance: Double)?
        while i < points.count - 1, points[i].distanceFromStart <= upperBound {
            let d = NavigationTracker.perpendicularDistance(
                point: location.coordinate,
                a: points[i].coordinate,
                b: points[i + 1].coordinate).distance
            if d < (best?.distance ?? .infinity) { best = (i, d) }
            i += 1
        }
        return best
    }

    private struct Section {
        let index: Int
        let gpsDist: Double
        let routeDist: Double
        /// Route distance the section's nearby points cover.
        let span: Double
        let score: Double
    }

    /// Route distances the rider could be at, from the distance ridden since
    /// the progress base. Off route they could rejoin anywhere from where they
    /// left up to as far as they've ridden since.
    private func progressWindow(riderDistance: Double) -> ClosedRange<Double> {
        let slack = NavigationTracker.progressSlack
        guard let base = progressBase else { return -slack...slack }
        let ridden = max(0, riderDistance - (base.riderDistance ?? riderDistance))
        let widened = slack + ridden * NavigationTracker.progressDriftRate
        let expected = base.routeDistance + ridden
        let low = isOffRoute ? base.routeDistance : expected
        return (low - widened)...(expected + widened)
    }

    /// Route points within `candidateRadius`, grouped into sections by route
    /// distance and scored, best first. Also returns the closest point overall.
    private func scoredSections(
        location: CLLocation,
        route: ProcessedRoute,
        riderDistance: Double
    ) -> (sections: [Section], nearest: (index: Int, distance: Double)) {
        let riderCourse = location.course
        let currentRouteDist = route.points[max(0, min(currentSegmentIndex, route.points.count - 1))].distanceFromStart
        let window = progressWindow(riderDistance: riderDistance)

        // Phase 1: Gather all route points within candidateRadius
        struct Candidate {
            let index: Int
            let gpsDist: Double
        }

        var candidates: [Candidate] = []
        var globalBestIndex = 0
        var globalBestDist = Double.greatestFiniteMagnitude

        for i in 0..<route.points.count {
            let point = route.points[i]
            let pointLoc = CLLocation(
                latitude: point.coordinate.latitude,
                longitude: point.coordinate.longitude)
            let dist = location.distance(from: pointLoc)

            if dist < globalBestDist {
                globalBestDist = dist
                globalBestIndex = i
            }

            if dist <= candidateRadius {
                candidates.append(Candidate(index: i, gpsDist: dist))
            }
        }

        guard !candidates.isEmpty else { return ([], (globalBestIndex, globalBestDist)) }

        // Phase 2: Cluster candidates by route distance
        candidates.sort { route.points[$0.index].distanceFromStart < route.points[$1.index].distanceFromStart }

        var clusters: [[Candidate]] = []
        var currentCluster: [Candidate] = [candidates[0]]

        for i in 1..<candidates.count {
            let prevRouteDist = route.points[currentCluster.last!.index].distanceFromStart
            let thisRouteDist = route.points[candidates[i].index].distanceFromStart
            if thisRouteDist - prevRouteDist > clusterGap {
                clusters.append(currentCluster)
                currentCluster = [candidates[i]]
            } else {
                currentCluster.append(candidates[i])
            }
        }
        clusters.append(currentCluster)

        // Phase 3: Score each cluster's best representative
        var scored: [Section] = []

        for cluster in clusters {
            let best = cluster.min(by: { $0.gpsDist < $1.gpsDist })!
            let point = route.points[best.index]

            var score = 0.0

            // GPS proximity (0-100): dominant signal
            score += (best.gpsDist / candidateRadius) * 100.0

            // Heading alignment (0-50): disambiguates double-backs
            if riderCourse >= 0 {
                let bearingDiff = abs(headingDelta(riderCourse, point.bearingToNext))
                score += (bearingDiff / 180.0) * 50.0
            }

            // Route continuity (0-40): prevents oscillation
            let routeDistDelta = abs(point.distanceFromStart - currentRouteDist)
            score += min(routeDistDelta * 0.02, 40.0)

            // Forward progress bias (0-20): mild penalty for large backward jumps
            if hasJoinedRoute {
                if point.distanceFromStart < currentRouteDist - 500 {
                    score += 20.0
                } else if point.distanceFromStart < currentRouteDist - 50 {
                    score += 10.0
                }
            }

            // Ride progress (0-300): outweighs GPS and heading, so a pass of
            // the same streets from another part of the route can't win.
            let outside = max(window.lowerBound - point.distanceFromStart,
                              point.distanceFromStart - window.upperBound, 0)
            score += min(outside * NavigationTracker.progressWeight, NavigationTracker.progressPenaltyCap)

            let span = route.points[cluster.last!.index].distanceFromStart
                - route.points[cluster.first!.index].distanceFromStart
            scored.append(Section(
                index: best.index,
                gpsDist: best.gpsDist,
                routeDist: point.distanceFromStart,
                span: span,
                score: score))
        }

        scored.sort { $0.score < $1.score }
        return (scored, (globalBestIndex, globalBestDist))
    }

    /// `isSure` means there was only one section to pick, so the match can
    /// re-base ride progress.
    private func findNearest(
        location: CLLocation,
        in route: ProcessedRoute,
        riderDistance: Double
    ) -> (index: Int, distance: Double, isSure: Bool) {
        let currentRouteDist = route.points[max(0, min(currentSegmentIndex, route.points.count - 1))].distanceFromStart
        let refine: (Int, Double) -> Double = { idx, fallback in
            self.refinedSegmentDistance(index: idx, fallback: fallback, location: location, route: route)
        }

        let found = scoredSections(location: location, route: route, riderDistance: riderDistance)
        let scored = found.sections

        // Nothing within candidateRadius, so take the closest point overall.
        guard let winner = scored.first else {
            if !hasJoinedRoute && found.nearest.distance <= offRouteThreshold {
                hasJoinedRoute = true
            }
            jumpCandidate = nil
            return (found.nearest.index, refine(found.nearest.index, found.nearest.distance), false)
        }

        let isSure = scored.count == 1 && winner.span <= NavigationTracker.sureSectionSpan
        let sections = scored.map { (index: $0.index, gpsDist: $0.gpsDist, routeDist: $0.routeDist) }

        // Pre-join: accept immediately
        if !hasJoinedRoute {
            if winner.gpsDist <= offRouteThreshold {
                hasJoinedRoute = true
            }
            jumpCandidate = nil
            return (winner.index, refine(winner.index, winner.gpsDist), isSure)
        }

        if let flip = wrongWayCorrection(location: location, sections: sections, currentRouteDist: currentRouteDist, in: route) {
            jumpCandidate = nil
            // Riding direction settles which leg this is, so progress follows it.
            progressBase = ProgressBase(routeDistance: flip.routeDist, riderDistance: riderDistance)
            print("[Nav] Wrong way on index \(currentSegmentIndex), "
                + "snapped to opposite leg at index \(flip.index) (dist=\(Int(flip.routeDist))m)")
            return (flip.index, refine(flip.index, flip.gpsDist), false)
        }

        // Phase 4: Section jump confirmation
        let isSameSection = abs(winner.routeDist - currentRouteDist) < clusterGap
        let isForwardProgress = winner.routeDist > currentRouteDist

        if isSameSection || isForwardProgress {
            // Same section or moving forward along route — accept immediately
            jumpCandidate = nil
            return (winner.index, refine(winner.index, winner.gpsDist), isSure)
        }

        // Backward jump to different section — require confirmation
        if let existing = jumpCandidate {
            let existingRouteDist = route.points[existing.segmentIndex].distanceFromStart
            if abs(existingRouteDist - winner.routeDist) < clusterGap {
                // Same target section as previous sample
                let newCount = existing.sampleCount + 1
                if newCount >= jumpConfirmationThreshold {
                    jumpCandidate = nil
                    print("[Nav] Section jump to index \(winner.index) "
                        + "(dist=\(Int(winner.routeDist))m) "
                        + "confirmed after \(newCount) samples")
                    return (winner.index, refine(winner.index, winner.gpsDist), isSure)
                } else {
                    jumpCandidate = (segmentIndex: winner.index, sampleCount: newCount)
                }
            } else {
                // Different target — reset
                jumpCandidate = (segmentIndex: winner.index, sampleCount: 1)
            }
        } else {
            jumpCandidate = (segmentIndex: winner.index, sampleCount: 1)
        }

        // While confirming, stay on current section if possible
        if let fallback = scored.first(where: { abs($0.routeDist - currentRouteDist) < clusterGap }) {
            return (fallback.index, refine(fallback.index, fallback.gpsDist), false)
        }

        // No current-section cluster (drifted away) — accept jump immediately
        jumpCandidate = nil
        return (winner.index, refine(winner.index, winner.gpsDist), isSure)
    }

    // On out and back routes the rider can get matched to the leg going the
    // other way. If they're riding against the leg they're on and another
    // leg right here points their way, move to it without waiting for the
    // usual backward jump confirmation.
    private func wrongWayCorrection(
        location: CLLocation,
        sections: [(index: Int, gpsDist: Double, routeDist: Double)],
        currentRouteDist: Double,
        in route: ProcessedRoute
    ) -> (index: Int, gpsDist: Double, routeDist: Double)? {
        let course = location.course
        guard course >= 0, location.speed >= NavigationTracker.wrongWayMinSpeed else { return nil }

        let onCurrent = sections
            .filter { abs($0.routeDist - currentRouteDist) < clusterGap }
            .min(by: { $0.gpsDist < $1.gpsDist })
        guard let current = onCurrent,
              abs(headingDelta(course, route.points[current.index].bearingToNext)) > NavigationTracker.wrongWayHeading
        else { return nil }

        return sections
            .filter {
                abs($0.routeDist - currentRouteDist) >= clusterGap
                    && $0.gpsDist <= NavigationTracker.wrongWayMaxLegGap
                    && abs(headingDelta(course, route.points[$0.index].bearingToNext)) < NavigationTracker.rightWayHeading
            }
            .min(by: { $0.gpsDist < $1.gpsDist })
    }

    // Compute clustered rejoin candidates when off-route
    private func computeRejoinCandidates(location: CLLocation, route: ProcessedRoute) -> [RejoinCandidate] {
        let maxRejoinScanDistance: Double = 500

        // Find all points within scan distance
        struct NearbyPoint {
            let index: Int
            let gpsDist: Double
            let routeDist: Double
            let coord: CLLocationCoordinate2D
        }

        // Project onto segments, not just route points, so a long straight
        // with far apart points still offers a rejoin spot right beside you.
        var nearby: [NearbyPoint] = []
        let points = route.points
        for i in 0..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            let r = NavigationTracker.perpendicularDistance(
                point: location.coordinate, a: a.coordinate, b: b.coordinate)
            if r.distance < maxRejoinScanDistance {
                nearby.append(NearbyPoint(
                    index: i,
                    gpsDist: r.distance,
                    routeDist: a.distanceFromStart + (b.distanceFromStart - a.distanceFromStart) * r.t,
                    coord: NavigationTracker.interpolate(a.coordinate, b.coordinate, r.t)))
            }
        }

        guard !nearby.isEmpty else { return [] }

        // Sort by route distance for clustering
        let sorted = nearby.sorted { $0.routeDist < $1.routeDist }

        // Cluster: new cluster when route-distance gap > 200m
        var clusters: [[NearbyPoint]] = []
        var currentCluster: [NearbyPoint] = [sorted[0]]

        for i in 1..<sorted.count {
            if sorted[i].routeDist - sorted[i - 1].routeDist > 200 {
                clusters.append(currentCluster)
                currentCluster = [sorted[i]]
            } else {
                currentCluster.append(sorted[i])
            }
        }
        clusters.append(currentCluster)

        // Take closest point from each cluster
        var candidates: [RejoinCandidate] = clusters.compactMap { cluster in
            guard let closest = cluster.min(by: { $0.gpsDist < $1.gpsDist }) else { return nil }
            return RejoinCandidate(
                segmentIndex: closest.index,
                coordinate: closest.coord,
                distance: closest.gpsDist)
        }

        // Sort by GPS distance, limit to 3
        candidates.sort { $0.distance < $1.distance }
        if candidates.count > 3 {
            candidates = Array(candidates.prefix(3))
        }

        return candidates
    }

    private func headingDelta(_ a: Double, _ b: Double) -> Double {
        var delta = b - a
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return delta
    }

    /// Straight cues are skipped. Leaving the route there is just "off route".
    private func findMissedTurn(at location: CLLocation, in route: ProcessedRoute) -> TurnPoint? {
        if let turn = lastPassedTurn, turn.direction != .straight {
            let turnLoc = CLLocation(latitude: turn.coordinate.latitude, longitude: turn.coordinate.longitude)
            if location.distance(from: turnLoc) < missedTurnProximity {
                return turn
            }
        }

        if let turn = nextTurn, turn.direction != .straight {
            let turnLoc = CLLocation(latitude: turn.coordinate.latitude, longitude: turn.coordinate.longitude)
            if location.distance(from: turnLoc) < missedTurnProximity {
                return turn
            }
        }

        return nil
    }

    private func interpolateDistance(
        location: CLLocation,
        nearestIndex: Int,
        route: ProcessedRoute
    ) -> Double {
        let baseDist = route.points[nearestIndex].distanceFromStart

        if nearestIndex < route.points.count - 1 {
            let curr = route.points[nearestIndex]
            let next = route.points[nearestIndex + 1]
            let segLen = next.distanceFromStart - curr.distanceFromStart
            guard segLen > 0 else { return baseDist }

            let currLoc = CLLocation(
                latitude: curr.coordinate.latitude,
                longitude: curr.coordinate.longitude)
            let nextLoc = CLLocation(
                latitude: next.coordinate.latitude,
                longitude: next.coordinate.longitude)

            let totalDist = currLoc.distance(from: nextLoc)
            let distFromCurr = location.distance(from: currLoc)
            let distFromNext = location.distance(from: nextLoc)

            guard totalDist > 0 else { return baseDist }

            let cosAngle = (distFromCurr * distFromCurr + totalDist * totalDist - distFromNext * distFromNext)
                / (2 * distFromCurr * totalDist)
            let projection = distFromCurr * max(-1, min(1, cosAngle))
            let ratio = max(0, min(1, projection / totalDist))

            return baseDist + segLen * ratio
        }

        return baseDist
    }

    enum TurnAlert {
        case warning(TurnPoint)
        case imminent(TurnPoint)
    }

    private var lastAlertedTurnIndex: Int?
    private var lastAlertLevel: TurnAlert?

    private func checkTurnAlert(
        previousTurn: TurnPoint?,
        previousDistance: Double
    ) -> TurnAlert? {
        guard let turn = nextTurn else { return nil }

        if turn.index != lastAlertedTurnIndex {
            lastAlertedTurnIndex = nil
        }

        if distanceToNextTurn <= turnAlertDistance {
            if lastAlertedTurnIndex != turn.index || !isImminentAlert(lastAlertLevel) {
                lastAlertedTurnIndex = turn.index
                lastAlertLevel = .imminent(turn)
                return .imminent(turn)
            }
        }
        else if distanceToNextTurn <= turnWarningDistance {
            if lastAlertedTurnIndex != turn.index {
                lastAlertedTurnIndex = turn.index
                lastAlertLevel = .warning(turn)
                return .warning(turn)
            }
        }

        return nil
    }
    private func isImminentAlert(_ alert: TurnAlert?) -> Bool {
        if case .imminent = alert { return true }
        return false
    }
}
