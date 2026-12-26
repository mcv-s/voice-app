import Foundation
import TrelisRuntime

/// Trelis' GGUF release decodes individual utterances. Each window starts a new conversation.
final class TrelisRecognizer {
    private let session: OpaquePointer
    private let metal: Bool

    init() throws {
        let decoder = try ModelCatalog.file(.trelis, role: "model")
        let projector = try ModelCatalog.file(.trelis, role: "projector")
        let plan = RuntimeSelection.local(.trelis, work: .live)
        metal = plan.useGPU
        guard let session = IScribrTrelisOpen(decoder.path, projector.path, plan.threads, plan.useGPU) else {
            if plan.useGPU { throw RetryOnCPU() }
            throw CaptionError.message("Could not load the Trelis speech model and audio projector.")
        }
        self.session = session
    }

    deinit { IScribrTrelisClose(session) }

    func transcribe(_ samples: [Float]) throws -> String {
        try Task.checkCancellation()
        guard samples.count >= 400, samples.contains(where: { abs($0) > 0.0003 }) else { return "" }
        var output = [CChar](repeating: 0, count: 16384)
        let size = output.withUnsafeMutableBufferPointer { buffer in
            IScribrTrelisDecode(session, samples, samples.count, buffer.baseAddress, buffer.count) {
                withUnsafeCurrentTask { $0?.isCancelled ?? false }
            }
        }
        try Task.checkCancellation()
        guard size >= 0 else {
            if metal { throw RetryOnCPU() }
            throw CaptionError.message("Trelis could not finish this audio segment. Saved progress was kept.")
        }
        return output.withUnsafeBytes { String(decoding: $0.prefix(Int(size)), as: UTF8.self) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
