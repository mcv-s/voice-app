import BackgroundTasks

enum ShareProcessingRequest {
    static func submit() async throws {
        try await submit(BGProcessingTaskRequest(identifier: ShareInbox.processingIdentifier))
    }

    private static func submit(_ request: BGTaskRequest) async throws {
        if #available(iOS 27.0, *) {
            try await BGTaskScheduler.shared.submitTaskRequest(request)
        } else {
            try await Task.detached(priority: .userInitiated) {
                try BGTaskScheduler.shared.submit(request)
            }.value
        }
    }
}
