import SwiftUI
import UIKit

@main
struct WaytraceApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var recorder = LocationRecorder.shared
    @StateObject private var update = UpdateAsk.shared
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var screen = ScreenChoice.shared

    var body: some Scene {
        WindowGroup {
            TabView(selection: $screen.tab) {
                ContentView()
                    .tabItem { Label("Record", systemImage: "record.circle") }
                    .tag("record")
                RoadsView()
                    .tabItem { Label("Roads", systemImage: "road.lanes") }
                    .tag("roads")
                PhotosView()
                    .tabItem { Label("Photos", systemImage: "photo.on.rectangle") }
                    .tag("photos")
            }
            .environmentObject(recorder)
            .preferredColorScheme(.dark)
            // Control Center's Start and Stop buttons land on the Record tab.
            .onChange(of: recorder.controlRevision) { _, _ in screen.tab = "record" }
            .alert("Rerun your earlier road maps?", isPresented: $update.asking) {
                Button(update.recordings.count == 1 ? "Rerun 1 map" : "Rerun \(update.recordings.count) maps") { update.answer(rerun: true) }
                Button("Not now", role: .cancel) { update.answer(rerun: false) }
            } message: {
                Text(Rerun.question(update.recordings.count, build: AppVersion.current.build))
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                appDelegate.start()
                recorder.appBecameActive()
                Notifier.shared.appCameForward()
                UpdateAsk.shared.check()
                FlightReminders.shared.refresh()
                DailyRoads.shared.kick()
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    private var started = false
    private var unlockWait: UnlockWait?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Control Center, Shortcuts and Siri: Start records at once; Stop asks first.
        RecordingControl.handler = { action in
            let recorder = LocationRecorder.shared
            switch action {
            case .start: recorder.record()
            case .stop: recorder.requestStop()
            }
            recorder.controlUsed()
        }
        // After a restart, iOS may launch the app before the phone is first unlocked.
        if FirstUnlock.happened { start() } else { unlockWait = UnlockWait { [weak self] in self?.start() } }
        return true
    }

    /// Runs once on every launch, including a silent background relaunch that iOS performs for
    /// a significant-location-change event after it has terminated the app. If a recording was
    /// in progress, it picks up exactly where it left off.
    func start() {
        guard !started else { return }
        started = true
        if unlockWait != nil {
            unlockWait = nil
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)       // read the settings again
        }
        SamplingPolicy.registerDefaults()
        LocationRecorder.shared.resumeIfNeeded()
        Notifier.shared.attach()
        Task { await Notifier.shared.scheduleSigningReminder() }
        _ = RoadJobs.shared            // installs the background pacing hook
    }

    /// You closed Waytrace from the app switcher (or iOS is about to).
    func applicationWillTerminate(_ application: UIApplication) {
        LocationRecorder.shared.appWillTerminate()
    }
}
