# iScribr project instructions

## Preserve the existing app

- Keep the app's existing layout, behavior, system UI, buttons, and visual language largely the same unless the user asks for a specific improvement.
- Make the smallest change that fulfills the request. A request to adjust spacing, descriptions, or navigation does not authorize redesigning unrelated controls.
- Prefer standard SwiftUI/UIKit controls and platform navigation. Preserve system toolbars, menus, back buttons, and sidebar behavior. Do not replace them with custom headers or branded navigation unless requested.
- Treat follow-up corrections as constraints on the current task; preserve earlier requirements.
- Use objective, functional interface copy. Avoid personifying files or the app, such as “Give your files a voice.”

## Model controls — exact visual states

- Never change anything on the Models page unless the user explicitly asks for that change.

- Not downloaded: SF Symbol `arrow.down.circle` (outline download icon).
- Downloaded and not selected: SF Symbol `arrow.down.circle.fill`, in system secondary/grey. Keep the download symbol; do not substitute an empty circle, a checkmark, or a text button for this state.
- Selected and downloaded: SF Symbol `checkmark.circle.fill`, using the app accent color.
- While downloading: use the standard progress indicator.
- Use one shared icon implementation across the default model library, the upload transcription selector, and setup choices so these states remain consistent.
- Preserve icon-based download/use controls in model lists. On a model detail page, pair the icon with the full-row Download Model or Use model button.
- Put the rounded model download size beneath the action control. Show no decimal places.
- Keep model descriptions short: one or two displayed lines. Do not add long per-model explanatory paragraphs.

## Recommendation sets and defaults

- The Models page always groups transcription models by Using, Downloaded, and Not downloaded. Default to sorting by Speed and apply the selected Speed or Accuracy sort within each group. Default to Simple ratings with accuracy as 100% minus word error rate and ordinal speed rank among iScribr models with comparable published first-token results. Detailed ratings display word error rate and the published first-token latency. Place model descriptions on the detail page. Keep Titles & summaries on its own page and speaker detection in its beta setting and storage management.
- iPhone setup recommends FastConformer Transducer and Moonshine Tiny.
- The upload transcription selector uses the same speech model library, grouping, and sorting as the Models page. Its Using group reflects the upload selection.
- Zipformer Kroko is the initial default for file transcription. Selecting a model for an upload also updates the persistent upload preference. Preserve an explicit later user model choice.
- Do not conflate file-transcription selection with live-recording or live-correction settings.

## Platform and upload behavior

- Mac is focused on file transcription. Use the native macOS target, standard library/sidebar navigation, and a separate system Settings window with Command–Comma. Do not expose Record or Recordings as Mac navigation destinations.
- Keep the iPhone's existing recording features and bottom-tab navigation.
- The main upload button opens Files. Its adjacent square three-dot menu, to the right, contains alternate sources such as direct links and Photos/videos.
- One imported/shared file opens its single-file page; multiple files enter the queue and show the upload list.
- Keep swipe-left deletion and undo. Do not discard original media when implementing deletion or queue recovery.
- Deleting a currently transcribing upload requires a clear stop-and-delete confirmation. Persist its removal before awaiting cancellation, invalidate late worker callbacks, and stop that file's processing. It must stay deleted across navigation and relaunch; undo must be explicit.
- Non-text controls must not summon the software keyboard. Text fields, search, and editable transcripts must retain normal keyboard behavior; fix focus handling consistently rather than patching individual buttons.
- Review transcripts are one continuous, always-editable text area with newlines and automatic saving. Do not add an Edit mode, per-caption fields, timestamp cards, or a separate control for each phrase. Retain playback highlighting and timing metadata without rebuilding or laying out the whole transcript on playback ticks.
- The transcript expands to its full content height as part of the page. The page owns scrolling; never place the transcript in a fixed-height or independently scrollable box. Keep the typing caret visible through the page scroll view.
- During transcription, show all generated text with a subtle animated blurred/shimmering continuation below it. Follow new output while the user is at the bottom, and let them scroll back to read earlier text.

## Background transcription and recovery

- Keep inference off the UI/audio threads and independent of navigation.
- Use supported continued background processing where available, with real progress reporting. A Live Activity alone is not execution time.
- Persist completed transcription segments atomically and resume near the last committed audio boundary after interruption or relaunch. Do not restart an interrupted file from the beginning.
- Retain original media and reusable decoded audio while work is unfinished. Set file protection appropriately for processing after the device locks.
- Verify actual behavior on a device or isolated QA app before claiming share launching, locked-screen execution, or relaunch recovery works.

## Native macOS app

- The user explicitly requested a Mac redesign. Use AppKit/macOS SwiftUI controls, system toolbars and menus, native open/save panels, normal keyboard navigation, and a native Settings scene. Do not fall back to the iPhone/iPad compatibility wrapper as the Mac deliverable.
- No setup, welcome, or splash screen on Mac. Open directly into the library.
- Keep the iPhone interface and its setup unchanged when improving Mac UI.
- Watch Folders belongs in Settings. Remember folder access with security-scoped bookmarks, wait for stable completed file copies, deduplicate across relaunch, and export beside the original using its base name and selected extension(s).
- Preserve existing outputs when names collide. A watched folder must not ingest its own exports or re-import a deleted job unless its source changes or the user explicitly retries.
- Keep inference and folder scanning off the UI thread, retain durable checkpoints, and use native Mac GPU support where available.

## Subtitle accuracy

- Whisper file transcription must retain real word-level audio alignment, confidence, and subtitle cue boundaries. Preserve media presentation timestamps, including delayed audio tracks and gaps; never compress away timeline offsets.
- Decode across chunk boundaries with overlap/context. Do not manufacture word timestamps by dividing sentence duration or character counts evenly.
- Subtitle cues should use natural breaks, at most two lines of 42 characters and seven seconds, and preserve exact spoken text. Flag fast reading speeds for review instead of moving captions late or dropping words.
- Highlight the actual aligned word during playback. Edits preserve phrase boundaries but must not falsely label newly typed words as audio-aligned.
- Keep legacy transcripts readable and offer re-transcription with previous text preserved. Test timing against independently known audio boundaries and report measured limits; do not promise guaranteed commercial accuracy for arbitrary recordings.
