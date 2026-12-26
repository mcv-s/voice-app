import BackgroundTasks
import SwiftUI
import UIKit

@main
struct iScribrApp: App {
    @UIApplicationDelegateAdaptor(SharedTranscriptionDelegate.self) private var delegate
    private var store: VoiceStore { delegate.store }
    @AppStorage("appearanceMode") private var appearance = "system"
    @Environment(\.scenePhase) private var scenePhase
    @State private var splash = !AppLayout.isDesktop
    var body: some Scene {
        WindowGroup {
            ContentView().overlay { if splash { ZStack { VoiceTheme.background.ignoresSafeArea(); VStack(spacing: 20) { Image("iScribrMark").resizable().scaledToFit().frame(width: 110, height: 110); Text("iScribr").font(.largeTitle.bold()); ProgressView() } } } }.task { try? await Task.sleep(nanoseconds: 600_000_000); splash = false }.environmentObject(store).preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
                .modifier(PortraitFlip())
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    InferenceCalibration.shared.cancel()
                    store.releaseCorrectionResources()
                    Task { await InferenceCoordinator.shared.restrictTemporarily(); await SenseVoiceNeuralCache.shared.evict() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidChangeNotification)) { _ in
                    InferenceCalibration.shared.interacted()
                }
                .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidChangeNotification)) { _ in
                    InferenceCalibration.shared.interacted()
                }
                .onChange(of: scenePhase) { phase in
                    if phase != .active { InferenceCalibration.shared.cancel(); store.flushRecordingProgress(); store.releaseCorrectionResources() }
                    if phase == .active {
                        store.expireRecentlyDeleted()
                        store.cloudSync.syncNow()
                        store.uploads.refreshCloud()
                        store.models.prepareNeuralEngine(for: UploadPreferences.model)
                        store.uploads.resumeProcessing()
                        Task { await store.uploads.receiveSharedImports() }
                    }
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    while !Task.isCancelled {
                        do { try await Task.sleep(nanoseconds: 60_000_000_000) }
                        catch { return }
                        store.expireRecentlyDeleted()
                    }
                }
                .task {
                    await store.liveActivity.clearOrphans()
                    #if DEBUG
                    await store.runStreamingSmokeTestIfRequested()
                    await store.runModelSmokeTestIfRequested()
                    await store.runNotesFeatureSmokeTestIfRequested()
                    await store.runRecordFixesTestIfRequested()
                    await store.runSpeakerSmokeTestIfRequested()
                    await store.runManagementTestIfRequested()
                    await store.runPreferencesTestIfRequested()
                    await store.runLiveActivityTestIfRequested()
                    await store.runReleaseReadinessTestIfRequested()
                    await store.runUploadFeatureTestIfRequested()
                    await store.runImportWorkflowTestIfRequested()
                    await store.runUploadDeletionTestIfRequested()
                    await store.runBackgroundUploadTestIfRequested()
                    #endif
                }


        }
    }

}

@MainActor
final class SharedTranscriptionDelegate: NSObject, UIApplicationDelegate {
    let store = VoiceStore()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        registerShareTask(identifier: ShareInbox.processingIdentifier)
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundModelDownloads.identifier else { completionHandler(); return }
        BackgroundModelDownloads.shared.handleEvents(completion: completionHandler)
    }

    private func registerShareTask(identifier: String) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] task in
            Task { @MainActor in
                guard let self else { task.setTaskCompleted(success: false); return }
                let work = Task { await self.store.uploads.runSharedBackgroundProcessing(task) }
                task.expirationHandler = { work.cancel() }
                let success = await work.value
                task.expirationHandler = nil
                task.setTaskCompleted(success: success)
            }
        }
    }
}
