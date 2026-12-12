//
//  RideSimulator.swift
//  OG Bike Computer
//
//  Created by Aidan Weinberg on 3/6/26.
//

#if DEBUG
import Foundation
import CoreLocation
import Combine

class RideSimulator: ObservableObject {
    @Published var isPlaying = false
    @Published var progress: Double = 0
    @Published var currentPointIndex: Int = 0
    @Published var playbackSpeed: Double = 2

    private(set) var track: SimGPXLoader.SimTrack?
    private var syntheticStart: SyntheticRide?
    private var synthetic: SyntheticRide?
    private var syntheticOwed = 0.0
    private weak var workout: WorkoutManager?
    private var timer: Timer?

    let speedOptions: [Double] = [1, 2, 4, 8, 16, 32, 64]

    var pointCount: Int { syntheticStart?.count ?? track?.locations.count ?? 0 }
    var isLoaded: Bool { (track != nil || syntheticStart != nil) && pointCount >= 2 }
    var trackName: String { syntheticStart.map { "Synthetic \($0.count / 3600) h" } ?? track?.name ?? "—" }

    func load(_ simTrack: SimGPXLoader.SimTrack) {
        syntheticStart = nil
        synthetic = nil
        track = simTrack
        currentPointIndex = 0
        progress = 0
        print("[Sim] Track loaded: \(simTrack.name), \(simTrack.locations.count) pts")
    }

    /// Plays a synthetic ride in place of a track. Starts at 64x, which runs
    /// 10 hours in about 9 minutes.
    func loadSynthetic(_ ride: SyntheticRide) {
        track = nil
        syntheticStart = ride
        synthetic = ride
        currentPointIndex = 0
        progress = 0
        playbackSpeed = 64
        print("[Sim] Synthetic ride loaded, \(ride.count) pts")
    }

    func attach(to workout: WorkoutManager) {
        self.workout = workout
    }

    func play() {
        if synthetic != nil {
            guard let workout else { return }
            isPlaying = true
            playSynthetic(workout: workout)
            return
        }
        guard let track = track, track.locations.count >= 2, let workout = workout else { return }
        isPlaying = true
        scheduleNext(track: track, workout: workout)
    }

    func pause() {
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    func stop() {
        pause()
        currentPointIndex = 0
        progress = 0
        synthetic = syntheticStart
    }

    func cycleSpeed() {
        guard let idx = speedOptions.firstIndex(of: playbackSpeed) else {
            playbackSpeed = speedOptions.first ?? 1
            return
        }
        playbackSpeed = speedOptions[(idx + 1) % speedOptions.count]

        // The synthetic timer reads the speed every tick.
        if isPlaying && synthetic == nil {
            timer?.invalidate()
            timer = nil
            guard let track = track, let workout = workout else { return }
            scheduleNext(track: track, workout: workout)
        }
    }

    func seekTo(_ fraction: Double) {
        guard let track = track, let workout = workout else { return }
        let index = Int(fraction * Double(track.locations.count - 1))
        currentPointIndex = max(0, min(index, track.locations.count - 1))
        progress = fraction

        // Compute speed from neighboring points for a realistic location
        let loc = track.locations[currentPointIndex]
        let speed = computeSpeed(at: currentPointIndex, in: track.locations)
        let enriched = enrichLocation(loc, speed: speed, course: computeCourse(at: currentPointIndex, in: track.locations))
        workout.simTrackHeartRate = track.heartRates[currentPointIndex]
        workout.processLocation(enriched)
    }

    /// Feeds the fixes owed every quarter second, so the map redraws a few
    /// times a second however fast the ride plays, like it does on a real ride.
    private func playSynthetic(workout: WorkoutManager) {
        timer?.invalidate()
        syntheticOwed = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.syntheticOwed += self.playbackSpeed * 0.25
            while self.syntheticOwed >= 1 {
                self.syntheticOwed -= 1
                guard let location = self.synthetic?.next() else {
                    self.pause()
                    print("[Sim] Playback complete")
                    return
                }
                workout.simTrackHeartRate = nil
                workout.processLocation(location)
                self.currentPointIndex += 1
            }
            self.progress = Double(self.currentPointIndex) / Double(max(self.pointCount, 1))
        }
    }

    // Schedule the next point using real timestamp gaps scaled by playback speed
    private func scheduleNext(track: SimGPXLoader.SimTrack, workout: WorkoutManager) {
        guard isPlaying, currentPointIndex < track.locations.count else {
            if currentPointIndex >= track.locations.count {
                pause()
                print("[Sim] Playback complete")
            }
            return
        }

        let loc = track.locations[currentPointIndex]
        let speed = computeSpeed(at: currentPointIndex, in: track.locations)
        let course = computeCourse(at: currentPointIndex, in: track.locations)
        let enriched = enrichLocation(loc, speed: speed, course: course)
        workout.simTrackHeartRate = track.heartRates[currentPointIndex]
        workout.processLocation(enriched)

        let i = currentPointIndex
        currentPointIndex += 1
        progress = Double(currentPointIndex) / Double(track.locations.count)

        // Compute delay to next point
        if currentPointIndex < track.locations.count {
            let currentTS = track.locations[i].timestamp
            let nextTS = track.locations[currentPointIndex].timestamp
            var gap = nextTS.timeIntervalSince(currentTS) / playbackSpeed
            gap = max(0.01, min(gap, 5.0 / playbackSpeed)) // clamp crazy gaps

            timer = Timer.scheduledTimer(withTimeInterval: gap, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.scheduleNext(track: track, workout: workout)
            }
        } else {
            pause()
            print("[Sim] Playback complete")
        }
    }

    private func computeSpeed(at index: Int, in locations: [CLLocation]) -> Double {
        guard index > 0 else {
            if locations.count > 1 {
                let dist = locations[1].distance(from: locations[0])
                let dt = locations[1].timestamp.timeIntervalSince(locations[0].timestamp)
                return dt > 0 ? dist / dt : 0
            }
            return 0
        }
        let prev = locations[index - 1]
        let curr = locations[index]
        let dist = curr.distance(from: prev)
        let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
        return dt > 0 ? dist / dt : 0
    }

    private func computeCourse(at index: Int, in locations: [CLLocation]) -> Double {
        let next = index < locations.count - 1 ? index + 1 : index
        let prev = index > 0 ? index - 1 : index
        guard prev != next else { return -1 }
        let from = locations[prev].coordinate
        let to = locations[next].coordinate
        return RouteProcessor.bearing(from: from, to: to)
    }

    private func enrichLocation(_ loc: CLLocation, speed: Double, course: Double) -> CLLocation {
        CLLocation(
            coordinate: loc.coordinate,
            altitude: loc.altitude,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            course: course,
            courseAccuracy: 10,
            speed: speed,
            speedAccuracy: 1,
            timestamp: Date())
    }
}
#endif
