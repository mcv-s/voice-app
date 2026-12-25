# iScribr

An offline iOS 16.4+ prototype for live captions and recorded notes. Open `iScribr.xcodeproj` and use the `iScribr` scheme. The home-screen name and built app product are iScribr. Git `origin` is `https://github.com/mcv-s/voice-app.git`.

## What it does

- iPhone has four bottom tabs: **Record**, **Recordings**, **Uploads** (plus), **Settings**. Mac has its own native macOS app with a library sidebar and a separate **Settings** window.
- Large live captions and a compact microphone meter. Appearance settings contain a text-size slider with preview, Automatic/Light/Dark green themes, font choices, bold, and italic. The appearance preview is shown first, followed by text size and theme/font controls. Every session saves audio. Stop, Pause/Resume, and Mute are separate controls: pause excludes time/audio; mute keeps time and records silence.
- Conversation and Ambient listening are available on Record and in Settings. Ambient uses gentle input gain for quieter room speech and requests an omnidirectional built-in microphone when supported. Neither mode enables voice processing; distant/noisy speech still needs real-device evaluation.
- A selectable streaming recognizer for recording. Process recording lets you choose another model and transcribe the saved audio while preserving the original transcript.
- Saved recordings open full navigation pages with audio playback, editable transcripts, rename, and optional local titles/summaries.
- Copy is a top-right icon and briefly becomes a checkmark. Every export opens the shared checkbox selector: **TXT**, **Markdown**, **WebVTT**, **SRT**, **JSON with timings**, **M4A**, and **original media**. Choose several formats and export one ZIP or share separate files. Format and ZIP preferences are remembered.
- TXT contains transcript text; Markdown includes the title and summary. Whisper file transcription retains audio-aligned word timestamps and confidence in JSON, and exports readable SRT/WebVTT cues. Older transcripts retain their existing phrase timings; files without timing use one whole-recording cue. Re-transcribe older files with Whisper to generate word timing.

First launch and reset show setup: readable text size with preview, a choice of FastConformer Transducer, Moonshine Tiny, or the full model library, theme and listening choices, optional automatic titles/summaries, followed by a Record walkthrough. Record’s paintbrush opens Appearance; the top-right ellipsis opens the same Transcription settings page available from Settings, within Record’s navigation stack.

Recording controls are Pause/Resume, Mute, then Stop on the right. Recordings support long-press and swipe deletion. Deleted metadata and audio are kept for recovery; shake to confirm undo, or use Undo delete in the list. Reset app has two confirmations and permanently erases recordings, model files and preferences before restarting setup. It is blocked during recording, finalization or a model download.

## Uploads and review

Uploads accepts audio/video from Files (including connected file providers), videos from Photos, direct HTTP(S) download links, opening a media document in iScribr, or drag and drop. The main button opens Files; the square three-dot menu to its right offers alternate sources and queue import. It retains each original unchanged. Supported formats depend on the device’s AVFoundation decoders; documents, protected media, webpages, and streaming-service URLs are not universal downloadable audio sources and receive an actionable error.

When iOS offers iScribr under Open With for an audio or video file, choosing it opens the app. One file opens its transcription page; multiple files enter the upload queue. iScribr copies the media before processing it so the source stays intact.

A single upload or shared file opens a media preview, transcription-model selector, and Transcribe button; multiple shared files open the queue. Whisper Small is the default for file transcription. Its selector recommends FastConformer, Whisper Small, Whisper Large, and Moonshine Tiny. Summary and speaker models are disabled in this selector. Installed speech models can be used immediately; other compatible speech models can be downloaded there. Transcription shows progress, all text generated so far, and a subtle animated continuation, then becomes a review page with audio/video playback, one continuous, always-editable text area with newlines, live aligned-word highlighting, automatic saving, and an arrow to Export. Whisper uses beam search, token/DTW alignment, speech-boundary refinement, and overlapping decode windows. Subtitle cues use natural breaks, at most two 42-character lines and seven seconds; fast reading speeds and uncertain words are flagged during export. Media presentation timestamps are preserved, including delayed audio tracks and gaps. Streaming and other batch models retain phrase/passage timing. Word estimates still need review on difficult audio; these checks do not certify commercial accuracy. Edits preserve phrase boundaries while clearing alignment claims for changed wording. Use Transcribe Again to regenerate an existing upload; its previous text is retained.

