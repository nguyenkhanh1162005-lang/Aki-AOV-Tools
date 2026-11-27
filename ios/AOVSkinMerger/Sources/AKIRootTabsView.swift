import Combine
import SwiftUI

@MainActor
final class AKIAppState: ObservableObject {
    @Published var pendingMergeImports: [URL] = []
}

struct AKIRootTabsView: View {
    @StateObject private var appState = AKIAppState()
    @State private var selection = 1

    var body: some View {
        TabView(selection: $selection) {
            AKIFileWorkspaceView()
                .tabItem { Label("Thư mục", systemImage: "folder") }
                .tag(0)
            ContentView()
                .environmentObject(appState)
                .tabItem { Label("Gộp MOD", systemImage: "arrow.triangle.merge") }
                .tag(1)
            AKIMODLibraryView { urls in
                appState.pendingMergeImports = urls
                selection = 1
            }
            .tabItem { Label("Thư viện", systemImage: "shippingbox") }
            .tag(2)
            AKIOverwriteView()
                .tabItem { Label("Ghi đè", systemImage: "square.stack.3d.up") }
                .tag(3)
            AKIPatchView()
                .tabItem { Label("Patch", systemImage: "wrench.and.screwdriver") }
                .tag(4)
        }
        .tint(Color(red: 0.68, green: 0.48, blue: 1.0))
        .preferredColorScheme(.dark)
    }
}