# BitMatch Guide

## Your first card

Practice with files you've already backed up.

1. Connect the card and your backup drives. In **Copy & Verify**, choose **One-time**.
2. Choose the card itself, not a folder inside it such as DCIM. BitMatch can only clear a whole card.
3. Add a folder on each backup drive. Use separate physical drives; two folders on one drive aren't independent backups.
4. Leave verification on **Standard** and choose **Start**. If the button isn't ready, it says what's missing.
5. Wait for the final result. Copying can reach 100% while BitMatch is still reading the backups back.

What the result means:

- **is safe to erase**: every file BitMatch needed to copy was verified on every backup you chose. This is the only result that clears the card.
- **Selected files verified**: the files you selected match, but BitMatch didn't check or copy everything on the card. Keep the card.
- **needs attention** or **Transfer failed**: something didn't verify or still needs review. Keep the card and read the reason shown.

## Queue, Recovery, and Handoff

Choose the next source, backups, and settings, then use **Add to queue** while another transfer is running, right on the main screen. Open **History** from the toolbar to see what happened earlier. Each queued transfer keeps its own source, backups, and settings. The queue stops when something needs attention. Reviewed AppleDouble exclusions can let it continue when every selected file verified; the exclusions stay in the report, and the whole card stays unsafe to erase. A retry keeps the old attempt in history and checks the original folders before starting again; verified existing files can be reused after checking them.

Expand a running transfer to see each backup. If two drives have the same name, their numbers follow the order you picked in Setup. **Copy time left** uses recent copying speed. When a mix of small files and large clips shows a consistent delay per file, the estimate also accounts for the number of files left. Pauses don't count. Verification and reports can continue afterward. A full file count means BitMatch has processed the files. Wait for the final result before deciding what to do with the card.

On iPhone and iPad, keep BitMatch open while it works. If iOS interrupts a transfer, BitMatch marks the saved attempt as interrupted when you reopen the app. Project cards stay with their project and need review there before another ingest.

If a drive disconnects, keep the card. Reconnect the original drives, open **History** and choose **Reconnect…** on the interrupted transfer. Choose the original folder wherever BitMatch asks. When all folders are connected, choose **Retry transfer** in that sheet. A retry checks the original set of backups and can reuse matching files. If one backup already holds the right file and the other is missing it, only the missing copy needs to be written. A conflicting file stays untouched.

If a file conflicts or a failed copy could still have its original name, keep both versions. Start a new transfer to an empty folder. If you already resolved the conflict, open **Review original folders…** in History, check the locations and choose **Review retry…**. Remote leaves this decision to the person at the Mac.

If History cannot read saved file results, it may offer **Review recovery…**. Check the affected count. **Archive and recover** saves the original history locally and marks the affected attempts interrupted. Reopen BitMatch and check the backups again. Keep the card even if an earlier report said the transfer was verified. If recovery is unavailable, preserve the original history for review.

Notifications say when a card is safe to erase, when something needs you, and when the queue is done. With **Each card in a queue finishes** on, every card that finishes gets its own notice. For a card copied with Quick it says not to erase the card. A card with a problem gets one when **A card or the queue needs attention** is on. This switch also covers a queue that stops before the next card and, on iPhone and iPad, background time that is running out. Change them in **Settings → General**. If BitMatch later finds that a card changed, its notice leaves Notification Center.

**Selected files verified** covers only the files you chose. If you picked a folder such as DCIM, other folders on the card may still contain footage, audio or sidecars. Keep the card and select its root to verify the entire card. A Files provider may hide the location of the volume root, so confirm your selection before you copy.

A verified transfer stays in History. If a waiting or running transfer still needs the same volume as a source or backup, the Mac holds off on ejection and ParaShoot. Remote hides the live card verdict and Eject button until the volume is free. Check the latest result before removing the card.

**Verified at transfer** describes the files BitMatch checked at the time of the copy. If a later attempt encounters a read error, hiding its row cannot make the card safe again. If a file changes or a backup becomes unavailable, keep the card and run a fresh verified transfer. Reopening a saved queue after relaunch preserves the original results in History. It cannot authorize ejection.

BitMatch checks the file list and the identities of the source and verified backup files when you reselect the source, reconnect Remote, or request a verified eject or handoff. These checks can detect many changes without reading all the footage again. They cannot detect every kind of silent storage damage. If you suspect corruption, check the contents again before you reuse the card.

On Mac, the menu bar shows a running transfer's stage and destination status. Close the main window if you need it out of the way; the transfer keeps going. **Open BitMatch** in the menu brings that same window back. Quitting still asks before stopping active work. The idle menu shows the most recent transfer, but open the app to review its full result.

