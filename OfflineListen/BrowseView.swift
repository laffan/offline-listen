import SwiftUI

/// The Search tab: the Every Noise genre map (`EveryNoiseView`), in a
/// navigation stack of its own so a genre or a discography pushes over it.
///
/// No navigation bar at the root — the map wants every point of height, and
/// the browser's own mode bar says where you are. A pushed screen brings its
/// own bar and back button.
struct SearchView: View {
    var body: some View {
        NavigationStack {
            EveryNoiseView()
                .padding(.top, 4)
                // Never shown at the root, but it's what a pushed screen's
                // back button reads.
                .navigationTitle("Search")
                .navigationBarTitleDisplayMode(.inline)
                #if !os(macOS)
                .toolbar(.hidden, for: .navigationBar)
                #endif
        }
    }
}
