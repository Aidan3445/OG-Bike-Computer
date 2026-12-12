//
//  SimulationView.swift
//  OG Bike Computer
//
//  Created by Aidan Weinberg on 3/6/26.
//

#if DEBUG
import SwiftUI

struct SimulationView: View {
    @ObservedObject var store: RouteStore
    @ObservedObject var workout: WorkoutManager
    @ObservedObject var simulator: RideSimulator

    @State private var selectedRoute: Route?
    @State private var simTracks: [SimGPXLoader.SimTrack] = []
    @State private var simRoutes: [Route] = []
    @State private var selectedTrack: SimGPXLoader.SimTrack?
    @State private var isLoading = false
    @State private var heldRideSaved = false

    var body: some View {
        List {
            if isLoading {
                Section {
                    VStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(1.5)
                        Text("Processing route…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
            } else {
                Section("Nav Route") {
                    if let route = selectedRoute {
                        HStack {
                            Text(route.name).font(.caption)
                            Spacer()
                            Button("Clear") { selectedRoute = nil }
                                .font(.caption2)
                        }
                    } else {
                        ForEach(store.routes + simRoutes) { route in
                            Button(route.name) { selectedRoute = route }
                                .font(.caption)
                        }
                    }
                }

                Section("Replay Track") {
                    if let track = selectedTrack {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.name).font(.caption)
                                Text("\(track.locations.count) pts")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Clear") { selectedTrack = nil }
                                .font(.caption2)
                        }
                    } else if simTracks.isEmpty {
                        Text("No GPX files found in bundle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(simTracks.indices, id: \.self) { i in
                            Button {
                                selectedTrack = simTracks[i]
                                simulator.load(simTracks[i])
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(simTracks[i].name).font(.caption)
                                    Text("\(simTracks[i].locations.count) pts")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section {
                    Button("10 h Free Ride") {
                        selectedTrack = nil
                        simulator.loadSynthetic(SyntheticRide(
                            hours: 10, start: SyntheticRide.defaultStart(simTracks), startDate: Date()))
                        workout.clearRoute()
                        workout.startSimulation(activity: .cycling)
                        simulator.attach(to: workout)
                        simulator.play()
                    }
                    .font(.caption)
                    Button(heldRideSaved ? "Held Ride Saved" : "Held 10 h Ride") {
                        workout.makeSyntheticHeldRide(
                            hours: 10, fallbackStart: SyntheticRide.defaultStart(simTracks))
                        heldRideSaved = true
                    }
                    .font(.caption)
                    .disabled(heldRideSaved || workout.rideStore?.heldRide != nil)
                } header: {
                    Text("Long Ride")
                } footer: {
                    Text("Held 10 h Ride saves a held ride ending here, to continue as a real ride. Needs no other held ride.")
                }

                // The simulator keeps its last track loaded, so check the pick too.
                if selectedTrack != nil && simulator.isLoaded {
                    Section {
                        Button(selectedRoute == nil ? "Start Free Ride" : "Start Simulation") {
                            startSimulation()
                        }
                        .tint(.green)
                    } footer: {
                        if selectedRoute == nil {
                            Text("No nav route picked, so this replays as a free ride.")
                        }
                    }
                }
            }
        }
        .navigationTitle("Simulate")
        .onAppear {
            if simTracks.isEmpty {
                simTracks = SimGPXLoader.loadAll()
            }
            if simRoutes.isEmpty {
                simRoutes = SimGPXLoader.loadRoutes()
            }
        }
    }

    private func startSimulation() {
        guard let route = selectedRoute else {
            workout.clearRoute()
            workout.startSimulation(activity: .cycling)
            simulator.attach(to: workout)
            simulator.play()
            return
        }
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            workout.loadRoute(route)
            DispatchQueue.main.async {
                workout.startSimulation(activity: .cycling)
                simulator.attach(to: workout)
                simulator.play()
            }
        }
    }
}

// Overlay shown during active simulation — wraps real WorkoutView with controls
struct SimPlaybackOverlay: View {
    @ObservedObject var simulator: RideSimulator
    @ObservedObject var workout: WorkoutManager
    @StateObject private var metricConfig = MetricConfigStore()

    var body: some View {
        WorkoutView(
            workout: workout,
            metricConfig: metricConfig,
            onStop: {
                simulator.stop()
                workout.stop(save: false)
            }
        ) {
            VStack(spacing: 12) {
                Text("SIMULATION")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.yellow)

                ProgressView(value: simulator.progress)

                HStack(spacing: 12) {
                    Button(simulator.isPlaying ? "⏸" : "▶") {
                        if simulator.isPlaying {
                            simulator.pause()
                        } else {
                            simulator.play()
                        }
                    }

                    Button("\(Int(simulator.playbackSpeed))×") {
                        simulator.cycleSpeed()
                    }
                    .font(.caption.monospaced())

                    Spacer()

                    Text("\(simulator.currentPointIndex)/\(simulator.pointCount)")
                        .font(.system(size: 10).monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }
}
#endif
