import Foundation
import CoreLocation
import UIKit

/// Has the phone been unlocked since it started up? Until then iOS keeps an app's files and
/// settings locked, though it may already launch the app (for a location change, say). The
/// settings look empty then, and can stay that way for as long as the app runs, so nothing may
/// read or change them before.
enum FirstUnlock {
    private static let marker = RecordingMarker.folder.appendingPathComponent("unlocked")

    static var happened: Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: marker.path) { return (try? Data(contentsOf: marker)) != nil }
        // Can't be made either while everything is locked.
        return fm.createFile(atPath: marker.path, contents: Data("1".utf8),
                             attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    }
}

/// The file name of the recording that's going, kept in a file besides the settings, so a
/// launch that finds the settings empty still knows there's a recording to pick up.
enum RecordingMarker {
    static let folder: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static let file = folder.appendingPathComponent("recording")

    static var name: String? {
        get {
            guard let s = try? String(contentsOf: file, encoding: .utf8), !s.isEmpty else { return nil }
            return s
        }
        set {
            if let newValue {
                try? Data(newValue.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

/// Launched before the first unlock: keeps the app running (location at cell-tower accuracy,
/// nothing is saved) until the phone is unlocked, then calls `then`.
@MainActor
final class UnlockWait: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var observer: NSObjectProtocol?
    private var then: (@MainActor () -> Void)?

    init(then: @escaping @MainActor () -> Void) {
        self.then = then
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
        manager.startMonitoringSignificantLocationChanges()
        observer = NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    func check() {
        guard let go = then, FirstUnlock.happened else { return }
        then = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        go()                                    // the recorder starts its own updates first
        manager.stopUpdatingLocation()
        manager.delegate = nil
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated { check() }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated { check() }
    }
}