Expand a running transfer to see how much each backup has written and read back. **Slower than earlier** compares a backup’s active write speed with its own earlier speed on this transfer. A busy hub, other work on the drive or the drive itself can all affect it. The message doesn’t diagnose a bad drive or change the verification result.

After 30 seconds without reported progress during copying or verification, BitMatch hides the speed and time estimate. Keep the card and drives connected. The transfer may still be working. A new progress update clears the warning when work advances. BitMatch won’t restart or cancel the transfer on a timer.

### Check a backup when the card is gone

In **History**, open the transfer’s **…** menu and choose **Check a backup…**. Choose the original backup by number and path, then tap **Check recorded files**. Keep the drive connected. This reads the selected files and compares their sizes and SHA-256 checksums with the saved record. It needs a complete plan and verified checksums for that backup. Quick transfers lack this evidence.

A match only covers the recorded files. It says nothing about excluded files, empty folders or the condition of the original card. The original result and any warnings stay in History.

Mac development builds also offer **Check or recover a backup…**. Choose a folder on another local drive, then **Recover to a new folder**. BitMatch checks the original backup before copying, reads the new files back and saves a separate recovery record. It refuses unconfirmed drive identities. If a recovery stops, keep the incomplete folder and inspect the attempt in History. The next attempt uses a new folder. iPhone and iPad support checking only because the app cannot confirm that the drives are physically separate.

### Bring History to a different device

With automatic reports on, BitMatch saves a small `.bitmatch` receipt in **Reports** on each eligible destination. Each receipt lists that backup’s selected files, relative paths, sizes and SHA-256 checksums. It includes omissions and flags transfers with issues or retries. Quick copies, interrupted transfers and destinations without a complete verified file list do not get a receipt. Receipt creation can fail independently of copying, for example if a drive is full. Keep the ordinary transfer reports.

On a new Mac, iPad or iPhone, open **History → History from a backup**, then choose the backup folder that contains **Reports**. You can do this with only the second backup available. The imported records stay in a separate library on this device. Select **Check recorded files** to read the media again. A missing or replaced drive can require selecting its folder again. Older backups may still have checksums you can use in **Check**.

A receipt travels with the files. Its digest can catch accidental damage, but anyone who can change the files could replace the receipt too. Verify its origin separately. If two receipts disagree, compare the folders and keep all copies. Importing or checking a receipt never marks a card safe, queues a retry, ejects media or contacts ParaShoot. Mac development builds also support recovering recorded files to a new folder when drive identities can be established.

## Use an iPad or iPhone as a Mac remote

Connect the card and backup drives to the Mac. Keep the Mac awake with BitMatch running. Start with both devices on the same local network and allow Local Network access when prompted.

1. On the Mac, open **BitMatch → Settings → Connections**. Give this Mac a name you’ll recognize on the cart, turn on **Let paired devices control this Mac** and choose **Pair a Device…**.
2. On iPhone, tap the current task title (usually **Copy & Verify**) at the top and choose **Remote**. On iPad, tap **Remote** in the top bar, or use the same title menu in a narrow window or with large text. Name the device. Choose **Scan code** or enter the code and tap **Pair**. The code lasts two minutes, and closing the sheet on the Mac ends it. If the network keeps devices from using the code, the sheet says why.
3. Check the device name on the Mac before choosing **Allow**. An allowed device can run copies, eject cards, change some settings and see this Mac’s history and reports. Approve access to the card and backup folders on the Mac. Confirm the Mac’s name, source and backups in Remote before starting.
4. Close the Mac window to work in another app. The copy runs on the Mac even if you put the controller to sleep. Use **Open BitMatch** in the Mac menu bar to bring the window back.

**Choose folders from the device.** Tap **Choose source…** or **Add backup…** to look through the Mac's connected drives and shared folders. Open the folder you want and tap **Use This Folder**, or **Use Whole Drive** at the top of a card. BitMatch asks for drive access on the Mac when you turn Remote on; click **Allow** once. To offer folders on the Mac itself, add them under **Shared folders** in **Settings → Connections**. An idle Mac can go to sleep and then can't be reached; **Keep this Mac awake while Remote is on** prevents that. You can close BitMatch's window on the Mac, but don't quit it.

Before you tap **Start copy on Mac**, review the waiting cards too. They will run with their own saved verification settings. **Quick** checks file sizes only. Keep the source. A selection marked **folder only** covers part of the card. Each backup folder is listed with its drive’s name. If two on one drive share a name, Remote adds the Mac’s backup order.

If the Mac declines Start because the setup changed, check the current backups, verification mode and queue. Tap Start again only when those choices match the job.

