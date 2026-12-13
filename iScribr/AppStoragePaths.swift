import Foundation

enum AppStoragePaths {
    static let directory: URL = {
        #if os(macOS) && DEBUG
        if Bundle.main.bundleIdentifier == "com.iscribr.macqa", let path = ProcessInfo.processInfo.environment["ISCRIBR_QA_DIRECTORY"] { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("VoiceApp", isDirectory: true)
    }()
}
