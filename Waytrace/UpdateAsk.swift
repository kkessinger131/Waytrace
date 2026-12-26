import Foundation
import Combine

/// The question that appears the first time you open Waytrace after an update: rerun the road
/// maps from before it? (Being re-signed with the same version isn't an update.)
@MainActor
final class UpdateAsk: ObservableObject {
    static let shared = UpdateAsk()

    @Published var asking = false
    private(set) var recordings: [String] = []
    private static let key = "update.lastVersion"

    /// Call whenever the app comes on screen.
    func check() {
        guard !asking, UserDefaults.standard.string(forKey: Self.key) != AppVersion.current.text else { return }
        recordings = DailyRoads.shared.mapped()
        if recordings.isEmpty { seen() } else { asking = true }     // a new install has none
    }

    func answer(rerun: Bool) {
        seen()
        if rerun { DailyRoads.shared.rerun(recordings) }
    }

    private func seen() { UserDefaults.standard.set(AppVersion.current.text, forKey: Self.key) }
}
