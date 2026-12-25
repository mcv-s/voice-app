import BackgroundTasks

enum ShareProcessingRequest {
    static func submit() async throws {
        try await submit(BGProcessingTaskRequest(identifier: ShareInbox.processingIdentifier))
    }

    static func submit(_ request: BGTaskRequest) async throws {
        // Xcode 26 only knows the synchronous submit(_:) API.
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            try await BGTaskScheduler.shared.submitTaskRequest(request)
            return
        }
        #endif
        try await Task.detached(priority: .userInitiated) {
            try BGTaskScheduler.shared.submit(request)
        }.value
    }
}