The top-left menu chooses the model for future queue additions and pauses after the current file. The upload-source menu adds multiple files directly to a serial queue. Dropped files also enter the queue. Select files to transcribe, batch-export, or delete. Queue state, originals, transcripts, and edits survive app relaunch. Navigation does not interrupt processing. iOS 26+ uses a continued-processing task with system progress; older versions offer limited background completion time. Completed audio windows are saved atomically, and interrupted work resumes from its last saved boundary when the app next runs, reusing decoded audio. Force-quitting stops execution until relaunch. Starting a microphone recording suspends file transcription and resumes the queue afterward.

Export’s remembered **Save to notes** option copies the original and edited transcript into Recordings; **Save without exporting** supports that action alone. Repeated saves update the same note. Swipe left on an upload to delete it. Deleting an active transcription first asks for confirmation, commits removal before cancellation, and rejects late worker results so it stays deleted after relaunch. Deletions, including batches, retain the original media and can be undone from Uploads; recovery survives app relaunch. Copies already saved to Recordings stay available. Multi-file ZIPs use a separate numbered folder for each recording, so identical titles cannot overwrite one another. ZIP uses stored entries, bounded-memory writes, and a 4 GB archive limit; larger selections can be shared as separate files.

The Mac app is a separate **native macOS 14+ Apple silicon target**, built with AppKit and macOS SwiftUI. It opens directly into the library with no setup or splash. Its system sidebar separates Uploads, Queue, and Completed; the adjacent file list supports keyboard selection, multiple selection, search, context menus, and deletion. The detail pane uses native media controls and one always-editable transcript that grows with the page. System light/dark appearance and Mac-specific typography replace the phone theme. iPhone retains its recording features and bottom tabs.

**Settings → Watch Folders** remembers folder access and automatically queues new stable audio/video files. Choose a model and TXT, Markdown, VTT, SRT, or JSON; select several formats separately or as ZIP. Outputs are saved beside the media using its base name (for example, `Interview.mp3` → `Interview.txt`). Existing output files are preserved using numbered names on conflict. Existing media is skipped when first adding a folder unless explicitly included. Files added while the app was quit are picked up on relaunch, and persistent import identities prevent duplicate work. Closing the window keeps monitoring and transcription running; quitting stops execution and preserves completed checkpoints.

Mac shortcuts: **⌘O** imports files, **⇧⌘O** adds files to the queue, **⌘Return** transcribes the selection, **⇧⌘E** exports, and **⌘,** opens the standard tabbed Settings window. Export uses native save/folder panels and the shared format/ZIP chooser. Whisper uses the Mac GPU; speech engines and durable checkpoints are shared with iPhone.

Open `iScribr.xcworkspace` for both targets, or `iScribrMac.xcodeproj` with scheme **iScribrMac** for Mac alone. Run `bash scripts/setup-mac-runtimes.sh` after preparing the shared frameworks, then `bash scripts/install-mac.sh` to build, sign, back up the previous installation, install `/Applications/iScribr.app`, and launch. The native app uses the same bundle identifier and keeps the previous app and its data intact; legacy upload archives are migrated when available in its data container. The iPhone target no longer advertises a Designed for iPhone/iPad Mac build.

Native Mac integration checks: `bash scripts/test-native-mac.sh` (requires the neutral garden fixture and staged Tiny/Small/FastConformer/Moonshine Tiny weights). They exercise native inference, folder monitoring, same-name exports, deduplication, output collision protection, deletion persistence, audio offsets, and word timing against independently generated samples. The controlled timing check currently measures a maximum error of 18 ms and mean error of 11 ms across five isolated words; the repeated-passage chunk-boundary fixture had zero word errors. These are controlled regression results, not a general accuracy guarantee.

