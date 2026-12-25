# Five iPad checks (not run)

1. Import a known-good local MP3; play it offline and again after relaunch.
2. Pick two downloaded iCloud MP3s plus a matching LRC; verify both tracks arrive with the correct lyrics. Cancel another pick without an alert.
3. Try a provider read error and a corrupt MP3 alongside a good track; distinguish picker errors from copy/decode failures and verify the good track still plays.
4. Reimport the same MP3 and record duplicate behavior. For future Files indexing, add and rename a disposable track while backgrounded, then foreground twice and expect no stale or duplicate rows.
5. Remove a disposable copied track and confirm its original survives. When indexed unlisting exists, verify the Files original survives and the row stays unlisted after relaunch.
