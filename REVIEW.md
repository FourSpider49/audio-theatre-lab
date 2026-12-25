# Static review of extracted Swift

## Pass 1: picker, copy, playback
- Medium: ContentView discarded picker failures. It now shows non-cancellation errors and still passes all music URLs.
- Medium: MusicLibrary copied security-scoped provider URLs without coordination. It now coordinates the audio copy before opening the local copy with AVAudioFile. This is a plausible provider issue, not proof of the reported MP3 failure.
- Medium: Copy and AVAudioFile opening failures still collapse to a count; separate the two if the device test fails. AVAudioFile opening is not an end-to-end playback test.

## Pass 2: library and lifecycle
- Medium: The extracted app copies tracks to Application Support, not a VLC-style Documents index. There is no foreground rescan in this baseline. Remove deletes the app's saved copy and sidecars; don't reuse that behavior for indexed originals.
- Medium: Imports use UUIDs, so repeated selection can create duplicate rows. Define identity before adding deduplication.
- The existing workflow assembles from the ZIP and has separate patches; these appsrc edits neither change that ZIP nor run CI.