Export regression checks: `bash scripts/test-exports.sh`. The isolated Debug QA build (`com.voiceapp.setupqa`) also accepts `--upload-feature-test` with `Documents/streaming-fixture.wav` and staged FastConformer/Whisper Tiny weights. It verifies real audio/video transcription, queue persistence, timed edits, notes retention, invalid-file recovery, and all-format batch ZIP creation, writing `Documents/upload-feature-result.json`.

## Recording Live Activity

A WidgetKit extension shows recording status, elapsed time, pause/mute state and final saved status on the Lock Screen, with compact/expanded Dynamic Island layouts on supported devices. It contains no transcript text. Tapping opens Record via `iscribr://record`; the previous `voiceapp://record` link remains supported. Enable or disable it in Transcription settings; iOS Live Activity permissions are respected and recording remains available when an activity cannot start. Activities are updated on state changes, use a system timer, end after save, and orphaned activities are cleared on relaunch. This works with the existing iOS 16.4 minimum, including the iPhone X Lock Screen.

The extension needs its own provisioning App ID (`com.iscribr.app.RecordingActivity`). If Apple reports the free-team limit of ten new App IDs per seven days, Simulator and unsigned device builds still work, but installation must wait for quota availability or another authorized signing team. The app bundle identifier is `com.iscribr.app`; changing an installed app’s identifier creates a separate app data container.

## Offline models and storage

Settings → Models shows the models you’re using, followed by downloaded models and available downloads. Comparable reference English word error rates sort models within each group, followed by unrated entries. Model actions keep the outline download, grey filled download, and accent checkmark icons. Each download shows its progress and waits its turn in the queue. Titles & summaries has a separate page, and Manage Data includes the speaker detection download. Apple Speech is managed by the operating system.

Recommended setup:

| Purpose | Default choice | Optional model storage |
|---|---|---:|
| Default recommendation | FastConformer Transducer | 136.9 MB |
| Accuracy/speaker alternative | Moonshine Tiny Streaming | 45.4 MB |
| Faster alternative | Moonshine Tiny Streaming | 45.4 MB |
| Larger streaming alternative | Moonshine Medium Streaming | 269.3 MB |
| Live correction | Whisper Base English Q5 | 59.7 MB |
| Titles and summaries | SmolLM2 360M Instruct Q4 | 270.6 MB |

Downloads show retained sizes, support cancellation, verify every file against a pinned SHA-256 or CRC32C, and become installed atomically. Partial files never count as installed. Models are excluded from backups, removable, and released from memory when their job ends. No speech weights are bundled. On iPhone and iPad, setup automatically downloads FastConformer Transducer for live recording. Zipformer Kroko is the initial file transcription choice. The previous optional full-size Whisper Base download is migrated without duplicating it.

Other implemented choices include Zipformer Kroko, FastConformer CTC/transducer, Nemotron streaming, Parakeet EOU 120M, Parakeet CTC 110M, Parakeet TDT v2/v3/Redux, SenseVoice, Qwen3-ASR 0.6B, Whisper Tiny/Base/Small/Medium/Turbo, and Distil-Whisper Small. Batch engines can transcribe uploads or reprocess saved recordings. The catalog includes downloadable speech choices (including removable Zipformer), three local language models, an optional speaker-identification model, and system Apple Speech. No model weights are bundled. Automatic titles and automatic summaries are separate switches in Settings → Beta, both off. The shared selected language model is independent of these switches. Speaker detection is disabled by default and downloads when enabled in Transcription settings. Speaker colors currently require Moonshine and the optional speaker assets.

The current Parakeet EOU conversion requires iOS 17+, so it is unavailable on iPhone X. Other native CPU engines target iOS 16.4, which iPhone X can run. This establishes deployment compatibility, not real-time performance on X. Large models are experimental on older phones; they may not keep up or fit available memory. Vosk, Qwen 1.7B, and every possible historical checkpoint were not integrated. Legacy Moonshine CDN entries that returned 403 were removed in favor of the working streaming models.

**No inference service is used.** Apple Speech is forced to on-device recognition and has no server opt-in. It can fail when the installed language/device does not support offline speech. Initial optional weight downloads require connectivity; thereafter audio, transcription, titles, and summaries stay local.

