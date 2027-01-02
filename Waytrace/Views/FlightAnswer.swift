import SwiftUI

/// Which tab is showing, so a screen can send you to another one.
@MainActor
final class ScreenChoice: ObservableObject {
    static let shared = ScreenChoice()
    @Published var tab = "record"
}

/// The Record tab's notice: a flight in a recording that only you can name. It's there only
/// while there's something to answer.
struct FlightNotice: View {
    let title: String
    let detail: String

    nonisolated static func day(_ d: Date) -> String { d.formatted(.dateTime.month(.abbreviated).day()) }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "airplane.circle.fill")
                .font(.title2)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Opened from the notice: tap the flight you took and its path is saved.
struct FlightAnswerView: View {
    @ObservedObject private var unsaved = FlightReminders.shared
    @ObservedObject private var jobs = RoadJobs.shared
    @Environment(\.dismiss) private var dismiss
    /// The one being saved (a choice's command line), and what to say if that didn't work.
    @State private var saving: [String]?
    @State private var problem: String?

    private var flights: [UnsavedFlight] { unsaved.flights.toAnswer }

    var body: some View {
        NavigationStack {
            List {
                ForEach(flights) { f in
                    Section {
                        ForEach(f.choices, id: \.self) { c in choice(c) }
                        if f.canLookUp && jobs.hasFlightKey {
                            Button("Look it up again") { problem = unsaved.lookUp(f) }.disabled(jobs.isRunning)
                        }
                        Button("Enter a flight number…") { enterNumber(f) }
                        Button("I don't need this one", role: .destructive) { unsaved.dismiss(f) }
                    } header: {
                        Text("\(f.route), \(FlightNotice.day(f.left))")
                    } footer: {
                        Text("\(f.why) FlightAware has it until about \(f.until.formatted(date: .abbreviated, time: .shortened)).")
                    }
                }
                if let problem {
                    Section { Text(problem).foregroundStyle(.orange) }
                } else if jobs.isRunning && saving == nil {
                    Section { Text("Another run is going right now. You can choose when it's done.").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Which flight?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } } }
            .onChange(of: flights.isEmpty) { _, none in if none { dismiss() } }
        }
    }

    private func choice(_ c: UnsavedFlight.Choice) -> some View {
        Button { save(c) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.ident).fontWeight(.semibold)
                    Text("\(c.origin) to \(c.dest), \(c.times)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if saving == c.argv { ProgressView() }
            }
            .contentShape(Rectangle())
        }
        .disabled(jobs.isRunning)
    }

    private func save(_ c: UnsavedFlight.Choice) {
        problem = nil
        saving = c.argv
        let job = jobs.run(c.argv, label: "Flight \(c.ident)") { job in
            saving = nil
            if job.status != .done { problem = "Couldn't save \(c.ident): \(job.errorLine ?? job.statusWords)" }
            DailyRoads.shared.kick()
        }
        if job == nil { saving = nil }
    }

    /// The Roads tab's Flight form, for that day.
    private func enterNumber(_ f: UnsavedFlight) {
        let forms = RoadFormStore.shared
        var form = FlightForm()
        form.day = f.left
        forms.flight = form
        forms.mode = .flight
        dismiss()
        ScreenChoice.shared.tab = "roads"
    }
}
