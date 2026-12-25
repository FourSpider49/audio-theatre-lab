# Audio-Theatre source review plan

- First, reproduce a single MP3 import from On My iPad and iCloud Drive. Separate picker errors, provider copy failures, and AVAudioFile open failures.
- For a VLC-style library, keep Files entries distinct from copied imports; persist exclusions on unlist, and require confirmation for deleting originals.
- Add a foreground rescan only after defining stable identity, merge-time deduplication, and pruning rules for incomplete scans.
- Packaging follow-up: the existing workflow consumes My App.zip, not appsrc. No workflow or build was run for this review.
