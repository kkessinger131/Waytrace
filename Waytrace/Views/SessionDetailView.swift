import SwiftUI
import MapKit
import Charts

struct SessionDetailView: View {
    let session: TrackSession
    @EnvironmentObject private var recorder: LocationRecorder
    @Namespace private var mapScope
    @State private var points: [TrackPoint] = []
    @State private var loaded = false
    @State private var log = RecordingLog()
    @State private var showExport = false
    @State private var showRoadRun = false
    @State private var roadsMessage: String?
    @State private var startingRoads = false
    @State private var checkingPhotos = false
    @State private var photosMessage: String?
    /// Asks what to do with photos that are only in the KML.
    @State private var photoCheck: PhotoCheck?
    @ObservedObject private var roads = RoadJobs.shared

    private var isActive: Bool { recorder.isRecording && session.name == recorder.sessionName }
    /// The recording in progress shows its points as they come in.
    private var shown: [TrackPoint] { isActive ? recorder.points : points }

    /// Run road_to_kml --track on this recording (as Takeout Records.json, which keeps the
    /// accuracy and walking/driving label of every point), with the Roads tab's options.
    private func mapRoads() {
        do {
            let url = try roads.recordingInput(session)
            var form = RoadFormStore.shared.track
            form.files = [roads.argPath(url)]
            form.dateKind = .all
            form.shape.output = ""
            form.recordings = false     // just this recording, not every other one
            form.pickSomeTrips()
            var argv = form.build().0
            let recorded = TrackStore.shared.loadPoints(from: session.url)
            if let first = recorded.first?.time, let last = recorded.last?.time {
                argv = PhotoList.argv(argv, from: first, to: last)
                // A flight that took off in the recording before (cut at midnight) landed in this one.
                if form.flights, let before = roads.beforeInput(session.name, first: first) {
                    argv += ["--before", roads.argPath(before)]
                }
            }
            let label = "Roads traveled: " + (session.startDate?.formatted(date: .abbreviated, time: .shortened) ?? session.name)
            startingRoads = true
            Task {
                // Photos taken during the recording help find the roads.
                let started = await roads.start(argv, photosIn: PhotoPlacer.window(recorded), label: label)
                startingRoads = false
                if started.job != nil {
                    roadsMessage = started.note
                    showRoadRun = true
                } else {
                    roadsMessage = "A Road to KML run is already in progress."
                }
            }
        } catch {
            roadsMessage = "Couldn't prepare the recording: \(error.localizedDescription)"
        }
    }

    /// Photos can reach the library after a recording ends (from a camera or another phone).
    private func checkPhotos() {
        checkingPhotos = true
        photosMessage = nil
        let url = session.url
        Task {
            guard await RecordingKML.canSeePhotos(ask: true) else {
                photosMessage = "Waytrace can't see your photos, so nothing was changed. Allow it in Settings › Privacy & Security › Photos."
                checkingPhotos = false
                return
            }
            let check = await Task.detached(priority: .userInitiated) { RecordingKML.checkPhotos(url) }.value
            if check.gone.isEmpty { await savePhotos(check, keepingGone: true) } else { photoCheck = check }
            checkingPhotos = false
        }
    }

    private func savePhotos(_ check: PhotoCheck, keepingGone keep: Bool) async {
        if check.changes(keepingGone: keep) {
            guard await RecordingKML.write(for: session.url, photos: check.markers(keepingGone: keep)) else {
                photosMessage = "Couldn't save the KML. The old one is still there."
                return
            }
            Backup.shared.backUp(reason: "photos checked again")
        }
        photosMessage = check.summary(keepingGone: keep, backedUp: Backup.shared.isSet)
            + (PhotoLibrary.currentAccess == .limited ? " Only the photos you've shared with Waytrace were checked." : "")
    }