## Processing order

1. Capture 16-kHz mono audio and feed the chosen streaming recognizer off the UI/audio threads.
2. Save the full recording and live transcript with its phrase timing.
3. Open Process recording and choose a model to run another transcription. The original transcript is preserved.

4. Only after speech processing finishes, generate whichever automatic notes features are enabled: titles and/or summaries. The recording’s options menu can generate either manually without enabling automation. Long transcripts are summarized in bounded chunks. JSON grammar constrains the output format; a source-based check restores omitted explicit schedules and numbers. Summaries can still omit or misinterpret information and remain reviewable alongside the transcript.

Starting another recording cancels outstanding notes AI and unfinished extra batch refinement before allocating the live engines. Pending notes AI can resume after a later recording. Edits/deletion are protected against stale asynchronous results. Optional notes alternatives are Qwen2.5 0.5B Q4 (about 398 MB) and 1.5B Q4 (about 1 GB). Both use the native CPU runtime and the same constrained JSON prompt. The 1.5B option is experimental and may exceed iPhone X performance/memory limits; the 0.5B option also needs real iPhone X evaluation. No better accuracy is guaranteed. Parakeet Unified Streaming 0.6B was retired and its previous download is removed during migration.

Active microphone recording uses the iOS audio background mode, so it can continue while locked. Stopping requests limited background time to finish saving. Optional post-recording model work may need the app foregrounded if iOS suspends it.

All recording audio is retained as CAF independently of recognition throughput and exported as compressed M4A on request. History is checkpointed during capture and interrupted recordings are recovered on launch. Recoverable legacy temporary CAFs are preserved rather than discarded; already deleted audio cannot be reconstructed. There is no fixed one-hour cap. Audio interruptions stop and save capture. Recording can continue while the screen is locked or another app is open, using the iOS audio background mode. If live decoding falls over two seconds behind, it resumes near the latest audio, keeps prior text stable. The full recording is retained even when first-pass recognition skips ahead.

The source directory, Xcode project, shared scheme, and built app use `iScribr`. The existing `VoiceApp` recording-storage path, `voiceapp` URL alias, and isolated QA bundle identifiers are retained for compatibility. The `VOICE_APP_BUNDLE_ID` build setting remains available for existing build overrides.

## TestFlight release preparation

See [build.md](build.md) for the current iPhone and iPad release, TestFlight fields, build numbering, and verification. Run `bash scripts/archive-testflight.sh` to install the reviewed native-runtime privacy manifests, create a signed Release archive, validate it locally, and export an App Store Connect IPA. Upload and review are handled in App Store Connect. Apple signing requires the configured team's authorized Xcode account.

For an already exported build, run `python3 scripts/validate-testflight.py build/testflight/export/iScribr.ipa`. Run outside a restrictive sandbox so macOS can access its certificate trust store. The check verifies signatures, App Store provisioning, app/extension version consistency, required privacy declarations, permissions, bundled licenses, and exclusion of test launch arguments and model fixtures. This is local validation; Apple upload processing and Beta App Review remain separate checks.

Paste-ready copies of the TestFlight fields and the privacy and support pages are in `Release/`. Confirm the public HTTPS URLs and review contact in App Store Connect before external beta review.

## Fresh checkout

This workspace already contains the ignored native frameworks. To reproduce them:

```sh
./scripts/setup-sherpa.sh
./scripts/setup-whisper.sh
./scripts/setup-moonshine.sh
./scripts/setup-llama.sh
./scripts/setup-crispasr.sh
open iScribr.xcodeproj
```

Xcode 16+ is needed for the project format. `setup-llama.sh` installs pinned build tools only under `build/tools`, then builds CPU device/Simulator slices from pinned llama.cpp source. Downloads, build products, and model test caches stay under ignored `build/`. They are not part of the app bundle.

Runtime isolation matters: Moonshine embeds ONNX Runtime 1.23 while sherpa uses 1.28. Moonshine is wrapped in a dynamic framework exporting only its speech C API to prevent ABI collisions. llama.cpp similarly exports only its C API; its C++ implementation and ggml headers stay separate from Whisper through `NotesLLM.mm` and a small C-only bridge.

