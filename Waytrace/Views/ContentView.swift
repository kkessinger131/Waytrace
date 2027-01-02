import SwiftUI
import MapKit
import UIKit

struct ContentView: View {
    @EnvironmentObject private var recorder: LocationRecorder
    @State private var sessions: [TrackSession] = []
    @State private var pendingDelete: TrackSession?
    @State private var exporting: TrackSession?
    @StateObject private var summaries = SummaryCache()
    @State private var showSettings = false
    @State private var showExportAll = false
    @ObservedObject private var unsaved = FlightReminders.shared
    @State private var showFlights = false
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @Namespace private var mapScope

    var body: some View {
        NavigationStack {
            List {
                if let ask = unsaved.flights.notice(day: FlightNotice.day) {
                    Section {
                        Button { showFlights = true } label: { FlightNotice(title: ask.title, detail: ask.detail) }
                    }
                }

                Section {
                    Map(position: $camera, scope: mapScope) {
                        UserAnnotation()
                        ForEach(TrackLine.lines(from: recorder.points)) { line in
                            MapPolyline(coordinates: line.coordinates)
                                .stroke(.red, lineWidth: 4)
                        }
                    }
                    .mapControls { MapScaleView() }
                    .overlay(alignment: .bottomTrailing) { MapButtons(scope: mapScope, position: $camera) }
                    .mapScope(mapScope)
                    .frame(height: 240)
                    .listRowInsets(EdgeInsets())
                }

                if let expiry = SigningInfo.current, SigningInfo.isExpiringSoon(expiry: expiry, now: Date()) {
                    Section { ExpiryBanner(expiry: expiry) }
                }

                Section { StatusView() }

                Section("Recordings") {
                    if sessions.isEmpty {
                        Text("Nothing recorded yet. Press RECORD to start.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sessions) { session in
                        let active = recorder.isRecording && session.name == recorder.sessionName
                        NavigationLink(value: session) {
                            SessionRow(session: session, isActive: active, summary: summaries.byID[session.id]?.summary)
                        }
                        .swipeActions(edge: .leading) {
                            Button { exporting = session } label: { Label("Export", systemImage: "square.and.arrow.up") }
                                .tint(.blue)
                        }
                        .swipeActions(edge: .trailing) {
                            if !active {
                                // Not role: .destructive, which would take the row away before
                                // the question is answered.
                                Button { pendingDelete = session } label: { Label("Delete", systemImage: "trash") }
                                    .tint(.red)
                            }
                        }
                        // On the row itself, so the question appears beside it.
                        .confirmationDialog(deleteTitle(session),
                                            isPresented: Binding(get: { pendingDelete == session },
                                                                 set: { if !$0 { pendingDelete = nil } }),
                                            titleVisibility: .visible) {
                            Button("Delete", role: .destructive) { delete(session) }
                            Button("Cancel", role: .cancel) { pendingDelete = nil }
                        } message: {
                            Text("Its points are removed from this iPhone. Files you've already exported or made with Road to KML aren't affected. This can't be undone.")
                        }
                    }
                }
            }
            .navigationTitle("Waytrace")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: TrackSession.self) { session in
                SessionDetailView(session: session)
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    Button {
                        showExportAll = true
                    } label: {
                        Label("Export all", systemImage: "square.and.arrow.up.on.square")
                    }
                    .disabled(sessions.isEmpty)
                }
            }
            .safeAreaInset(edge: .bottom) { ControlBar() }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(isPresented: $showFlights) { FlightAnswerView() }
            .sheet(isPresented: $showExportAll) {
                ExportSheet(sessions: sessions, title: "All recordings", baseName: "waytrace_all")
            }
            .sheet(item: $exporting) { s in
                ExportSheet(sessions: [s], title: s.name, baseName: s.name)
            }
            .task(id: recorder.libraryRevision) { reload() }
            .refreshable { reload() }
        }
    }

    private func reload() {
        sessions = TrackStore.shared.sessions()
        summaries.fill(sessions.filter { !(recorder.isRecording && $0.name == recorder.sessionName) })
    }

    private func deleteTitle(_ s: TrackSession) -> String {
        let when = s.startDate?.formatted(date: .abbreviated, time: .shortened) ?? s.name
        return "Delete the recording from \(when)?"
    }

    private func delete(_ session: TrackSession) {
        pendingDelete = nil
        if recorder.isRecording && session.name == recorder.sessionName { return }
        try? TrackStore.shared.delete(session)
        withAnimation { reload() }
    }
}

/// Each recording's duration and distance, read in the background and kept for as long as
/// its file doesn't change.
@MainActor
private final class SummaryCache: ObservableObject {
    struct Entry { let size: Int64?; let summary: RecordingSummary }
    @Published private(set) var byID: [String: Entry] = [:]
    private var working: Set<String> = []

    func fill(_ sessions: [TrackSession]) {
        let todo = sessions.compactMap { s -> (TrackSession, Int64?)? in
            let size = s.fileSize
            if byID[s.id]?.size == size || working.contains(s.id) { return nil }
            return (s, size)
        }
        guard !todo.isEmpty else { return }
        todo.forEach { working.insert($0.0.id) }
        Task {
            for (s, size) in todo {
                let url = s.url
                let summary = await Task.detached(priority: .utility) {
                    RecordingSummary(points: TrackStore.shared.loadPoints(from: url))
                }.value
                working.remove(s.id)
                if let summary { byID[s.id] = Entry(size: size, summary: summary) }
            }
        }
    }
}