    var body: some View {
        List {
            if loaded && !shown.isEmpty {
                Section {
                    Map(initialPosition: .automatic, scope: mapScope) {
                        ForEach(TrackLine.lines(from: shown)) { line in
                            MapPolyline(coordinates: line.coordinates)
                                .stroke(.red, lineWidth: 4)
                        }
                        if let first = shown.first {
                            Marker("Start", systemImage: "flag", coordinate: first.coordinate)
                                .tint(.green)
                        }
                        if shown.count > 1, let last = shown.last {
                            Marker("End", systemImage: "flag.checkered", coordinate: last.coordinate)
                                .tint(.red)
                        }
                    }
                    .mapControls { MapScaleView() }
                    .overlay(alignment: .bottomTrailing) { MapButtons(scope: mapScope) }
                    .mapScope(mapScope)
                    .frame(height: 320)
                    .listRowInsets(EdgeInsets())
                }
            }

            Section("Summary") {
                if let first = shown.first, let last = shown.last {
                    LabeledContent("Start", value: first.time.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("End", value: last.time.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("Duration", value: Duration.seconds(last.time.timeIntervalSince(first.time))
                        .formatted(.time(pattern: .hourMinuteSecond)))
                    LabeledContent("Distance", value: Fmt.distance(Geo.length(shown)))
                    LabeledContent("Points", value: "\(shown.count)")
                    let resumes = Set(shown.map(\.segment)).count - 1
                    if resumes > 0 {
                        LabeledContent("Interruptions", value: "\(resumes)")
                    }
                    if let summary = activitySummary {
                        LabeledContent("Activity", value: summary)
                    }
                } else if loaded {
                    Text("No points in this recording.").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }

            if !log.gaps.isEmpty {
                Section {
                    ForEach(Array(log.gaps.enumerated()), id: \.offset) { _, gap in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(gap.from.formatted(date: .omitted, time: .shortened)) – \(gap.to.formatted(date: .omitted, time: .shortened))")
                                .font(.subheadline.weight(.semibold))
                            Text(Interruption.describe(gap, distance: Fmt.distance)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Gaps")
                } footer: {
                    Text("Times Waytrace wasn't running. Exported KML files show each one as a yellow line from the last point before to the first one after.")
                }
            }

            if !log.rests.isEmpty || !log.lost.isEmpty {
                Section {
                    if !log.rests.isEmpty {
                        LabeledContent("GPS rested", value: "\(log.rests.count)× · \(Fmt.duration(log.restedTime)) in all")
                        LabeledContent("Woken by", value: log.wakeCounts.map { "\($0.reason) \($0.count)" }.joined(separator: " · "))
                    }
                    if !log.lost.isEmpty {
                        LabeledContent("No GPS signal", value: "\(log.lost.count)× · \(Fmt.duration(log.lostTime)) in all")
                    }
                    if !log.lateWakes.isEmpty {
                        Text("\(log.lateWakes.count) time(s) only the 5-minute GPS check noticed you'd left: up to 5 minutes of track before \(log.lateWakes.compactMap { $0.to?.formatted(date: .omitted, time: .shortened) }.joined(separator: ", ")) may be missing. If this happens often, report bug.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("Battery saver")
                } footer: {
                    Text("Steps, the motion sensor or the geofence should wake the GPS within seconds of setting off.")
                }
            }

            if let report = log.batteryReport {
                batterySection(report)
            }

            Section {
                Button {
                    showExport = true
                } label: {
                    Label("Export…", systemImage: "square.and.arrow.up")
                }
                .disabled(shown.isEmpty)

                if canFillActivity {
                    Button {
                        recorder.fillActivity(for: session)
                    } label: {
                        Label("Fill in walking / driving labels", systemImage: "figure.walk")
                    }
                }

                Button(action: mapRoads) {
                    Label("Map roads traveled", systemImage: "road.lanes")
                }
                .disabled(shown.count < 2 || roads.isRunning || startingRoads || isActive)
            } footer: {
                if let roadsMessage {
                    Text(roadsMessage).foregroundStyle(.orange)
                } else {
                    Text("Map roads traveled matches the recording to the road network and writes the road surface as KML (Roads tab settings for GPS history apply). Files are also in the Files app under On My iPhone › Waytrace.")
                }
            }

            // The recording in progress gets its photos at STOP.
            if !isActive { photosSection }
        }
        .navigationTitle(session.startDate?.formatted(date: .abbreviated, time: .shortened) ?? session.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showExport) {
            ExportSheet(sessions: [session], title: session.name, baseName: session.name)
        }
        .sheet(isPresented: $showRoadRun) {
            if let job = roads.current { RunView(job: job) }
        }
        .task(id: recorder.libraryRevision) {
            let url = session.url
            let read = await Task.detached(priority: .userInitiated) {
                (TrackStore.shared.loadPoints(from: url), RecordingLog.load(for: url))
            }.value
            points = read.0
            log = read.1
            loaded = true
        }
    }

    private var photosSection: some View {
        let asking = Binding<Bool>(get: { photoCheck != nil }, set: { if !$0 { photoCheck = nil } })
        let about = "Adds photos and videos from this recording that reached your library after it ended to its KML, and backs it up again. The road map stays as it is."
        return Section {
            Button(action: checkPhotos) {
                Label(checkingPhotos ? "Checking…" : "Check for photos again", systemImage: "photo.on.rectangle")
            }
            .disabled(points.isEmpty || checkingPhotos)
            .confirmationDialog(photoCheck?.question ?? "", isPresented: asking, titleVisibility: .visible, presenting: photoCheck) { check in
                Button("Keep") { Task { await savePhotos(check, keepingGone: true) } }
                Button("Remove", role: .destructive) { Task { await savePhotos(check, keepingGone: false) } }
            }
        } footer: {
            Text(photosMessage ?? about)
        }
    }

    /// Battery use while recording, and a chart of the level with the GPS rests shaded.
    @ViewBuilder
    private func batterySection(_ r: BatteryReport) -> some View {
        let pct = { (x: Double) in "\(Int((x * 100).rounded()))%" }
        let rate = { (x: Double) in String(format: "about %.1f%%/h", x * 100) }
        let end = log.battery.last?.time ?? Date()
        Section {
            Chart {
                ForEach(Array((log.rests + log.lost).enumerated()), id: \.offset) { _, rest in
                    RectangleMark(xStart: .value("Rest from", rest.from), xEnd: .value("Rest to", rest.to ?? end))
                        .foregroundStyle(.green.opacity(0.18))
                }
                ForEach(Array(log.battery.enumerated()), id: \.offset) { _, b in
                    LineMark(x: .value("Time", b.time), y: .value("Battery", b.level * 100))
                        .interpolationMethod(.stepEnd)
                        .foregroundStyle(.orange)
                }
            }
            .chartYScale(domain: 0.0...100.0)
            .chartYAxis {
                AxisMarks(values: [0.0, 50.0, 100.0]) { v in
                    AxisGridLine()
                    AxisValueLabel { Text("\(Int(v.as(Double.self) ?? 0))%") }
                }
            }
            .frame(height: 140)
            LabeledContent("Used", value: "\(pct(r.used)) over \(Fmt.duration(r.onBattery))")
            LabeledContent("Level", value: "\(pct(r.first)) at the start, \(pct(r.last)) at the end")
            if let x = r.perHour { LabeledContent("Rate", value: rate(x)) }
            if let a = r.perHourActive, let b = r.perHourResting {
                LabeledContent("With the GPS on", value: rate(a))
                LabeledContent("With the GPS resting", value: rate(b))
            }
            if r.charging >= 60 { LabeledContent("On the charger", value: Fmt.duration(r.charging)) }
            if r.lowPower {
                Text("Low Power Mode was on for at least part of the recording.").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Battery")
        } footer: {
            Text("From the phone's battery level, which counts everything else the phone did too and moves in steps, so short stretches are rough. Time on the charger is left out. Shaded: the GPS was resting, or had no signal and only looked for one now and then (counted as resting in the rates).")
        }
    }

    private var activitySummary: String? {
        let labels = shown.compactMap(\.activity)
        guard !labels.isEmpty else { return nil }
        let counts = Dictionary(grouping: labels, by: { $0 }).mapValues(\.count)
        return counts
            .sorted { $0.value > $1.value }
            .map { "\($0.key) \(Int((Double($0.value) * 100 / Double(labels.count)).rounded()))%" }
            .joined(separator: " · ")
    }

    /// Core Motion only keeps a week of history.
    private var canFillActivity: Bool {
        guard MotionAnnotator.isAvailable,
              let last = shown.last?.time,
              Date().timeIntervalSince(last) < 7 * 24 * 3600,
              !(recorder.isRecording && session.name == recorder.sessionName) else { return false }
        return shown.contains { $0.activity == nil }
    }
}