If you leave BitMatch in Remote with a paired Mac, it reopens there and reconnects unless local work needs attention. **Close** returns to your local setup and leaves the Mac running. Reopen **Remote** to reconnect. If a connection drops just as you tap **Start**, check progress and **Mac transfer history** before trying again. The Mac may already be copying. Use **Remove…** in **Settings → Connections** on the Mac when the cart changes hands. To pair that device again, first choose **Forget this Mac** on it.

**Cart display.** Open **Cart display** in Remote after connecting. Put the device in its holder to watch progress, copy time and individual backups. Use Back to return to controls. If the Mac stops reporting, wait for a fresh update or check the Mac directly. A progress bar never authorizes removing a card. When the copy ends, **Safe to erase** appears only while the Mac confirms it.

**Check the link before a job.** Tap the waveform in Remote, then **Check connection**. This reads a fresh page of History without starting a transfer. Check again if the network changes. **Wired network** can mean Ethernet through a dock or a working network over USB. Charging alone doesn’t confirm a data connection. A working Wi-Fi session can stay on Wi-Fi after you plug in. Keep Wi-Fi available for a job unless you’ve [tested the cable on your setup](REMOTE_PROTOCOL_CONTRACT.md#will-it-work-on-an-ordinary-ipad).

## ParaShoot on Mac

To use the [optional ParaShoot workflow](https://github.com/BitmatchApp/Bitmatch/discussions/101), install and open [ParaShoot](https://ottomatic.io/o/parashoot/) on the Mac. Set its [backup destinations](https://help.ottomatic.io/en/articles/15156312-backup-destinations) and leave Prep Mode off. Try the workflow with a spare card and disposable files first.

On the Mac, choose **BitMatch → Set Up ParaShoot…**, or the same button in **Settings → Transfers**. Click **Check Again** to check the running app and its request channel without sending anything. If ParaShoot isn’t running, open it before you copy. Once both are present, close the sheet and set **When a card is safe to erase** to **Send it to ParaShoot**. This replaces automatic ejection. Choose **Leave it connected** to turn it off and keep cards mounted. Existing automatic eject preferences carry over. The ParaShoot choice stays on this Mac and is excluded from portable settings.

BitMatch sends a request when a whole, detected camera card finishes with a safe-to-erase verdict and the same card is still mounted. Quick copies, subfolders, failed transfers and cards still in use by the queue do not qualify. A card without a reliable volume ID may need manual review. Start from the Mac or a paired controller. Check the queue row, menu bar or Remote’s last transfer for the request status.

If the ParaShoot check times out, BitMatch sends nothing. Keep the card mounted, check the backup drives and review the transfer on the Mac. If BitMatch says it couldn’t confirm delivery, check ParaShoot for an existing prompt before trying manually.

**Always check the card in ParaShoot before confirming.** Confirmation there changes the card. BitMatch sends the mount path once through [ParaShoot’s interactive interface](https://help.ottomatic.io/en/articles/9934225-advanced-integrate-o-parashoot-using-the-api-and-cli). A sent request only means the interface accepted the bytes. ParaShoot makes its own checks and does not report the operator’s decision back to BitMatch. If no prompt appears, review the transfer and the card manually. Reopening History or reconnecting Remote will not send the request again.

## How Verification Works

Copying a new file and checking it are separate jobs. In the verified modes, BitMatch reads the card, writes each backup, then reads the destination bytes back. A matching checksum is evidence that those bytes matched when they were checked; a copy finishing or a filename appearing isn't enough.

- **Quick** copies and checks sizes. It doesn't verify contents, won't reuse a file already at a destination, and never marks the card safe to erase.
- **Standard** hashes new files while copying and reads every backup back with SHA-256. It also reads three small pieces of each new file of 8 MB or more from the card again. If they differ, the file fails as a card problem: keep the card. Existing files are checked against a fresh source read before reuse.
- **Thorough** also reads the source again, using SHA-256 and MD5 to check for changes during the transfer.
- **Paranoid** adds a byte-by-byte comparison with the source as well as SHA-256.

Choose the mode on the main screen or in **Settings → Transfers**. It is one setting, and Check uses it too when it compares two folders. Standard is right for most people. A small picture in Settings shows what the chosen mode reads on the card and on each backup.

For new copies, Standard verifies the backup against the bytes obtained during the copy read. If that read returns wrong bytes consistently to the copy and hash, its destination readback can still match. The three small pieces are a sample, so a bad read elsewhere in the file goes unseen. Thorough's separate source read and Paranoid's byte comparison can reveal differing reads; neither can prove what the camera originally wrote or rule out a fault that returns the same wrong bytes every time. A verified backup and a healthy source card are separate questions.

An existing file is reused only after the selected verification checks establish that it matches. Conflicting files are never overwritten. A failed, cancelled or interrupted attempt keeps its partial results and stays unsafe. A retry is a new attempt, not permission to trust the old one.

On FAT and exFAT, a partial clip can have its usual filename. Check **History** before handing off the drive. If the transfer stopped, keep the card and use a fresh backup folder. The `BITMATCH_TRANSFER_STATUS_<UUID>.txt` file in the old folder records that attempt. Its presence alone does not mean the backup passed.

If a new copy has the wrong checksum, BitMatch tries to move it to `<name>.bitmatch-failed` in the same folder. It keeps those bytes for inspection and tries the file once more at its original path. Only a verified second copy counts as recovered. BitMatch leaves reused files alone, and a read error stops verification without renaming the file.

If the drive can’t protect an existing name during a rename, or another file already has that name, BitMatch leaves the failed copy in place. Some exFAT drives behave this way. **Keep the card.** Check the file path in History and retry into a fresh backup folder. A file at its normal name can still be incomplete or damaged.

When a backup runs out of space, that backup pauses for the rest of the attempt while the others finish, and the queue row, Review and History say so: "BMMID ran out of space · 3 files failed", with "backup out of space" on each affected row. Free space or choose another backup, then retry; the retry is a new attempt with a fresh space check.

Older History entries may not include the original selected-file plan. Their saved rows can still show which files were verified, but they cannot establish whole-card coverage or a safe-to-erase verdict. Keep the source and run a new verified transfer if you need that verdict.

“Safe to erase” requires complete verified coverage on every required backup, plus any requested handoff/report steps. Two folders on the same physical drive aren't independent backups. Quick, missing files and intentional AppleDouble exclusions cannot earn a whole-card safe verdict. Keep the source until you've reviewed the results; a successful check doesn't promise that a drive can never fail later.

PDF, CSV, JSON and ASC MHL describe the recorded work. They don't perform another verification just because you export them. Master Report summarizes saved records; **Check** looks at the media again (Quick compares only names and sizes), and **Export report** there saves a CSV or JSON list of each file and its result. Some hidden macOS files, checksum records, reports and BitMatch status files are left out. Clip pictures are optional report decoration and never proof of integrity.

## Speed

**Automatic** suits most drives. On a Mac it handles one file at a time when macOS reports the card or a backup as a spinning hard drive, so the drive reads and writes in order instead of jumping between files. Otherwise it copies up to 4 files at once and shares half your processor cores between the drives for checking. BitMatch never checks more than 16 files at once across all drives.

**Files checked at once** counts for each backup drive: backups on different drives are read back side by side, and two backups on one drive share the number. iPhone and iPad can’t see which volumes are on one drive, so there it counts for each volume. Backups that BitMatch can’t tell apart share one number. Thorough and Paranoid read the card again, so they check one file at a time on a spinning card. They do the same on a card whose type macOS doesn’t report if you set **Files checked at once** yourself.

Some USB enclosures don’t report the drive type. If a hard drive still slows down, choose **Custom** and set the numbers to 1.

iPhone and iPad can’t tell a hard drive from an SSD. There, Automatic copies up to 4 files at once. If a backup is a hard drive, choose **Custom** and set the numbers to 1.

With **Check while copying** off, BitMatch checks each backup in one pass after all its files are copied, and Settings hides **Files checked at once** because it does nothing. On a hard drive this avoids reading back while it is still writing. Quick checks no contents, so Settings hides both choices when Setup and every waiting card use Quick. A paired device shows them while any card waits. Your saved choices stay. Changes apply to the next copy.

## Finder Information

BitMatch copies what is inside each file. Finder tags, comments and custom folder icons are not copied, and they don't affect the result.

Some files on APFS or Mac OS Extended drives also have a resource fork: extra contents kept beside the file, used by some old Mac apps and by custom file icons. BitMatch doesn't copy these either. When a file has one, the file is copied and checked, the resource fork is listed as not copied, and the card is not called safe to erase.

## AppleDouble Companions

BitMatch leaves out recognized AppleDouble `._` companion files by default. These can contain resource forks and Finder metadata, so turn off **Settings → Transfers → Leave out “._” companion files** if you need to preserve them. Older versions and older History entries call this switch **Ignore AppleDouble metadata files**. An explicit saved choice is kept across launches.

Verified transfers count only selected files; recognized metadata exclusions stay in details and reports instead of adding a main-screen warning. A `._` filename alone isn't enough: unrecognized files and camera sidecars stay in the copy. If that list changes before Start, the transfer refuses to run until the source is reviewed again.

The option follows the transfer into the queue and history. When every selected file and requested handoff checks out, PDFs show the selected files with a small metadata count. Details and CSV/JSON keep the full exclusion list, and ASC MHL describes the selected destination files. **Keep the source:** “selected files verified” does not mean the whole card is backed up or safe to erase. Existing destination metadata is left alone, including companions macOS creates itself. This option doesn't repair conflicting files or filter an existing checksum inventory during Check. exFAT and FAT backups keep their own hidden companion files, so with the option off the card's `._` files usually cannot be copied there: each such row is reported as failed with "the backup keeps its own hidden companion file", and the summary says how to get the card called safe to erase, as the setting does.

**To clear a card that has these files,** turn the option off, then copy the whole card to backups formatted as APFS or Mac OS Extended. The `._` files are then copied and checked like any others. With the option on, a card that has these files is never called safe to erase. On exFAT and FAT backups they usually fail to copy, with the same result.

## Move Transfer Settings Between Devices

Use **Settings → General → Export Settings…** to save your choices for verification, ASC MHL, hidden Mac files, reports and folder names, along with your folder presets. On another Mac, iPad or iPhone, choose **Import Settings…**, review the changes, then Apply. If the file turns on Quick, the review starts with a warning: Quick never calls a card safe to erase. Cancel leaves your settings alone.

This moves options, not a job: it leaves out backup locations, camera labels, folder paths, operator, job details and saved transfers. Speed, notifications and the other settings also stay on each device. Export and import are unavailable while transfers or queued work need attention. Changing **Leave out “._” companion files** reviews the current source again before Start. Importing adds any folder presets you don't already have and keeps yours. They arrive as “Imported preset 1” and so on, and none is chosen for you.

## Optional transfer settings

In **Settings → General → Experiments**, turn on just the options you want to try. They start off, stay on this device and leave running transfers alone. When you use Remote, the Mac’s settings apply.

- **Recheck returning cards** compares a card you select with previous work and connected backups. This can read the entire card. Review missing or new files before deciding what to copy.
- **Read-ahead** starts reading the next block while the drives write the current one. Try it if the reader and drives spend time waiting for each other.
- **Adaptive writes** lets a faster drive write a few blocks ahead while a slower one catches up. All backups still need to finish and verify.

Pick at most one speed option. It applies when a new **Standard** transfer starts with two or more backups. Retries use ordinary copying. Timings depend on the reader, drives, shared connections and clip sizes. Test on media you already have backed up. Cascading transfers and partial file recovery are still under development.

On Mac, **Organize camera and sound rolls** lets you put the shoot day or department first in a Video / DIT project. **Review a project retry** reopens a failed transfer in Project media. Check the original folders and choose Start when ready.

## Check Existing Backups

Choose **Check**, then pick the folder or drive you want to check. Use **Its saved checksums** when BitMatch finds supported records, such as a BitMatch JSON report, an ASC MHL inventory or a standalone classic MHL 1.1 inventory. It reads the files again and compares them with those records; the original card does not need to be connected.

If BitMatch finds no saved inventory, choose **Choose a .md5 or .sha256 list…** to open an external GNU or BSD checksum list. Choose the media folder first. Each path in the list must be relative to that folder. A match covers only listed files. A malformed line, unsafe path, duplicate name or changed list stops the check. BitMatch never automatically switches to a loose list when other evidence fails.

**Possible moves** appears when Check finds a new file with the same nonzero size and SHA-256 as a missing one, with just one match in each direction. The original path remains missing. BitMatch never renames files or repairs a report automatically. The CSV lists them as `possible-move`, with the new and the old path.

If a clip cannot be read, Check lists it under **Couldn’t be read** and goes on with the others. The result is not a match until every file can be read. If a drive is unplugged, the check stops.

If the backup or its saved checksums change during Check, wait for any writes to finish, choose the same folder again and run **Check**. Choosing the folder again reloads the records. A successful retry is included in later checks. If an older report mixes verification and failure in one status and BitMatch cannot confirm which files to check, compare the backup with a known good copy using **Another folder**.

For ASC MHL, this checks recorded file contents, including inventories inside card subfolders. Check reads MD5, SHA-1, SHA-256, C4, XXH64, XXH3 (64-bit) and XXH128 (XXH3-128) file digests. Every recorded digest must match. The copy default stays SHA-256. When an inventory chain is present, Check also validates its supported records. Older inventories without a chain get a contents-only check. Directory hashes, recorded renames and chain of custody aren't verified. If a record is damaged or includes checksums BitMatch cannot read, Check says so instead of silently checking only part of it.

Check automatically recognizes standalone **classic MHL 1.1** inventories with UTF-8 filenames and MD5, SHA-1 or XXH64BE checksums. BitMatch reports and ASC MHL histories take priority. For a classic inventory, every recorded size and digest must match. Overlapping inventories must agree. Some writers include both `xxhash64be` and the older `xxhash64` in one file entry. Check requires them to agree byte for byte after reversing the older value’s byte order. It rejects the older tag by itself, C4-only or size-only records, history references and unsupported encodings. A recorded source volume path never redirects Check away from the folder you selected. A match covers the listed files only. It cannot establish copy history, authenticate the inventory or tell you to erase a card.

Use **Another folder** to compare two copies instead. Standard compares contents with SHA-256; Quick checks sizes only. The results separate changed files from files missing or extra in the other folder. An extra file alone does not mean the matching files are damaged. Check does not copy, delete, or repair anything.

The differences export includes filenames and paths. For a bug report without those details, use **History → Export diagnostics…** instead.

## Reports

Transfer reports record the results for each destination. PDF, CSV, and JSON exports are available on Mac, iPad, and iPhone. **Master Report** scans a selected folder or drive for saved transfer reports for a chosen day and combines them into a PDF and JSON summary. It summarizes those records; it does not re-verify the media. Use **Check** for that.

Automatic PDF, JSON and CSV transfer reports go in **Reports** on the first destination. Each eligible backup has its own portable receipt when reports are enabled. Each destination keeps its own ASC MHL record when enabled.

Master Report flags short gaps in numbered rolls in the selected reports, for example A001 followed by A003. It groups by camera, date, prefix and number width. Check the report selection and ask the crew about intentional skips. This reminder does not change verification totals or establish that footage was lost.

**Transfer details** has optional operator and notes fields. They're remembered for the next card; use **Clear details** when the job changes. On Mac it's under **Advanced**; on iPhone and iPad it has its own row in Setup. Each queued card keeps the details it had when you added it, also after you use **Settings → Reports → Clear Job Details…**. PDF, CSV and JSON carry those saved details, including exports from History. The ASC MHL record carries your name and notes too, also when reports are off. They stay out of diagnostic logs.

### Production sound report

For a transfer containing WAVE recordings, open **History → … → Export report → Sound report (CSV)…**. Connect a verified backup and keep the app open. BitMatch reads the recording back to check its SHA-256 before using its metadata. It can try another verified copy if the first is missing. The report lists each recording once and flags unreadable metadata, changed or unavailable copies, and missing checksums.

The CSV includes project, sound roll, scene, take, circled status, channels, track names, sample rate, bit depth, start samples, frame rate, timecode and notes when available. BitMatch leaves timecode blank if it cannot establish the start, rate and drop-frame setting. Audio metadata has no bearing on verification. Review filenames, notes and other production details before sharing the CSV.

## ASC MHL

ASC MHL is on by default for verified copies. It saves an inventory with each backup that someone else can use to check the copy. If the record can't be saved, the card is not called safe to erase. This may need another full read of the backup, including on exFAT; the handoff progress stays active while that happens. On supported filesystems, BitMatch can reuse the verified readback hashes after checking that the files have not changed. You can turn it off under **Advanced** when you don't need the handoff record.

If the card brings its own ASC MHL record, BitMatch adds one entry to the copy on each backup and keeps every earlier entry. It never writes to the card. First it checks each file against the card's earlier record. If a file differs or is missing, BitMatch adds nothing and tells you to keep the card. That stays with the card through later retries, even with ASC MHL turned off. In every transfer, BitMatch checks that the card still has the files its record lists. It compares file contents with the record only when ASC MHL is on. Copying the same card to the same backup folder again adds no second entry.

BitMatch can add to one complete record at the top of the card. It leaves a record inside a folder, a damaged record or one with renamed files as it is, and Setup says so before you start. If you start anyway with ASC MHL on, the transfer ends with an issue. The same goes for a record that lists `._` files while **Leave out “._” companion files** is on. BitMatch can't compare the card with a record it can't use, so look at that record before you erase the card.

If a record from an earlier attempt is in the way on the backup, **History → the transfer's details → Retry without ASC MHL** rechecks the copies without changing that record. For a project card, turn off **ASC MHL handoff record** under **Advanced** before you start the retry. The one workflow BitMatch supports (verify locally, hand over the record, receiver validates) is written down in [SUPPORTED_WORKFLOW.md](validation/ascmhl/SUPPORTED_WORKFLOW.md); there is no chain-of-custody claim. See the [scope and validation](validation/ascmhl/README.md) too.

## Photographer Jobs

Choose **Project** on Mac. BitMatch checks that it can identify the required number of separate physical backup drives. If your storage setup hides that information, review the drives before starting. On iPhone and iPad, choose **Project → Open Remote** to control the Mac. To back up directly with Files, choose **One-time**.

A wedding with two photographers, three cameras, and a pile of cards gets messy fast. Jobs keep it together. Pick a folder preset, tell BitMatch whose card it is, and keep the original card contents intact.

For example:

```text
2026-09-06_Smith-Wedding/
└── Originals/
    └── Mike/
        └── Sony-A7IV/
            └── Card-001/
                └── [original card contents]
```

The dashboard keeps track of each card and its verified backups. Reports include where everything went, card fingerprints, RAW/JPEG companion counts, warnings, and failures. A card only becomes locally safe when the required number of exact local copies has been verified.

<a id="optional-sftp-backup--mac"></a>

## Server uploads

Versions up to 0.3.3 offered off-site uploads to your own server over SFTP. They have been removed. Earlier uploads may never have finished, so **don't count on them as a backup**.

If you saved a server, its name, address, port, user name and folder are still on this device. BitMatch doesn't use them. It never saved a password or key.

No app analytics uploads.

## Before You Trust It With Your Footage

BitMatch reads the source without writing to it and never overwrites existing destination files. Checksum modes reuse an existing file only after verifying that it matches. On exFAT and FAT, an unfinished copy keeps its partial bytes under a name ending in `.bitmatch-failed`, beside a visible incomplete-transfer warning, and Retry copies the clip again. If BitMatch quit or the backup was disconnected, the partial file may still have the clip’s usual name.

Source scanning rejects unreadable metadata, unsafe paths, and portable filename collisions. BitMatch preserves hidden files and empty folders, subject to the metadata settings and designated macOS metadata folders at a volume root. It never follows symbolic links in the source tree. It reports links and other unsupported entries as failures. Verification rejects files that change size or identity while being read. Completion screens and reports count failures and sidecars too.

**This is beta software from a one-person project.** I have not tested every camera, drive, filesystem, hub, or OS combination. Try it with disposable files before using it on a job. Keep the source card until every required backup finishes cleanly and you've checked the report. Keep another independent copy of anything you can't replace.

There are automated tests for changing source files, truncated reads, destination conflicts, cancellation, large manifests, and transfer faults. That doesn't mean every drive and hub has been tested. The [validation status](HARDWARE_COMPATIBILITY.md) shows what we actually ran, including failures and things we couldn't test. If you want to help, follow the [hardware testing procedure](HARDWARE_TESTING.md) and send a [hardware test report](https://github.com/BitmatchApp/Bitmatch/issues/new?template=hardware-test.yml).

Found a problem? Follow the [diagnostics guide](DIAGNOSTICS.md), include the exact error, and say whether you were using Copy & Verify or Check. Include your app and OS versions (on iPhone and iPad, the app version and build stand at the bottom of **Settings**), drives and filesystems, verification mode, and what you did. Strip private filenames and client info from screenshots and transfer reports before sharing them.

The [latest release notes](https://github.com/BitmatchApp/Bitmatch/releases/latest) have the current fixes, build checks, and download checksum.

## Cards and Drives

On Mac, BitMatch checks whether disk images share a host drive. Two images on one SSD count as one backup when the host can be identified. An unresolved host cannot establish independent storage. Recovery does not accept disk images as independent physical drives. Use separate physical disks for redundancy.

On Mac, select a source and backups, then expand **Drive connections** in Setup. Supported connections show the SD bus mode or a USB link speed. A slower USB link or shared bandwidth appears in the collapsed heading. If a fast SSD shows 480 Mb/s, check the cable, hub and port. The connection alone can’t identify which component sets the limit.

**Slower USB connection** means this backup previously copied faster than the current link can carry. Expand the message to compare past copies and see which cable and port speed to try. A blank history for the current link means BitMatch hasn’t measured a comparable copy yet. It never guesses USB 2 performance from a faster connection.

**Backing up to several drives?** You don’t have to run each drive alone. Open a finished transfer in History to see the average copy speed across all backups and each backup’s **Active write speed**. Each drive’s clock runs while BitMatch writes or flushes files to it. Time spent idle waiting for the card or another drive stays out. A fast SSD can show a higher speed than the job as a whole. Caching and shared bandwidth still affect the result.

On Mac, **Drive connections** remembers comparable speeds for each USB volume. It keeps single-backup copies, active writes and active writes on a known shared USB path separate. It also separates USB speeds, verification modes and average file sizes. Read the label above a speed to see which measurement is available. Recent copies carry more weight. Each average uses up to ten qualifying transfers from the last 180 days.

Only completed, verified copies qualify. BitMatch leaves out pauses, retries, reused files and samples under 32 MB or two seconds. For single-backup copies it also excludes known shared USB paths and slower USB readers. If the Mac can’t identify the volume or USB speed, that backup won’t update an average. iPhone and iPad show individual write speeds in History when measured, without the Mac’s USB comparison.

USB link speeds are hardware limits. The time remaining comes from measured copy speed. A faster link cannot guarantee faster verification. A shared USB path also tells you nothing conclusive about whether the two locations are independent backups. Unsupported connections stay hidden.

- **Sony VENICE SxS and AXS cards (Mac).** If macOS sees a connected card but cannot read it, BitMatch shows a setup notice with driver guidance when it recognizes the card. A copied folder of Sony files passing a test is not the same as testing the original card and reader; that hardware still needs its own check.
- **FAT32 backup drives.** FAT32 can't hold a file of 4 GB or more. BitMatch reports such a clip as too large for that backup, and the other backups finish. Use a drive with another format, such as exFAT.
- **exFAT backup drives.** Use the latest release: recent updates fixed copy publication and ASC MHL handoff on exFAT. macOS can also create hidden companion files on these drives. If an existing companion differs from the source, BitMatch refuses to overwrite it and explains the conflict. Keep the source and review the results.
- **Your Mac's startup disk.** A folder on it, for example in your home folder, is a valid backup. The disk itself and macOS system volumes (including Recovery) are not, and BitMatch says why. BitMatch never adds a drive like that by itself.
- **iPad and iPhone.** Pick folders through Files and keep BitMatch open during transfers. Cloud files must be downloaded locally first. Automated tests and simulator builds cover the shared workflow, but physical-device storage and backgrounding still need testing.

## Who It's For

YouTube creators, short film folks, wedding and event photographers, web commercials, Instagram ads, anyone who wants verified backups without another subscription.

Not for big budget shows or union shoots with a full DIT cart.

## Building and Tests

Use Xcode 26.3 or newer, with SDKs for the supported targets. See the [development guide](DEVELOPMENT.md) for toolchain, simulator, and local test setup.

1. Clone this repository and open `BitMatch.xcodeproj`.
2. Pick `BitMatch` for Mac or `BitMatch-iPad` for iPad or iPhone.
3. For an iPad or iPhone device build, set your development team in Signing & Capabilities.
4. Build and run.

Run tests from the repository root:

```bash
bash test.sh engine-test    # shared transfer engine tests
bash test.sh mac-test       # macOS unit and integration tests
bash test.sh mac-build      # macOS Debug build
bash test.sh ipad-build     # iPad simulator Debug build
bash test.sh ipad-test      # requires IOS_SIMULATOR_DESTINATION
bash test.sh release-builds # macOS and iPad Release builds
```

Run the relevant tests locally before submitting changes. Shared-code changes need `mac-test` and `ipad-build`; changes to the engine also need `engine-test`. Keep test failures and skipped hardware checks separate from passing results.

## FAQ

**Will it work with my camera?** Probably. I personally shoot Sony, so that's the path I've beaten on. Detection for the other brands is in there, but that isn't the same as testing every camera. Open an issue if yours gives you trouble.

**Does it work on iPad and iPhone?** Yes. [Join the TestFlight alpha](https://testflight.apple.com/join/eYvCADyn) on iOS or iPadOS 18.5 or later. For a local copy, select the card and backups through Files and keep BitMatch open. In [Remote](#use-an-ipad-or-iphone-as-a-mac-remote), the Mac runs the transfer.

**Why open source?** So you can trust it. The code is here. Read it before you trust your footage to it.

**Where are the software licenses?** Open **Help → Software Licenses** on Mac or **Settings → Help → Software licenses** on iPhone and iPad. Select a component to read its full notice offline. You can also read the [MIT license](../LICENSE) here.

## Clip pictures in PDFs, and History

Turn on **Settings → Reports → Include clip pictures in PDFs** to add small pictures to new PDF reports. It starts off. The pictures come from verified backup files after transfer verification. Quick doesn't check clips, so the switch is off there and your choice stays saved. A report shows up to 200 clip pictures and stops looking for more after 30 seconds. MOV, MP4, M4V and ProRes in MXF are supported when Apple's decoder can read them. Other MXF recordings have no picture. Proprietary or unreadable clips remain in the file list without one.

In **History**, expand a transfer and choose **Export report → PDF report** or **PDF with clip pictures**. The original card does not need to be connected. Clip pictures need an accessible original backup location whose saved folder identity still matches. Missing or changed-size backup files are skipped. The report retains the saved outcome and says that no new verification was performed; a picture shows backup contents at report time, not proof that the backup is still unchanged. If BitMatch has since found that the card or a backup changed, the PDF, CSV and JSON say so and tell you to keep the card.

BitMatch makes the pictures one at a time, limited to 200 clips and a 30-second collection budget, with a two-second wait per clip. Pictures are at most 256 × 144 pixels and 64 KB each. There is no lasting picture cache, and pictures are never added to diagnostic exports. Cancellation stops the report request; missing pictures do not change verification or card safety.