/// The two big buttons, pinned to the bottom of the screen within thumb reach.
private struct ControlBar: View {
    @EnvironmentObject private var recorder: LocationRecorder
    @State private var confirmStop = false
    @State private var started = 0
    @State private var stopped = 0

    private var stopMessage: String {
        var parts: [String] = []
        if let start = recorder.sessionStart {
            parts.append("Recording since \(start.formatted(date: .omitted, time: .shortened))")
        }
        parts.append("\(recorder.stats.saved) point\(recorder.stats.saved == 1 ? "" : "s") saved")
        return parts.joined(separator: ", ") + ". RECORD starts a new recording afterwards."
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                recorder.record()
                started += 1
            } label: {
                Label("RECORD", systemImage: "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .tint(.red)
            .disabled(recorder.isRecording)

            Button {
                confirmStop = true
            } label: {
                Label("STOP", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .tint(.gray)
            .disabled(!recorder.isRecording)
            .onChange(of: recorder.stopRequested) { _, asked in
                if asked { confirmStop = true; recorder.stopRequested = false }
            }
            .onAppear {
                if recorder.stopRequested { confirmStop = true; recorder.stopRequested = false }
            }
            .confirmationDialog("Stop recording?", isPresented: $confirmStop, titleVisibility: .visible) {
                Button("Stop recording", role: .destructive) { recorder.stop(); stopped += 1 }
                Button("Keep recording", role: .cancel) {}
            } message: {
                Text(stopMessage)
            }
        }
        .sensoryFeedback(.start, trigger: started)
        .sensoryFeedback(.stop, trigger: stopped)
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .font(.headline)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

/// In the final 24 hours before this install stops opening.
private struct ExpiryBanner: View {
    let expiry: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Waytrace stops opening \(expiry.formatted(date: .abbreviated, time: .shortened))", systemImage: "clock.badge.exclamationmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text("Refresh it with Sideloadly before then. For the automatic refresh, the screen needs to be on, on the same Wi-Fi as your PC (or plugged in). A refresh closes Waytrace, so open it afterwards to check that recording has picked up again.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct StatusView: View {
    @EnvironmentObject private var recorder: LocationRecorder
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(recorder.isRecording ? Color.red : Color.secondary)
                    .frame(width: 10, height: 10)
                if recorder.isRecording, let start = recorder.sessionStart {
                    Text("Recording")
                    Text(start, style: .timer).monospacedDigit()
                } else {
                    Text("Stopped")
                }
                Spacer()
                Text("\(recorder.stats.saved) points").monospacedDigit()
            }
            .font(.headline)

            if recorder.isRecording || recorder.stats.attempts > 0 {
                Text("\(recorder.stats.attempts) attempts · \(recorder.stats.skippedTooClose) within \(Int(SamplingPolicy.current.minDistance)) m · \(recorder.stats.skippedPoorAccuracy) low accuracy · \(recorder.stats.atTurns) at turns")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if recorder.isRecording, let note = recorder.resumeNote {
                Label(note, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.yellow)
            }

            if recorder.isRecording, let since = recorder.restingSince {
                Label("GPS resting since \(since.formatted(date: .omitted, time: .shortened)): you've stayed in one place. Still recording; it wakes the moment you move.",
                      systemImage: "leaf")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else if recorder.isRecording, let since = recorder.lostSince {
                Label("No GPS signal since \(since.formatted(date: .omitted, time: .shortened)). Still recording; it looks again every minute.",
                      systemImage: "antenna.radiowaves.left.and.right.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if recorder.isRecording, let note = recorder.restNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let fix = recorder.lastFix, recorder.isRecording {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    row("Position", Fmt.coordinate(fix.coordinate))
                    row("Accuracy", Fmt.accuracy(fix.horizontalAccuracy))
                    row("Speed", Fmt.speed(fix.speed))
                    row("Direction", Fmt.course(fix.course))
                    row("Altitude", Fmt.altitude(fix.altitude, accuracy: fix.verticalAccuracy))
                    row("Fix time", fix.timestamp.formatted(date: .omitted, time: .standard))
                }
                .font(.footnote.monospacedDigit())
            }

            if recorder.authorization == .authorizedWhenInUse {
                notice("Location is set to “While Using the App”.",
                       "Recording keeps going in the background, but if iOS ever closes the app it can't restart itself. Set Location to “Always” to let it resume on its own.",
                       button: "Open Settings")
            }
            if !recorder.hasPreciseLocation {
                notice("Precise Location is off.",
                       "Points will be off by up to a few kilometres. Turn on Precise Location for Waytrace.",
                       button: "Open Settings")
            }
            if let message = recorder.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }

    private func notice(_ title: String, _ body: String, button: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(body).font(.footnote).foregroundStyle(.secondary)
            Button(button) {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.borderless)
        }
        .padding(.top, 4)
    }
}

private struct SessionRow: View {
    let session: TrackSession
    let isActive: Bool
    let summary: RecordingSummary?

    private var detail: String {
        if isActive { return "Recording…" }
        let size = Fmt.fileSize(session.fileSize)
        guard let s = summary else { return size }
        let what = s.points < 2 ? "\(s.points) point" : "\(Fmt.duration(s.duration)) · \(Fmt.distance(s.distance))"
        return size.isEmpty ? what : "\(what) · \(size)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.startDate?.formatted(date: .abbreviated, time: .shortened) ?? session.name)
            Text(detail)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(isActive ? Color.red : Color.secondary)
        }
    }
}
