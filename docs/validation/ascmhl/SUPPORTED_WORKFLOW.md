# Supported ASC handoff workflow

BitMatch supports exactly one professional handoff workflow. Anything outside
it is refused or reported, never silently claimed.

## Supported

1. BitMatch copies a card to local backups and verifies every file with
   SHA-256. Local-copy verification is reported on the completion screen, in
   history, and in transfer exports, independently of anything below.
2. For each fully verified destination, BitMatch writes an **initial ASC MHL
   2.0 inventory** (`ascmhl/` with a C4-protected chain). Generation details,
   limits, and the recorded official-reference validation live in
   [README.md](README.md).
   If the card brought one complete history at its top level, BitMatch adds
   one generation to the copy on each backup instead, and keeps every earlier
   one. It first checks each file against the card's record. If a file differs
   or is missing, it adds nothing and says to keep the card. The card itself is
   never changed.
3. The receiver validates the inventory with the official ASC tooling
   (`ascmhl verify`, `ascmhl diff`) or their production pipeline before
   treating the media as handed off. Handoff status is the receiver's
   verdict, not BitMatch's local verification.

## Explicitly unsupported

- Adding to any other history: one inside a folder or above the backup
  folder, a damaged or incomplete one, one with renamed files, or one already
  on the backup that this transfer did not copy from the card. These are
  preserved and reported; retries can recheck copies without changing them.
- Merging, flattening, or importing histories.
- Chain-of-custody tracking across handoffs. BitMatch does not claim it.
- Acceptance by receiving tools (other offload and DIT tools),
  production camera media, or physical iOS storage. Those checks are
  outstanding; see the validation register before relying on this workflow
  for paid work.

## Acceptance checklist for widening scope

- [ ] Round-trip: BitMatch inventory verified by at least one receiving tool.
- [ ] Representative production media (large video files, camera card
      structures with sidecars) through the same path.
- [ ] Physical cards and readers, including disconnect/reconnect and full
      destinations.
- [ ] Documented behavior for each unsupported case encountered, with
      regression tests.
