import SwiftUI
import MapKit

// No screen has a button in its top right corner: that part of the owner's iPhone doesn't show
// anything. Toolbar buttons are at the top left, and what would be there otherwise is below.

/// A map's own buttons, for its bottom right: MapKit would put them at the top right.
struct MapButtons: View {
    let scope: Namespace.ID
    /// Moves the map to where you are. Without it there's only the compass, once the map is turned.
    var position: Binding<MapCameraPosition>?

    var body: some View {
        VStack(spacing: 8) {
            MapCompass(scope: scope)
            if let position {
                Button {
                    withAnimation { position.wrappedValue = .userLocation(fallback: .automatic) }
                } label: {
                    Image(systemName: position.wrappedValue.followsUserLocation ? "location.fill" : "location")
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.borderless)
                .background(.regularMaterial, in: Circle())
                .accessibilityLabel("Show my location")
            }
        }
        .padding(10)
    }
}

/// The button that finishes a screen, across its bottom.
struct FinishButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).fontWeight(.semibold).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
}
