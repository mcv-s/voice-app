# Transcription reliability and adaptive inference

## Local save contract

The queue writes its starting and completed archives through `ArchiveCommit`. It encodes a snapshot off the main actor, checks cancellation and revision on return, and renames a sibling staging file. An unrelated edit causes a fresh snapshot. A deleted or paused job loses permission to commit. A failed final write keeps the source, normalized audio and committed windows. Retrying with the same model reuses the completed checkpoint. Selecting a new pass explicitly discards the old work.

For new jobs, each segment write precedes an atomic update of a small versioned index. The index records the last sequence, current and previous sample boundaries and a token for the newest segment. An unpublished tail is ignored. A missing or truncated final segment falls back to the verified prefix. An interior gap stops recovery. Each new window records its audio boundary, cues, detected language and an input revision based on the source size, modification time and model receipt. This detects ordinary changes to app-owned media. A replacement with identical size and modification time can evade that metadata check. Readers accept previous single-file and segmented checkpoints. The final queue archive remains compatible with the previous schema. Keep the indexed reader installed until indexed jobs finish. An unreadable queue or library prevents replacement on Quit or an unrelated edit.

Live recording runs the input loop, timeline and recovery scheduling on a dedicated actor. It stores the last written frame count and checks the closed CAF length against the frames written. It saves a base record first, then updates a page every two seconds, rolling over after 30 writes. Pause, backgrounding and Stop request a flush. A late writer error leaves local recovery data and suppresses automatic notes and retention actions. Reprocessing uses a separate checkpoint keyed by recording, model, text and timed cues. The original stays visible until the replacement commits.

The library remains authoritative. Completed items queue a local iCloud index write after saving. A newer snapshot supersedes a pending one, and reset cancels it. Startup reconciles the library. Routine editor saves use revision-checked asynchronous commits. A newer edit, deletion or reset invalidates an older upload payload while it is encoding. Explicit editor flushes on focus loss, deletions, undo, some queue mutations and full reconciliation still use synchronous writes. Initial archive loading remains synchronous. Saving an upload to Recordings now verifies the staged copy and the library commit before marking the upload as linked.

## Execution and presentation

The selected model, decoding rules and subtitle alignment stay in place. The app routes CPU budgets and accelerator requests through a shared policy. Apple Speech and Moonshine retain runtime-managed placement. Core ML chooses actual operation placement within the permitted compute units. Sherpa uses CPU unless a build explicitly defines `ISCRIBR_ORT_COREML` after its linked provider has been verified. Whisper keeps beam search and DTW with Flash Attention disabled. The notes bridge checks for GPU offload support before requesting it.

Automatic file selection starts with the existing configuration under normal conditions. After a queue job finishes, eligible installed runtimes can compare alternatives during idle foreground use. A short locally synthesized phrase is used for one warm-up and three timed passes per candidate. A cold pass more than 10% slower than the baseline disqualifies the candidate. The warm median must improve by at least 10% with identical text and speaker assignments, comparable word coverage and boundaries within 100 ms. The check is a screening test. It does not establish performance on long recordings. The cache holds up to 64 profiles keyed by software, hardware, runtime and artifact. It contains aggregate timings and no user content. A lock or pressure event can force a CPU retry at a committed boundary. Batch work waits at critical heat and checks pressure at window boundaries. New selections use a 15-second recovery interval after pressure. Removing an artifact invalidates its profiles. A fresh hardware snapshot is taken when selecting the next session.

Live partials share a 75 ms publication interval. File preview drafts are replaceable, persisted cues append in order and list progress normally refreshes four times per second. Each file job has at most one scheduled UI delivery, carrying all outstanding commits and the most recent draft. Both scroll views let the reader scroll back. Editing retains the existing debounce and only clears its dirty flag after a successful save.

## Validation

Run in isolated QA containers with local fixtures. Keep production iCloud accounts and watched folders out of these runs.

| Command or launch argument | Check |
| --- | --- |
| `bash scripts/test-adaptive.sh` | Failed writes, retry, stale operations, live pages, previews, CPU budgets and calibration |
| `bash scripts/test-exports.sh` | Timed captions, transcript editing, ZIP and file checkpoint recovery |
| `bash scripts/test-icloud-sync.sh` | Local cloud fixtures, tombstones, restore and history handling on macOS |
| `bash scripts/test-native-mac.sh` | QA app, native recognizers, watched folders, persistence and word alignment |
| `--legacy-inference` or `--observe-inference` | Use baseline settings or log eligible alternatives while running the baseline |
| `--trace-transcription` | Log preparation, decode and archive elapsed times, warm state, requested device, thread count, thermal state and CPU retry |
| `--single-file-checkpoints` | Use the legacy format for new file jobs. Existing journals retain their format |
| `--model-test whisperTiny --calibrate-files` | Run the debug iOS model harness with the staged streaming fixture and record warm timings |
| `--fail-final-save-once` | In Debug, fail the first final replacement per writer. Retry in the same launch or relaunch without this flag |
| `--fail-audio-close` | In Debug, report an audio close failure and verify recovery after relaunch |
| `--fail-accelerator` | In Debug, fail the requested Metal file decode and verify one CPU retry |

In a clean QA container, run `bash scripts/test-native-mac.sh --fail-final-save-once` to check that the watch folder receives nothing before a durable save and that retry produces one set of outputs. On iOS, combine `--upload-feature-test` with `--fail-final-save-once` in the setup QA app. Use `--recording-lifecycle-test --microphone-fixture` with either `--fail-final-save-once` or `--fail-audio-close` to check recovery-only status. Remove failure flags before testing recovery on the next launch.

After building the isolated Mac QA app, stage all three Moonshine model fixtures plus FastConformer and run `bash scripts/test-moonshine-shared-ort.sh <moonshine-repository> <matching-ORT-include-directory>`. This builds the v0.1.6 speech library in a temporary directory, omits the bundled ORT archive, checks symbol ownership, relinks a copy of the QA app and compares two rounds of alternating speech engines. Keep the isolated framework until native link maps, both platforms, two-speaker audio, silence, end flushing, peak memory and timing have passed. No runtime change is required in the model downloads.

Before release, run the same fixtures on an older supported iPhone, a recent iPhone, an M-series iPad and base and higher-core Macs. Include 5, 60 and 120 minute files, long live capture, lock, background expiry, low power, interruption, low storage, deletion during finalization, undo and editing another transcript. Record p95 visible latency, skipped frames, peak memory, energy, save time and actual GPU or Neural Engine placement with Instruments. Check that reprocessing never overwrites newer edits, that local success precedes watched exports, and that save retries do not repeat recognition.
