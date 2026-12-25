import Combine
import SwiftUI

@main
struct MayApp: App {
    @StateObject private var store = MayStore()
    @Environment(\.scenePhase) private var scenePhase

    private let refreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(store)
                .tint(MayTheme.accent)
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .active {
                        Task {
                            await store.refreshProvisioningStatus()
                            await store.resumeGoogle()
                            store.pump()
                        }
                    }
                }
                .onReceive(refreshTimer) { _ in
                    guard scenePhase == .active else { return }
                    Task {
                        await store.resumeGoogle()
                    }
                }
        }
    }
}

private struct RootTabView: View {
    @EnvironmentObject private var store: MayStore

    var body: some View {
        ZStack {
            TabView(selection: $store.selectedTab) {
                LibraryView()
                    .tabItem {
                        Label(AppTab.home.title, systemImage: AppTab.home.systemImage)
                    }
                    .tag(AppTab.home)

                AlbumsView()
                    .tabItem {
                        Label(AppTab.albums.title, systemImage: AppTab.albums.systemImage)
                    }
                    .tag(AppTab.albums)

                QueueView()
                    .tabItem {
                        Label(AppTab.queue.title, systemImage: AppTab.queue.systemImage)
                    }
                    .badge(store.pendingJobs.count)
                    .tag(AppTab.queue)

                DriveView()
                    .tabItem {
                        Label(AppTab.drive.title, systemImage: AppTab.drive.systemImage)
                    }
                    .tag(AppTab.drive)
            }

            ToastOverlay(message: store.toastMessage)
        }
        .sheet(isPresented: $store.showClientIDSheet) {
            GoogleClientIDSheet()
        }
    }
}
