<p align="center">
  <img src="docs/icon.png" width="96" alt="">
</p>

<h1 align="center">BitMatch</h1>

<p align="center">
  <strong>Copy a camera card to several drives and verify each backup.</strong><br>
  Free and open source for Mac, iPhone and iPad.
</p>

<p align="center">
  <a href="https://github.com/BitmatchApp/Bitmatch/releases/latest"><strong>Download for Mac</strong></a> &nbsp;·&nbsp;
  <a href="https://testflight.apple.com/join/eYvCADyn"><strong>Join TestFlight</strong></a>
</p>

<p align="center">
  <img src="docs/screenshots/mac-queue-0.3.2.png" width="840" alt="BitMatch on Mac. Card A014 is copying to DIT SSD and Shuttle SSD at 64 percent. A015 is queued, and the next card can be added above.">
</p>

Card A014 is still copying when someone hands you A015. Pick the new card, check the backup drives and choose **Add to queue**. Each card keeps its own destinations and verification settings. Expand a transfer to see how each drive is doing.

In **Standard**, the default mode, BitMatch writes each new file to all your backup drives as it reads it from the card and calculates a SHA-256 checksum. It then reads each copy back and compares the checksums. For files of 8 MB or more, it also reads three small pieces from the card a second time. Open **History** to see which files passed on each drive.

## Get BitMatch

