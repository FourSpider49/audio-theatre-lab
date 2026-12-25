# Risk plan

- High: Removing an indexed track can delete the original Files document; separate unlist from delete.
- Medium: One unreadable entry discards the scan; preserve confirmed additions and avoid pruning on incomplete scans.
- Medium: Foreground scans and picker imports can interleave at awaits; reconcile IDs at merge.
- Medium: Paths are track IDs; rename/move can lose library association. Test persistence and consider stable IDs.
- Medium: Textual patches replace the first match; require exactly one match before writing.
- Low: Long batch error alerts are hard to read; summarize and expose details separately.
