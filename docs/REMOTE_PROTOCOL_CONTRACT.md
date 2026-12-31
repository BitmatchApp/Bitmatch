# BitMatch Remote protocol

The development build runs the host in the Mac app and the client on iPad and iPhone. The Mac owns storage access, command execution, the journal and verdicts. The [approved design](superpowers/specs/2026-11-26-bitmatch-remote-design.md) describes the cart workflow.

## Discovery and pairing

Hosting requires an opt-in in Mac Settings → Connections. Each invitation and each approved device receives its own Bonjour service under `_bitmatch._tcp`. Its advertised name is a fingerprint of a random key. The authenticated snapshot supplies the operator’s station alias.

The Mac displays a QR code and its 32-character manual equivalent. The invitation carries 128 bits of randomness, expires after two minutes and permits up to five connections. Network.framework negotiates TLS 1.2 with a pre-shared key and AES-128-GCM. The operator approves the requesting device name on the Mac. Approval consumes the invitation and issues a new random key for that device. Both apps keep the persistent pair in Keychain. This changes the six-digit exchange in the original design. Independent review and signed-device testing remain open.

The host lists paired clients, supports individual revocation, and stops accepting a revoked client's sessions and requests. Rotate or invalidate session credentials on revocation and reject old sessions after host identity changes. Disabling the host stops discovery and listening. Do not send user files, paths, reports, or diagnostics as part of discovery or pairing.

## State and freshness

After authentication, send a bounded snapshot with host identity, session identity, a monotonically increasing state revision, and an explicit snapshot time. Send only data needed for the current screen; use opaque host-generated IDs, privacy-safe names, and bounded pagination for History. Client caches belong to that exact host and session and never establish a new card's verdict.

Updates carry the host/session identity and revision. Coalesce progress updates and bound queues; preserve terminal transitions and require a fresh snapshot when a gap, overflow, reconnect, host restart, or incompatible protocol version prevents reconciliation. Duplicate or out-of-order messages never roll state backward. A stale connection, old 100% progress, a timeout, or a client backgrounded by iOS cannot imply completion. Present connection freshness separately from the authoritative transfer phase, operator-needed reason, and recorded verdict.

The Mac withdraws the current card claim while any queued or running transfer uses that volume, including a backup destination outside the displayed session. A volume ID or mount path can block an action. A matching path alone can never establish identity. At tap time the controller requires a fresh safe claim for that record and mount. The Mac checks again after resolving the saved source bookmark.

The newest ended attempt for this mount must itself be in the visible session. A tie or a hidden newer attempt withholds the claim. A verified historical row is labeled **Verified at transfer**. A positive live claim also requires the original in-memory file identities. A later read attempt or write to that card retires them. Reconnecting asks the Mac to check the original selections and files again before restoring the positive claim. These checks grant no new authority to an old queue or a reinserted card.

Host sleep, quit, disconnection, network changes, and client suspension mark information stale without changing Mac work. Networks that block Bonjour or peer traffic need a clear connection error; direct USB networking is not promised without public-API evidence.

After TLS connects, a paired client allows ten seconds for the first usable snapshot. The client checks freshness while Remote is active, including when a sheet covers the controls. More than ten seconds without current state or a matching heartbeat, or a clock moving behind the last update, ends the link. A progress sample or an old patch cannot restore a verdict. The mobile client retries after three seconds and requires a fresh snapshot.

A stalled command write also has a ten-second deadline. Disconnecting releases the wait and keeps the original request ID for an explicit retry. A command may already have reached the Mac. Reconnecting never sends that command again on its own.

### When Start has no answer

Start copy and Start queue share one outstanding request on each controller. A second tap cannot create a new request while the previous one is waiting or unconfirmed. A definite failure before transmission allows another attempt. A lost reply, pending answer or uncertain delivery keeps both Start actions paused while leaving transfer progress and history available.

The Mac admits one new Start at a time across paired controllers. A different request arriving during preparation or while the transfer is running receives a refusal. A retry of the original request still gets its stored answer or pending status.

The Mac remembers the latest Start request for each authenticated client while the station runs. After sending a fresh snapshot, the Mac can send that client the existing journal answer for its request ID and content hash. If Start finishes during reconnection, the answer follows it to the replacement link. Old-session commands can only read an existing answer. They never enter the executor. The controller ignores receipts for other requests. Acceptance means the Mac accepted Start. Only the transfer result can establish verification.

The mobile session keeps the request across sleep and reopening Remote in the same window, including across iPad layout changes. Forgetting the pairing or quitting the mobile app clears this in-memory state. If the Mac restarts or has no matching answer, check progress and History before selecting **I’ve checked the Mac**. This action only clears the warning. Starting work afterward takes a separate tap.

## First device check

Install a build that includes Remote on the iPad and run the matching Mac app. Use a data-capable USB-C cable and leave all camera cards disconnected. This test needs no project, source media or backup drive.

