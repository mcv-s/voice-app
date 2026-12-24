import SwiftUI

struct PrivacyAndLicensesPage: View {
    private let licenses: [(String, String)] = [
        ("Third-party notices", "NOTICE.txt"),
        ("sherpa-onnx", "SHERPA-ONNX-LICENSE.txt"),
        ("ONNX Runtime", "ONNXRUNTIME-LICENSE.txt"),
        ("Moonshine", "MOONSHINE-LICENSE.txt"),
        ("Whisper", "WHISPER-LICENSE.txt"),
        ("llama.cpp", "LLAMA-LICENSE.txt"),
        ("CrispASR", "CrispASR-LICENSE.txt"),
        ("CrispASR third-party notices", "CrispASR-THIRD-PARTY-NOTICES.txt"),
        ("FluidAudio", "FluidAudio.txt"),
        ("Apache model license", "MODEL-APACHE-2.0.txt")
    ]

    var body: some View {
        List {
            Section("Privacy") {
                Text("iScribr processes microphone audio, transcripts, and optional generated notes on your device. It does not send recordings or transcripts to an inference service. Apple Speech, when selected, requires on-device recognition.")
                Text("Model downloads connect to third-party hosting services. Those services receive normal connection information such as your IP address. Downloads do not include your recordings or transcripts.")
                Text("Imported audio and video, decoded audio, queue progress, and transcript edits are stored locally. Deleting an upload keeps its original media for undo. Saving an upload to Recordings makes a separate copy that can sync through iCloud. Opening a direct media link connects to the server you choose, which receives normal connection information.")
                Text("Recordings and transcripts are saved locally and automatically copied to your iCloud Drive → iScribr folder when available, including audio, generated notes and recoverable deleted recordings. Previous transcript revisions are retained in iCloud. Check Settings for sync status before uninstalling. Reinstall with the same Apple Account to restore synced files. Reset erases local data, models and preferences, but keeps iCloud copies. Downloaded models are excluded from backup.")
                Text("Sharing or exporting sends the files you choose to the app or destination you select. iScribr includes no advertising or tracking SDK. Apple may share TestFlight crash reports, usage information, and feedback with the developer under its TestFlight privacy policy.")
                Link("Privacy and support: david.pilcher@outlook.com", destination: URL(string: "mailto:david.pilcher@outlook.com")!)
                Text("Effective December 9, 2026").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Open-source licenses") {
                ForEach(licenses, id: \.1) { title, filename in
                    NavigationLink(title) {
                        ScrollView {
                            Text(licenseText(filename))
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }.desktopReadingWidth(820).appPageTitle(title)
                    }
                }
            }
            Section {
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))")
            }
        }.desktopReadingWidth(820).appPageTitle("Privacy & licenses")
    }

    private func licenseText(_ filename: String) -> String {
        guard let url = Bundle.main.url(forResource: filename, withExtension: nil),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "License unavailable. Contact david.pilcher@outlook.com for a copy."
        }
        return text
    }
}
