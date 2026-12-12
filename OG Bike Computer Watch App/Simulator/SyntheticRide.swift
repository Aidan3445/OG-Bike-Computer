//
//  SyntheticRide.swift
//  OG Bike Computer Watch App
//

#if DEBUG
import CoreLocation

/// A made-up ride for checking memory on long rides without riding them.
/// One fix a second at 6 to 10 m/s around a wobbly loop about 90 km
/// across for 10 hours, so the map keeps zooming out like a long real ride.
/// Fixes are made one at a time, so the sim never holds a second copy.
struct SyntheticRide {
    let count: Int
    private let startDate: Date
    private var coordinate: CLLocationCoordinate2D
    private var index = 0

    init(hours: Double, start: CLLocationCoordinate2D, startDate: Date) {
        count = Int(hours * 3600)
        self.startDate = startDate
        coordinate = start
    }

    /// Where a sim with nothing else to go on starts: the first bundled track.
    static func defaultStart(_ tracks: [SimGPXLoader.SimTrack]) -> CLLocationCoordinate2D {
        tracks.first?.locations.first?.coordinate
            ?? CLLocationCoordinate2D(latitude: 42.355, longitude: -71.065)
    }

    mutating func next() -> CLLocation? {
        guard index < count else { return nil }
        let t = Double(index)
        let speed = 8 + 2 * sin(t / 900 * 2 * .pi)
        let heading = 2 * .pi * t / Double(count) + 0.5 * sin(t / 600 * 2 * .pi)
        var course = (heading * 180 / .pi).truncatingRemainder(dividingBy: 360)
        if course < 0 { course += 360 }
        let location = CLLocation(
            coordinate: coordinate,
            altitude: 30 + 20 * sin(t / 1800 * 2 * .pi),
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            course: course,
            courseAccuracy: 10,
            speed: speed,
            speedAccuracy: 1,
            timestamp: startDate.addingTimeInterval(t))
        let metersPerDegree = 111_320.0
        coordinate.latitude += speed * cos(heading) / metersPerDegree
        coordinate.longitude +=
            speed * sin(heading) / (metersPerDegree * cos(coordinate.latitude * .pi / 180))
        index += 1
        return location
    }
}

extension WorkoutManager {
    /// Saves a held ride whose track is a synthetic ride ending now, so
    /// continuing it starts a real ride with a long trail behind it.
    func makeSyntheticHeldRide(hours: Double, fallbackStart: CLLocationCoordinate2D) {
        guard let rideStore, rideStore.heldRide == nil else { return }
        let start =
            locationManager.location?.coordinate ?? currentLocation?.coordinate ?? fallbackStart
        let duration = hours * 3600
        let startDate = Date().addingTimeInterval(-duration)

        var ride = SyntheticRide(hours: hours, start: start, startDate: startDate)
        var locations: [CLLocation] = []
        while let location = ride.next() { locations.append(location) }
        var distance = 0.0
        for i in locations.indices.dropFirst() {
            distance += locations[i].distance(from: locations[i - 1])
        }
        let id = UUID()
        let trackFilename = "\(id.uuidString).track"
        let data = TrackEncoder.encodeV5(
            locations, heartRates: Array(repeating: 140, count: locations.count),
            powers: Array(repeating: 180, count: locations.count))
        do {
            try data.write(
                to: ConnectivityManager.ridesDirectory.appendingPathComponent(trackFilename),
                options: .atomic)
        } catch {
            print("[Sim] Failed to write synthetic held ride: \(error)")
            return
        }
        let summary = RideSummary(
            id: id, name: "Synthetic \(Int(hours)) h", activityType: .cycling, date: startDate,
            elapsedTime: duration, movingTime: duration, distance: distance, calories: 0,
            elevationGain: 0, elevationLoss: 0, avgSpeed: distance / duration,
            pointCount: locations.count, trackFilename: trackFilename,
            avgPower: 180, maxPower: 180, avgHeartRate: 140, maxHeartRate: 140,
            isOnHold: true)
        rideStore.update(summary)
        print("[Sim] Synthetic held ride saved, \(locations.count) pts")
    }
}
#endif