1. On the Mac, open Settings → Connections, turn on **Let paired devices control this Mac** and choose **Pair a Device…**. Open Remote on the iPad, scan the code and approve the device name on the Mac. If you cancel or the approval times out, start with a new code.
2. With Wi-Fi on and the cable unplugged, open **Connection test** from the waveform button on the iPad. Tap **Check connection**. Record the reply time and the interfaces shown. The button reads and discards the first page of Mac history. It does not start or modify a transfer.
3. Keep the test sheet open. Connect the cable and approve any system trust prompts. Turn off Wi-Fi on both ends and isolate the cable from any other network route. If the session drops, wait for a fresh connection. Tap **Check connection** again. Record whether the Mac answered and the interfaces shown. If the app stays disconnected, record that result and restore wireless. Do not forget the pairing.
4. For a reverse test, unplug the cable with wireless still off. Restore Wi-Fi and wait for the station to reappear without a new code. Check again. The recovery time starts when the controller detects the disconnect, so it excludes the time spent detecting a silent connection.

A reply confirms that the Mac answered a read-only request. It establishes no transfer verdict. The sheet is available in distribution builds too. A valid empty History page counts as a reply. Missing, unreadable and stale replies do not. If the interface list changes during a check, repeat it once the connection settles.

## USB-C on the cart

When reopening a saved pairing, the controller briefly looks for the paired service on a wired interface. It scopes both the Bonjour endpoint and the socket to that interface if found. After losing the wired session it looks for Wi-Fi. After losing a working Wi-Fi session it prefers wired again. Discovery falls back to normal network selection, including peer-to-peer, when the preferred route does not appear within 350 ms. If a preferred interface appears but fails to connect, the controller immediately retries the saved pairing without pinning an interface. It gives a silent preferred route two seconds to establish TLS before switching to automatic selection. First-time pairing keeps its normal permission and approval flow. A healthy session keeps its current path. Only an authenticated connection and fresh Mac state enable the controls.

[Physical iPad and iPhone tests](validation/physical-remote-2026-12-11.md) exercised USB networking, Wi-Fi and USB networking again with the same pairing. The test closed sockets with both interfaces present. Test actual unplugging, a silent path failure and a wireless-off cold start on distribution builds separately.

### Will it work on an ordinary iPad?

