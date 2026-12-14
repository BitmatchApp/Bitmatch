# BitMatch Remote on an iPad Air and iPhone 14

December 11, 2026 · Development builds of 0.2.19 (32) · Routing change `d6586e42`

## What worked

A paired controller recovered over Wi-Fi after loss of its USB network socket, then recovered over USB networking after loss of its Wi-Fi socket. The controller chose the routes. The test closed individual sockets, kept both physical links available and required a new session, a fresh snapshot and a successful History reply on each leg. The final wired Start produced one verified Mac copy.

| Device | First wired reply | USB to Wi-Fi | Wi-Fi to USB | Standalone and Remote navigation |
| --- | ---: | ---: | ---: | --- |
| iPad Air (5th generation), iPadOS 26.7.3 | 111–164 ms | 3.13–3.32 s | 3.12–3.16 s | 113 passed, 26 skipped, 0 failed |
| iPhone 14, iOS 26.7 | 110–112 ms | 3.14–3.30 s | 3.11–3.16 s | 113 passed, 26 skipped, 0 failed |

The rounded ranges cover three runs per device and include the History reply. The last run used an ad-hoc-signed Mac test app. Its signed entitlements confirmed App Sandbox and network client and server access. Xcode disabled the hardened runtime for ad-hoc signing. They describe these runs only. Both devices were unlocked, trusted and connected to Xcode with Developer Mode enabled. The Mac exposed active USB Ethernet interfaces. The controller checked each live path, and the Mac matched the wired connections against USB interfaces. Wi-Fi stayed enabled. No system network setting changed.

An initial experiment that required only the Ethernet interface *type* timed out on the iPad's return to wired and the iPhone's initial wired attempt. Selecting the actual interface advertising the paired service and scoping both lookup and connection to it worked on both devices. The app gives the preferred route 350 ms to appear. If absent, normal Network framework discovery remains available. An established session stays put until interrupted. Plugging in a cable does not force a live Wi-Fi session to drop.

The standalone suite exercised a two-destination copy and a changed backup on return to the foreground. It also checked acceptance and execution of a continued processing task while foregrounded. The 26 skips include opt-in hardware, layout and evidence checks. These counts exclude the separate paired walkthroughs and cable experiments.

## Pairing, transfer and receiver

The mobile UI typed a one-use invitation into the secure field. The Mac fixture approved it. The controller reopened Remote with its saved pairing, checked the proposed folder, sent Start, recovered from an eight-second station outage and opened Mac History. The test forgot the station at the end. The Mac verified one journal entry, a new `card-02` folder and unchanged earlier bytes. Each run issued one request to an in-memory ParaShoot substitute.

The lost-reply variant discarded the Mac's first successful Start reply. The controller withheld another Start until the operator reviewed History and acknowledged the uncertainty. Both devices passed the normal and lost-reply variants with the new route selection. All four Mac logs showed Ethernet for every command, including the post-outage checks. The UI walkthroughs used the local unsigned Mac test host so the two runners could exchange an invitation through a private file.

## Separate direct USB experiment

A second experiment used the installed `iproxy --local` utility, bound to Mac loopback and explicitly targeted at one USB device. A test-only listener on the device bound to loopback. The Mac initiated the connection. Both ends used BitMatch's TLS key, command protocol and usual roles. Each device received a snapshot and a History reply, sent Start and got its reply. The Mac checked one completed record and compared the copied bytes with the disposable source.

Both devices also passed the bridge test against the sandboxed Mac test app. The forwarding utility runs as a separate process outside that sandbox. Neither app ships the bridge or the device listener. The network route above uses Bonjour directly and does not require the utility. Keep the Mac sandbox enabled.

## Isolation and results

Xcode result bundles for the standalone runs showed 226 passes, 52 skips and zero failures across the two devices. The physical runner then checked eight paired cases with the standard Mac test host and repeated four transport cases with the sandboxed host. All twelve had one passing Mac test and one passing device test. The paired counts exclude preliminary experiments. Five local guard tests passed, including rejection of a UI runner pointing at the normal app. After testing, both temporary mobile apps and both UI runners were removed. The iPad still listed version 0.2.18 (29). No TestFlight upload, real receiver request, card write or erase occurred.

## Reproduction

Use the same committed revision for both ends, a local Apple Development profile covering the device, a trusted cable, an unlocked device and an English UI. The build script archives HEAD into a private temporary directory and changes bundle identifiers there. It never requests provisioning updates. The build now runs an offline check on both products. Set `WORK` to the directory printed at the end of the build. You can repeat the check before connecting either device.

```sh
DEVELOPMENT_TEAM="$TEAM_ID" Scripts/build-physical-cart.sh
python3 -B Scripts/test-physical-cart.py --check-only \
  --mobile-run "$WORK"/mobile/Build/Products/*iphoneos*.xctestrun \
  --mac-run "$WORK"/mac/Build/Products/*macosx*.xctestrun

# Only on an authorized development device
python3 -B Scripts/test-physical-cart.py --device "$UDID" \
  --mobile-run "$WORK"/mobile/Build/Products/*iphoneos*.xctestrun \
  --mac-run "$WORK"/mac/Build/Products/*macosx*.xctestrun \
  --case walkthrough
```

The runner checks both plans, the isolated app and UI runner identifiers, both embedded test bundles per platform and recorded Git revisions. A missing marker on just one side or a revision mismatch stops the run. If both markers are missing, rebuild the older pair before collecting release evidence. This checks build metadata only. It cannot establish a working USB route or validate a distribution signature.

For a device-only check, use `--case app-views` with the same arguments. It runs ten app-host tests on the selected iPhone or iPad, including the light-mode Settings sheet, cart, retry, large type and action placement. It also loads 100 synthetic attempts and requires a physical-device receipt with 10,000 covered rows, one recovered interruption and eight queue rows. A skipped test or a simulator receipt fails this check. Images are in the private `Device.xcresult`. This case uses no UI automation or paired Mac station. It cannot confirm taps or network behavior.

Run `walkthrough` first for local network access, then repeat with `lost-reply`, `routes` and optionally `usb-bridge`. The last case requires `iproxy`. The route case needs both Wi-Fi and an active USB network. For a sandboxed run of the two transport cases, add `MAC_CART_SANDBOX=1` to the build command and use the resulting Mac test plan. The runner fails if either side skips its selected test. Diagnostic directories and Xcode results are private. Keep them out of Git. The separate BitMatch Cart Test app and its runner can be removed after testing.

## Still required on the cart

- Try a trusted user device disconnected from Xcode, with Developer Mode off, and the signed distribution builds. With wireless disabled at both ends and every other route removed, demand a fresh BitMatch reply. Verify the plain cable separately from any configured USB network.
- Unplug and replug during a transfer. Test lock, sleep, wake, a cold start and nearby Wi-Fi without a router. A forced socket drop does not measure how long a silent or physically lost path takes to be detected.
- Follow the [shared field checklist](remote-parashoot-cart.md) with a real reader, two same-name scratch cards, separate backup drives and the installed ParaShoot app. Check QR enrollment and menu-bar operation. Cancel all erase prompts. These tests used temporary folders and a fake receiver.
