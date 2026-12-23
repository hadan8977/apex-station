# Apex 5 macro investigation

Baseline bb2ccde. The recorded A3 fixture is 840 bytes, 01 03, zero macros. It confirms neither playback nor persistence. The old tests hand-constructed M1/M2. The editor only recorded or loaded steps, reloaded its footer after recording, cleared dirty state on errors and claimed “Saved” before verification. The codec truncated shared storage, accepted unknown formats and could wrap cumulative times. The service staged A4/A5 changes and switched back only if the slot changed. It never sent A6. Raw input takeover also suppresses firmware playback.

Protocol cross-check against OpenFlydigi 8fb560a, [layout and measurements](https://github.com/mkaliaha/openflydigi/blob/8fb560a/docs/protocol/profiles.md#macros-at-offset-230-j6), [driver](https://github.com/mkaliaha/openflydigi/blob/8fb560a/flydigi/drivers/legacy_profiles.py) and [firmware acceptance](https://github.com/mkaliaha/openflydigi/blob/8fb560a/tools/firmware_acceptance/apex5.py). These are external observations. This build still needs hardware acceptance.

1. Restrict writes to wired Apex 5, PC slots 0–3, format 3.1. Mapping entries 73 and 76 use target 32 for triggers 20 and 21. Validate bodies at 230..<768, five offsets in words, shared 128 events, LE cumulative 10 ms ticks, repeat gaps at 820..<825. Reject unknown data before mutation.
2. Compare live profile and lighting, stage changed chunks, A2 even on same slot, verify before A6 (fresh LE tag at 225–226), verify again. A6 persists the whole working slot including lighting. Never auto-retry an ambiguous commit.
3. Replace the inspector editor with a timeline and explicit edits. Test independent bindings, recording, malformed input and transaction failures.
4. Run macOS tests and verify both architectures in the packaged app. Perform the USB acceptance procedure below before claiming persistence.

## Acceptance

With a wired Apex 5 (device type 128, firmware 7.0.4.5), back up the active profile and lighting. Use a spare bank, keep it selected, and set M3 to A once and M4 to B while held, both 80 ms taps, 200 ms repeat gap. Compare the whole profile and lighting after A2 and after A6. Unplug USB, reconnect, check that USB re-enumerated, compare the same UID, bank, tag and both records again. Restore the original profile, including its tag, and read again.

This procedure passed on bank 4 using a local Swift harness calling the app's SettingsChannel.macroTransfer. After physical USB reconnection all 840 profile bytes and 380 lighting bytes matched. After restoration all 1,220 bytes matched the original backup. No controller identifiers or private profile dumps are included. This verifies storage. Actual button output, loop cadence, and interactive recording still need a playback test outside raw takeover.