[Apple’s Developer Mode guide](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device) covers ordinary TestFlight and App Store installations. They do not need Developer Mode. [Apple’s USB networking note](https://developer.apple.com/documentation/technotes/tn3158-resolving-xcode-15-device-connection-issues) describes Xcode using a network interface over USB. It makes no guarantee that the same path will be available to a paired app on every iPad. BitMatch uses an available network directly. The separate forwarding utility used in the lab is not a customer prerequisite.

Run this check before making a plain-cable claim. Leave all cameras and backups disconnected.

1. Use an iPad that already has Developer Mode off, a distribution build with Remote and a Mac running the matching signed app. Quit Xcode. Leave USB forwarding, Internet Sharing and content caching off. Record the OS and build versions.
2. Pair on Wi-Fi and get a successful **Check connection** reply. Close Remote. Disconnect the cable, turn off Wi-Fi on both ends and remove all other routes. Reopen Remote and check that the Mac is unavailable. A previously displayed time must disappear.
3. Plug in a known data cable, unlock and accept any system trust prompts. Without further setup, wait for the paired Mac to reconnect. Require a new **Check connection** reply. Close and reopen Remote while still wired and repeat. Record any intervention.
4. Unplug with wireless still off. Confirm controls become unavailable. Restore Wi-Fi and require a fresh reply without pairing again. Separately try pulling the cable while Wi-Fi is available. Check that a pending command is never silently replayed.
5. Record a failure if only wireless works. Keep wireless available to users and investigate which wired route the system actually provides. Record any configured USB networking or bridge experiment separately.

### Debug logging

For physical tests, run Debug builds and filter Console on each device for subsystem `com.bitmatch.app` and category `RemotePath`. On the Mac, the equivalent command is

```sh
log stream --predicate 'subsystem == "com.bitmatch.app" AND category == "RemotePath"'
```

Look for `received=snapshot` on the controller, `received=command` on the Mac and `received=reply` on the controller. Use a disposable setup and confirm the expected change on the Mac. Each entry lists the interface types the [connection path may use](https://developer.apple.com/documentation/network/nwpath/usesinterfacetype%28_%3A%29). Multiple interfaces can appear together. Neither `ethernet` nor `other` proves USB. Disable wireless and isolate the cable before counting a wired pass. These entries omit addresses, credentials, interface names and command contents. Release builds omit them entirely.

A plain USB data cable can carry traffic between Mac and iPad apps. OpenDisplay documents a Mac-initiated connection through the system USB multiplexing service to a listening iPad app. Once the channel opens, commands and replies can flow both ways. The Mac can still own the transfer, journal and verdict. A separate test-only USB bridge carried authenticated BitMatch commands and replies on both devices. The shipping app uses Bonjour and has no bundled USB multiplexing transport. [OpenDisplay protocol, section 2.2](https://github.com/peetzweg/opendisplay/blob/main/PROTOCOL.md#22-usb-apple-devices)

On December 11, a small ad-hoc-signed Mac app on macOS 27.0.1 tried to open the USB service socket using the App Sandbox and network client/server entitlements from BitMatch. The call returned EPERM before exchanging data. A second run enabled Apple’s USB hardware entitlement and received the same error. The iPad’s “Trust This Computer?” prompt authorizes the Mac to use system device services. It cannot grant a sandboxed Mac app access to this socket. [Apple’s USB entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.usb) · [Apple’s trust prompt](https://support.apple.com/en-ie/109054) The probe tested service access only. No physical iPad was attached. PeerTalk also documents a sandbox exception for its USB route. Whether a supported shipping configuration provides access is open. [PeerTalk sandbox notes](https://github.com/rsms/peertalk#macos-sandboxed-mode)

The current cart workflow uses a saved pairing with Apple peer-to-peer Wi-Fi or an available LAN. The controller shows the station name once it receives live state and shows reconnection status when contact lapses. On physical hardware, exercise nearby Wi-Fi with neither device joined to a network, then test wired Ethernet. For a plain-cable test use a data-capable cable, disable wireless on both ends, and require a BitMatch command and reply. Test any system-configured USB network separately and record the configuration. A charging indicator or Finder device listing alone cannot establish which route carried a command. [Apple networking guidance](https://developer.apple.com/documentation/technotes/tn3151-choosing-the-right-networking-api) · [Apple tethered internet sharing](https://support.apple.com/en-ae/guide/deployment/dep38ff24bed/web)

### Safe to erase

A snapshot carries at most one safety claim. With a source chosen on the Mac, only that card may have it. A finished copy clears the source; then the claim is for the connected card whose copy ended last, under the same rules: same mount, whole card, newest attempt, not in use, and a live check. A device matches it to a card by media identity. An older device shows a claim only for the selected card.

## Commands

Each mutation carries an authenticated client identity, a stable request ID, opaque host-side resource IDs, and the relevant operation or queue revision. The host persists or otherwise durably reconciles idempotency results before reporting an irreversible success. On retries, return the original result or a clear unknown/reconciliation state; never execute a duplicate Start, cancel, or retry merely because a response was lost. Reject stale or unauthorized requests, and revalidate permissions, identity, readiness, overlap, no-overwrite rules, and media at execution time. Confirmation-sensitive actions require explicit operator confirmation. Disconnected clients cannot submit commands.

`Start copy on Mac` and `Add to queue` carry the selection revision. Changing verification mode, report settings, ASC MHL or the Finder file policy invalidates an earlier request. Starting a new copy can also run the waiting cards. The Mac tracks waiting record revisions locally, including edits that leave the card name and backup count unchanged. Changes to those plans, their run order, or the verified-card action invalidate both Start buttons. An earlier request receives a stale-revision refusal before the coordinator runs it. The controller never resends it automatically.

### Looking through the Mac's folders

The Mac advertises browsing in the snapshot (`canBrowseFolders`). Never send `browseFolders`, `chooseFolder` or `switchToCopyAndVerify` without it: an older Mac cannot read them and closes the connection.

A device receives names and opaque IDs, never paths. An ID belongs to one session and ends with it, with the drive, or when a folder stops being shared. Before a folder is used the Mac checks that the same volume is mounted and walks to it again without following a symbolic link or crossing a volume. Choosing then goes through the same checks as a choice on the Mac and carries the selection revision. Adding a backup leaves the others alone.

`folderListRevision` moves when the offered drives, shared folders or drive access change, never for free space alone. A device showing that list reads it again. It moves only the state revision, so a waiting tap stays valid. An older Mac sends none.

Folder pages are read-only and stay out of the command journal. They run on their own worker with a deadline shorter than the reply timeout. Only `switchToCopyAndVerify` changes the Mac's task, and never while it is busy.

## Validation gates

Review the selected pairing protocol, key storage, discovery privacy, revocation, and local-network declarations before release. Exercise replay, expired codes, wrong hosts, stale identities, revoked clients, concurrent clients, restart, missed and reordered events, queue overflow, delayed snapshots, background suspension, and network changes. Command tests must also cover duplicate IDs, stale revisions, replaced media, permission loss, failed preflight, collision and overwrite attempts, and cancel/retry races. Verify narrow layouts, Wi-Fi and wired Ethernet, and real iPhone/iPad background behavior separately from simulators. Do not add a relay, daemon, screen-control layer, filesystem browser, or automatic card formatting to this scope.