**Mac** · [Download the latest disk image](https://github.com/BitmatchApp/Bitmatch/releases/latest), open it and drag BitMatch into Applications. The signed, notarized app runs on Apple silicon and Intel Macs with macOS 15.5 or later.

Or install with [Homebrew](https://brew.sh/).

```sh
brew install --cask bitmatchapp/tap/bitmatch
```

**iPhone and iPad** · [Join the TestFlight alpha](https://testflight.apple.com/join/eYvCADyn) on iOS or iPadOS 18.5 or later. Try your reader, hub and drives with spare media before relying on them on a shoot. [Tell me how it went](https://github.com/BitmatchApp/Bitmatch/discussions/99).

[Website](https://bitmatchapp.github.io/) · [Your first card](docs/GUIDE.md#your-first-card) · [Guide](docs/GUIDE.md) · [What’s new](CHANGELOG.md) · [Hardware compatibility](docs/HARDWARE_COMPATIBILITY.md)

## Copy directly on iPad or iPhone

Connect the card reader and backup drives to your device. In **Copy & Verify**, choose **One-time**, then select the card and backup folders through Files. Tap the progress bar at the bottom to open the queue. Keep BitMatch onscreen while it works. iOS and iPadOS can interrupt a local transfer in the background.

<p align="center">
  <img src="docs/screenshots/ipad-copy.png" width="72%" alt="Copy and Verify on iPad with card A014, two backups and the transfer queue collapsed at the bottom.">
  <img src="docs/screenshots/iphone-copy.png" width="21.7%" alt="The same local transfer on iPhone with Pause and Cancel below the progress bar.">
</p>

## Run the Mac from the cart

Leave the reader and drives connected to the Mac. Put both devices on the same local network. On the Mac, open **Settings → Connections**, turn on **Let paired devices control this Mac** and choose **Pair a Device…**. Tap **Remote** in the iPad toolbar or choose it from the title menu on iPhone, then scan the invitation.

Close the Mac window and keep working in another app. BitMatch stays in the menu bar and the Mac keeps copying, even if the phone goes to sleep. Use **Cart display** on an iPad in a holder, or check a drive and pause the transfer from your phone.

<p align="center">
  <img src="docs/screenshots/ipad-cart.png" width="72%" alt="iPad Cart display showing Camera A at 64 percent, estimated copy time and progress for both Mac backup drives.">
  <img src="docs/screenshots/iphone-remote.png" width="21.7%" alt="BitMatch Remote on iPhone connected to Cart Mac over Wi-Fi with Pause, Cart display and Mac transfer history.">
</p>

[Pair a device and check the connection](docs/GUIDE.md#use-an-ipad-or-iphone-as-a-mac-remote)

## Before you hand back a card

**Wait for the final result.** Copying can reach 100% while verification is still running. Choose the card itself to check everything on it. If you select only DCIM, **Selected files verified** covers that folder. Audio or sidecars may still be elsewhere on the card. Keep the card if anything was excluded or still needs review.

Use separate physical drives for independent backups. Two folders or partitions on one drive share the same risk.

BitMatch leaves out recognized [“._” companion files](docs/GUIDE.md#appledouble-companions) by default. If you need them, turn off **Leave out “._” companion files** in **Settings → Transfers** before copying.

| Mode | What BitMatch checks |
| --- | --- |
| **Quick** | File sizes only. Never earns a safe-to-erase result. |
| **Standard** | SHA-256 during copying and a full readback of each backup. Three small pieces of each new file of 8 MB or more are read from the card again. |
| **Thorough** | A separate source read as well, using SHA-256 and MD5. |
| **Paranoid** | SHA-256 plus a byte-for-byte comparison with the source. |

Standard checks new copies against the bytes read during copying. A bad source read can produce matching backups. The small second read can catch a card or reader that gives different data, but it misses a bad read elsewhere in the file. Extra reads can reveal inconsistent data, but no mode can prove what the camera originally recorded.

**If a drive drops out**, keep the card. Reconnect the original drives, open **History** and choose **Reconnect…** on the interrupted transfer. In verified modes, **Retry transfer** rechecks existing copies and reuses matching files. If a file with the same name has different contents, BitMatch leaves it alone. Start a new transfer to an empty folder.

**ParaShoot on Mac** is optional. Configure your backup destinations in ParaShoot and leave Prep Mode off. **BitMatch → Set Up ParaShoot…** shows the steps. Then choose **Send it to ParaShoot** in **Settings → Transfers**, under **When a card is safe to erase**. After an eligible whole-card verification, BitMatch leaves the card mounted and sends a request to ParaShoot. Check the card name there before confirming. Quick copies, subfolders and incomplete transfers do not qualify.

[Verification](docs/GUIDE.md#how-verification-works) · [Recovery](docs/GUIDE.md#queue-recovery-and-handoff) · [ParaShoot setup](docs/GUIDE.md#parashoot-on-mac)

[Optional transfer settings](docs/GUIDE.md#optional-transfer-settings) include returning-card checks, read-ahead and adaptive writes. They start off. On Mac, you can also try project retry review and organize camera and sound rolls by day or department.

## After the shoot

- **Check** two folders against each other or [verify a backup against saved checksums](docs/GUIDE.md#check-existing-backups), including supported ASC MHL and classic MHL inventories and MD5 or SHA-256 lists.
- **History** lets you look up a card, clip or backup, export [PDF, CSV and JSON reports](docs/GUIDE.md#reports), or create a [sound report](docs/GUIDE.md#production-sound-report) from verified WAVE recordings.
- **Master Report** brings the day’s transfer reports together and flags possible gaps in numbered rolls. Use Check to read the media again.
- On Mac, [Project transfers](docs/GUIDE.md#photographer-jobs) organize multi-camera jobs.

## Help me test it

I built BitMatch for the days when the same person is juggling camera cards, backups and everything else on set. I can’t try every reader, dock or camera myself. If you’ve got a setup that works, I’d love to hear about it in [Discussions](https://github.com/BitmatchApp/Bitmatch/discussions).

If something goes wrong, **keep the card**. [File an issue](https://github.com/BitmatchApp/Bitmatch/issues) with the app and OS versions, verification mode, hardware and exact error. [Export diagnostics](docs/DIAGNOSTICS.md) from History and review anything you share for client information.

[Hardware test procedure](docs/HARDWARE_TESTING.md) · [Build and test locally](docs/DEVELOPMENT.md) · [Architecture](docs/ARCHITECTURE.md)

## Contributing

Pull requests are welcome. For a big change, please [start a discussion](https://github.com/BitmatchApp/Bitmatch/discussions) first. You’ll find the [app code](App) and [app tests](Tests) in separate folders. Open `BitMatch.xcodeproj` and build both schemes before submitting. `BitMatch` is the Mac app. `BitMatch-iPad` covers iPhone and iPad.

<a id="license-mit-but-read-this"></a>

## License and reuse

**Building your own app?** You can use [BitMatchEngine](Packages/BitMatchEngine) to copy and verify files and compare folders, even in a paid app. I’d love to see what you build with it.

**What MIT covers.** The [MIT License](LICENSE) covers the BitMatch app code and transfer engine in this revision. You can build, modify, distribute and sell copies. Include the copyright and permission notices with any copy or substantial portion of the software. Keep the applicable third-party notices, including [xxHash](Packages/BitMatchEngine/Sources/BitMatchEngine/xxHash-LICENSE.txt) if you use the engine.

**Shipping a fork?** Please give it [its own name, icon and store listing](BRANDING.md). Make it clear who maintains it. You’re welcome to say it’s based on BitMatch.

I built BitMatch so crews could back up their footage for free. If you’re putting a fork on the App Store, please add something of your own beyond a new name and icon. That’s a personal request. MIT permits commercial forks.

If you spot a listing pretending to be an official BitMatch release, please [let me know](https://github.com/BitmatchApp/Bitmatch/issues).
