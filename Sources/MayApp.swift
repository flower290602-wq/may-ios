import Combine
import SwiftUI
import UIKit

final class MayAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BackgroundUploadCoordinator.shared.activateAndPruneIfIdle()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundUploadCoordinator.shared.registerBackgroundCompletion(
            identifier: identifier,
            handler: completionHandler
        )
    }
}

@main
struct MayApp: App {
    @UIApplicationDelegateAdaptor(MayAppDelegate.self) private var appDelegate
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
                .onReceive(NotificationCenter.default.publisher(for: .mayBackgroundUploadsDidFinish)) { _ in
                    Task {
                        await store.resumeGoogle()
                        store.pump()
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

    private var tabSelection: Binding<AppTab> {
        Binding(
            get: { store.selectedTab },
            set: { newTab in
                if newTab == .camera {
                    store.openCamera()
                } else {
                    store.selectedTab = newTab
                }
            }
        )
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: tabSelection) {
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

                Color.clear
                    .tabItem {
                        Text("")
                    }
                    .tag(AppTab.camera)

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

            // Center fast-capture camera button sitting right between the 4 tab bar icons.
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                store.openCamera()
            } label: {
                Image(systemName: "camera.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 50, height: 50)
                    .background(
                        LinearGradient(
                            colors: [MayTheme.accent, Color(red: 0 / 255, green: 102 / 255, blue: 230 / 255)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: Circle()
                    )
                    .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2.5))
                    .shadow(color: MayTheme.accent.opacity(0.32), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Chụp ảnh")
            .padding(.bottom, 2)
            .ignoresSafeArea(.keyboard, edges: .bottom)

            ToastOverlay(message: store.toastMessage)
        }
        .sheet(isPresented: $store.showClientIDSheet) {
            GoogleClientIDSheet()
        }
        .fullScreenCover(isPresented: $store.showCamera) {
            TimemarkCameraView()
        }
    }
}