- sherpa-onnx 2.0.1 / ONNX Runtime 1.28.2
- Moonshine Swift binary 0.1.6, isolated native C API
- whisper.cpp 1.9.2
- llama.cpp b12387, CPU native runtime

Simulator builds need no Apple Developer App ID registration. The project uses bundle identifier `com.iscribr.app` and the configured development team for device signing. Physical installation requires the device to be reachable; launching may additionally require unlocking it.

For iPhone Simulator recording tests, select the attached microphone as Device Hub/Simulator input. The native Mac app is focused on imported files and watched folders.

## Validation

Integration checks decode a known 16-kHz recording, exercise repeated sessions, two turns separated by silence, final flushing, and silence. All implemented downloadable speech engines were decoded in Simulator; this is functional coverage, not an accuracy benchmark. Apple Speech remains dependent on installed system language support.

Physical iPhone 11 checks for Moonshine Small and Tiny passed the two-turn/silence/flush checks. On the 6.625-second clean sample, Small took about 3.4 seconds total decoding and Tiny about 0.7 seconds. These are throughput measurements, not word-to-screen latency or sustained thermal/battery measurements.

The paced live correction test uses the production consume/apply/Whisper queue. It confirmed correction **before Stop**, two corrected paragraphs, stable IDs, and preserved original text. Notes tests exercise real local model generation, important scheduled/numeric facts, legacy JSON decoding, metadata persistence, valid VTT text, Markdown generation, and playable AAC/M4A export. Final UI review includes bottom tabs, model grouping, transcript navigation, top-right copy/checkmark and export controls.

Current automated speech fixtures use a neutral synthesized passage about a community garden meeting, replacing the earlier literary excerpt. Historical throughput measurements above refer to the previous sample.

Debug-only launch arguments:

- `--streaming-smoke-test` for original streaming/audio-conversion checks.
- `--model-test moonshineSmall,parakeetEOU` for selected engines; `--download-models` optionally installs missing weights.

- `--notes-feature-test` for local titles/summaries and exports.
- `--record-fixes-test` for continuous audio during decoding stalls, pause/mute/ambient, real model downloads and selection while busy, and Whisper recovery of skipped speech.
- `--speaker-test` for native speaker labels from two distinct voice fixtures.
- `--live-activity-test --microphone-fixture` in the isolated QA app checks real ActivityKit start/pause/mute/resume/end and saved audio. Fixture-only tests do not request microphone access. `--live-activity-preview --microphone-fixture` leaves a recording running for widget visual review.
- `--preferences-test` in the isolated QA build verifies off-by-default processing, separate title-only/summary-only persistence, and real Qwen 0.5B generation.
- `--management-test` in the isolated `com.voiceapp.setupqa` Debug build tests model removal/last-model protection, audio-preserving delete/undo, and reset without automatic downloads.
- `--microphone-fixture` feeds test audio at microphone speed through the real Record controls without host microphone hardware.

These read `Documents/streaming-fixture.wav` and write JSON reports in Documents without recording the microphone. Release builds omit the test harnesses. `scripts/cache-models.py <model IDs>` is an optional developer cache helper. `scripts/update-model-catalog.py` refreshes pinned manifests.

No recognizer guarantees zero missed or incorrect words. Real conversational recordings, soft speech, accents, background noise, and prolonged physical-device sessions still need evaluation before relying on this prototype for accessibility.

## Sources and licenses

See `iScribr/Licenses`, model-source links in the app, and the pinned `ModelCatalog.json`. Runtime sources: https://github.com/k2-fsa/sherpa-onnx, https://github.com/moonshine-ai/moonshine, https://github.com/ggml-org/whisper.cpp, https://github.com/ggml-org/llama.cpp. The small Parakeet CTC conversion is from VocaHQ; SmolLM2 quantized weights are from Bartowski/HuggingFaceTB. Export/demo test artifacts are not user recordings.


### iCloud backup and recovery

