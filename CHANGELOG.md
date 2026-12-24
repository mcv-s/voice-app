# Changelog

## Unreleased

### iPhone setup

- Download FastConformer Transducer automatically for live recording during initial setup. The final screen shows download progress and offers a retry if needed.
- Show “What’s New” after an update. Completing first-time setup or opening directly into a shared file skips the current release notes.

### iPhone recording

- Save the active recording’s transcript to a dedicated local recovery file off the main thread. After Stop, close the audio and save the finished recording to the library for iCloud backup. Relaunch recovers staged audio and the last saved captions after an interruption.
- Send new and revised caption lines to the recording screen, and update the microphone meter independently. Copy includes the most recent captions. Parakeet releases completed-turn tokens, and Moonshine can release old stream audio after a quiet break on long recordings with speaker detection off.
- Reuse the disk writer’s audio buffer and limit the audio waiting to be written. If storage stalls long enough to fill the queue, stop recording, show an error, and keep the audio already accepted for writing.
- Avoid creating iCloud revisions for periodic live checkpoints. Sync reuses previously read immutable revisions and rebuilds its index when revisions disappear or the iCloud account changes.
