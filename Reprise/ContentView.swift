import SwiftUI

/// Preview wrapper for Xcode Canvas previews of the Reprise main window.
struct ContentView: View {
    @State private var controller = PlayerSessionController()

    var body: some View {
        PlayerWindowView(controller: controller)
    }
}

#Preview {
    ContentView()
}