Saved audio, transcripts (including original text and timed cues), generated titles/summaries, deleted recordings, and recovered audio fragments automatically sync through the `iCloud.com.iscribr.app` iCloud Documents container, visible as **Files → iCloud Drive → iScribr**. Local files remain available offline. Settings shows transfer status and offers **Sync now**. Audio uploads only once its recording closes; wait for **Synced with iCloud** before uninstalling. Restoring uses the same Apple Account with iCloud Drive enabled. Downloaded models are excluded and can be downloaded again; device preferences remain local.

The folder contains `Recordings/` (original CAF audio), `Transcripts/` (readable Markdown with titles, summaries and original text), `History/` (lossless JSON revisions including timestamps/cues and deleted state), and `RecoveredAudioFragments/`. Markdown files are readable copies generated by the app; editing them in Files does not edit the in-app transcript.

The cloud library uses immutable per-record revisions, merges by modification time with a stable revision tie-breaker, and retains previous revisions and audio. Deleting moves a recording to recoverable trash across devices; reset removes local data/models/preferences but never erases iCloud, so synced recordings restore automatically. Local edits during a sync are retained. iCloud unavailability or quota/transfer errors leave local saves intact and retry on foreground, metadata updates, every 30 seconds while running, or manually. Sync is implemented with `NSMetadataQuery`, `NSFileCoordinator`, and explicit ubiquitous downloads following [Apple's iCloud document guidance](https://developer.apple.com/documentation/uikit/synchronizing-documents-in-the-icloud-environment).

Before distributing a device build, enable **iCloud → iCloud Documents** for `com.iscribr.app` in the Apple Developer team, assign container `iCloud.com.iscribr.app`, and regenerate provisioning profiles (the app target already includes the entitlements). Verify with two signed devices on one Apple Account: record and edit offline, reconnect and wait for sync, check the other device, delete/undo there, then uninstall/reinstall and verify audio, transcripts, notes and deleted items restore. Also test iCloud disabled, account switching, insufficient iCloud storage, and interrupted transfers. Run `bash scripts/test-icloud-sync.sh` for local file-coordination tests of recovery, delete/undo, stale-device merging, repeated sync, active audio exclusion, recovered fragments, corrupt metadata and durable pending state. Simulator/local fixture tests do not establish that Apple's server has received a file.

## Diagnosing missing live speech

Open Settings → Performance Monitor on iPhone or iPad. Turn on **Show live performance bar** to keep a compact reading visible during scrolling and capture. Tap it to open the full report. Copy performance report includes the app build, iOS version, processor configuration, CPU, memory, display callback rate, thermal and power state, microphone type, level, startup, queue depth, decoder throughput, skipped seconds and recovery status. It excludes recordings, words, filenames and user-assigned microphone names. Sampling runs only while a monitor is visible in the foreground. Turn off the bar after testing to conserve power.

CPU uses 100% per core. Display FPS measures display link callbacks and may vary with refresh rate. Configured identifies the requested inference path. iOS can split Core ML work across devices. No per-processor utilization is inferred from availability. The decoder ratio measures the cost of calls to the recognizer, excluding waits for microphone input, so asynchronous engines may show high ratios. Watch the queue and skipped seconds alongside that number.

- Caption audio uses 100 ms slices and a 12-second queue. Capture still writes every accepted frame independently. A prolonged stall can still cause a live gap.
- At 500 ms backlog the app cancels optional correction work. It waits for ten consecutive slices with at most 100 ms queued before resuming. A native call already executing can take time to return.
- File calibration waits for foreground inactivity. Interaction cancels a running calibration and recording has priority.
- After a successful save and keep decision, the app tries the recording model on the marked gaps in the saved audio. Only successful replacements change. Original text remains available. Deletion, edits or a new recording take precedence. If gaps remain, use Process recording for a full pass. Earlier recordings without gap metadata require that manual action.
- For a reproducible comparison, use the same phone, listening mode, model and speech. Measure 60 seconds of live captions with and without refinement, then scroll the recording list. Save the report after each run. Compare the playback with the missing phrase to distinguish microphone problems from recognition backlog.
