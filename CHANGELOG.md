# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

## [0.3.5] - 2026-12-31

- Mac 0.3.5 (41) and iPhone/iPad TestFlight 0.3.1 (41).
- iPhone and iPad: Remote can look through the Mac's folders. **Choose source…** and **Add backup…** open the Mac's connected drives and shared folders, so you no longer have to go to the Mac to pick a card or a backup folder. Needs this version on both devices.
- Mac: **Settings → Connections** has **Shared folders**, for folders on the Mac itself that paired devices may choose from, and **Keep this Mac awake while Remote is on**, which is off unless you turn it on.
- iPhone and iPad: If the Mac was left on Check or Master Report, Remote shows **Switch to Copy & Verify**. Until now every action was refused.
- iPhone and iPad: When a copy ends, Remote shows **Safe to erase** and the eject button right away. You had to choose the card again first. Needs this version on both devices.
- Mac: Turning Remote on asks for drive access if BitMatch doesn't have it yet. **Settings → Connections** says so while it is missing, because paired devices can't see any drives until then.
- Remote: Every backup folder is listed with its drive's name.
- If a chosen card or backup drive is not connected, BitMatch names the drive. It said that the folder "couldn't be opened because there is no such file."
- Remote: When a project copy cannot start, the iPhone or iPad says why. It waited until someone clicked OK on the Mac.
- When two backup folders share a name, a message about space or access says which drive it means.
- The copy time left goes away once every file is copied and only checking is left.
- **Settings → General → Experiments** has three more choices. All are off unless you turn them on. **Independent writers** lets a faster drive keep going while a slower one catches up. **Cascading transfers** copies from a verified first backup to the others. **Partial file recovery** can carry on with a clip that was half copied to an exFAT or FAT first backup, in new folders. Try them on footage that is already backed up. They have been tested on a real SD card and on disk images whose drives and power were cut, and not yet with every kind of drive.

## [0.3.4] - 2026-12-26

- Mac 0.3.4 (40) and iPhone/iPad TestFlight 0.3.1 (40).
- When a card is pulled out during a copy and connected again, its row says so and shows **Retry**. You no longer have to open the review first. On the Mac the button is also in the bar at the bottom while the list is out of view. If anything else went wrong with that copy, the row still says **Review**. The card stays "Keep the card" until every file is verified.
- When a card is pulled out, BitMatch says that it was disconnected and to reconnect it. It could show an error number instead.
- On exFAT and FAT backups, a file that was half copied when the card or drive dropped out no longer blocks **Retry**. BitMatch renames it so it ends in `.bitmatch-failed`, and never deletes it.
- Speed and time left follow the last 30 seconds of the copy, so a slow drive no longer makes the time left jump or run far too long.
- Mac: The note that a connected card can't be read waits two seconds and ignores disk images. It could flash on screen for a moment.
- Saving an ASC MHL record no longer waits for the network to answer with this device's name.
- The green ring beside a verified card is always complete. It stayed almost empty when the copy ended while another app was in front.
- If a clip was not backed up because the card came out or a backup failed, and it is no longer on the card when you retry, BitMatch names it and says to keep the card.
- A `.DS_Store` file on a card that came out no longer keeps a complete retry from being safe to erase.
- A `.DS_Store` file that BitMatch skipped is no longer listed as a clip that failed.
- On exFAT and FAT cards, the `._.DS_Store` file that macOS keeps beside a `.DS_Store` no longer keeps the card from being safe to erase. BitMatch skips it together with that file. The `._` files of clips count as before.
- Mac: Saving a Master Report no longer replaces another JSON file with the same name.
- If a drive fails while BitMatch adds its entry to a card's ASC MHL record, the new entry is no longer removed when the record may already list it.
- Mac: Opening History while it shows a long message no longer stretches the window far below the screen.
- Mac: Scrolled content ends below the toolbar. It could slide under the window buttons.
- Settings are easier to read. The Mac has five pages instead of seven, and iPhone and iPad have a list with four pages. A picture shows what each verification mode reads, folder names are chosen by example, and a switch that can keep a card from being called safe to erase says so beside it. A control that is off says why. Your saved choices stay as they are.
- Mac: Where the settings went. **Verification**, with ASC MHL and the number of files copied and checked at once, is in **Transfers**. So are the hidden Mac files and what happens after a card is verified, which were in General, and **ParaShoot**. **Cameras** is now **Cards**, together with adding new cards to the queue. **Remote** is now **Connections**. The numbers are under **Speed**, when you choose **Custom**.
- Three camera controls are gone: **Auto-number if folder exists**, and on the Mac **Show a notification** for a detected card and **Rescan Now**. BitMatch always adds a number when a one-time card’s folder already exists. A connected card still shows in Setup.
- Moving settings to another device says what is exported and what stays. Folder recipes are now called folder presets everywhere, and imported ones are named “Imported preset 1” and so on. Presets you imported before keep their names. An export that fails no longer talks about importing.
- A setting that is off for a while says what it waits for: the current copy or check, the queue, or the end of an edit. The Mac says why **Check Now** is off while BitMatch works.
- Clip pictures have one name everywhere. History and the PDF called them clip previews. Quick locks the clip picture switch and says why. Settings also says that notes and your name are saved in the ASC MHL record.
- **Speed** hides choices that do nothing: **Files checked at once** when **Check while copying** is off, and both when Setup and every waiting card use Quick. Your numbers stay saved.
- iPhone and iPad: The two screen switches work at once, also during a copy. The screen also stays awake between two cards of a running queue. With **Keep screen awake while BitMatch works** off, Settings says that iOS may pause the copy if the screen locks.
- iPhone and iPad: Settings shows the version and build under **Help**. Its switches are blue, because green means that a card is safe to erase. At large text sizes the names for a report stand under their titles.
- Mac: The explanations in Settings are larger, text fields line up with their titles, and **Set Up ParaShoot** is a normal button. Voice Control knows more controls by the words on screen.
- Settings says that Standard is right for most people, what the camera label in a folder name is, when a new card is chosen or queued, and that freezes are saved with crash details. The ParaShoot steps say where to turn it on, and the status says to open ParaShoot before you copy. VoiceOver reads that status aloud after **Check Again**.
- When an imported settings file turns on Quick, the review says so first, above the list of changes. If the import fails, the reason shows without scrolling and VoiceOver reads it.
- When a card's `._` companion files can't be copied to an exFAT or FAT backup, the result now says how to get the card called safe to erase: copy it to APFS or Mac OS Extended backups with **Leave out “._” companion files** turned off. It used to say to turn the setting on, which never makes such a card safe to erase.
- Settings says under **Leave out “._” companion files** how to get a card with such files called safe to erase. The warning sign shows only when the chosen card has some.
- After an interrupted settings import, BitMatch says that it may be only partly applied. It used to say that the import was not applied, which could be wrong. Importing the file again clears the warning, even when your settings already match it.
- Mac: Settings and the question about a new device say that a paired iPad or iPhone can also eject cards and see this Mac's history and reports.
- iPhone and iPad can fill in all the names that go into a report. Clearing job details asks first and keeps your operator name. Cards already in the queue keep their details, and Settings says so. When job details are set, Setup says so.
- With **Each card in a queue finishes** on, a queued card copied with Quick gets its notice too. It says not to erase the card.
- On a paired iPad or iPhone, **Mac transfer settings** says how to get a card with `._` companion files called safe to erase, why Quick has no ASC MHL record and no clip pictures, and why the settings are off while the Mac works. A choice that does nothing at the moment is off or hidden. The Mac keeps what you chose.
- Mac: The new-device code has a sheet of its own. Closing it ends the code. When the network keeps devices from using the code, the sheet says why.
- Pairing calls the code a code on every device, and the Mac says how to pair a removed device again.
- Mac: Editing a waiting card while Settings is open no longer stops BitMatch from noticing new cards.
- Opening an old result while Settings is open no longer saves that result's verification mode as your own.
- A card that changed after its copy also loses its good word in Setup and in the project's list.
- The backups you choose while a card copies are remembered.
- A copying row keeps BitMatch's blue, whatever accent colour the Mac uses. On a MacBook, the note about staying awake also says to keep the lid open.
- Mac: Escape in the question about stopping a copy means Keep Copying.
- Server uploads (SFTP) leave the app on Mac, iPhone and iPad. Earlier uploads may never have finished, so don’t count on them as a backup. If you had set one up, BitMatch tells you once. An old upload that never finished now says so in one plain line, on screen and in reports, and does not change whether a card is safe to erase. What you saved about a server stays on your device, unused.
- Mac: Opening BitMatch no longer brings back an old project because of an unfinished server upload, and no longer clears the message about an interrupted card.
- Settings and job details you change while a card copies are saved. They were lost after a restart. Editing a waiting card no longer saves that card's values over your own.
- Check can export a report every time, not only when it finds differences. The CSV and JSON list each file and its result, for two folders or for saved checksums, except some hidden macOS files, checksum records, reports and BitMatch status files. After a Quick check they say that file contents were not verified. A possible move shows the new and the old path. CSV cells are now quoted only when needed.
- The Check report names the folder that has a file the other one lacks. Until now it said "source" and "destination" the wrong way round, so a clip missing from the backup looked like an extra file on it. The JSON keys `onlyInSource` and `onlyInDestination` are now `onlyInLeft` and `onlyInRight`, beside the `left` and `right` folder names.
- Comparing two folders in Check gives the same result whichever box each folder is in. It could say "Folders match" when hidden files or checksum records from the card were missing on the backup, or call a good backup different. Hidden Mac files and BitMatch's own checksum records that only one folder has are now listed and are not a difference, unless a `._` file holds a resource fork with contents. If the only extra is another tool's checksum record at the top of one folder, Check names it and says that all other files match, also when that tool adds it during the check.
- When a drive holds several cards, Check no longer stops at the first BitMatch report. Files the report does not list are checked against the ASC MHL or classic MHL records on the drive, except files that computers make for themselves. A `._` file that holds a resource fork with contents is checked too. Until now a clip lost from another card could go unnoticed. If such a record cannot be used, Check names it and says that some files were not checked, unless every file the record names was checked anyway. Without a report, Check still uses the ASC MHL records first, and now names a classic MHL that lists other files.
- Comparing two folders in Check now reads the `._` files both have. They were skipped, yet the result said every file matched. A `._` file that is not one of macOS's own counts like any other file. If one of macOS's own differs, it is listed and is not a difference, unless it holds a resource fork with contents. If macOS rewrites or removes one of its own during the check, the check goes on.
- An ASC MHL record that BitMatch could not finish, for example on an exFAT drive that was unplugged, no longer blocks Check for the whole drive. The other files are still checked. If the record can still be read and every file in it is checked anyway, for example after a retry without ASC MHL, the result can be a match. Otherwise Check names the `ascmhl` folder and says that some files were not checked.
- A BitMatch report that was cut short, for example when a drive was unplugged, no longer blocks Check for the whole drive. Check names it, checks everything else and does not call the result a match.
- A report from BitMatch 0.1.0 to 0.1.4, which saved no checksums, no longer makes Check say that the saved checksums are damaged. If it lists a file that no other record covers, Check names the report and does not call the result a match.
- A file name with an unusual line break in it no longer makes Check say that the saved checksums are damaged.
- One clip that cannot be read no longer ends a check, whether against another folder or saved checksums. BitMatch lists it under "Couldn’t be read", checks the other files and does not call the result a match. If the drive is gone, the check still stops.
- When Check cannot read a clip, it names the clip. It could say that the saved checksums were damaged, also when the drive was unplugged.
- In Check, choosing the same second folder again clears the old result, as it already did for the first folder.
- History, Recent transfers and **Mac transfer history** on a paired iPhone or iPad say to keep the card if BitMatch has since found that the card or a backup changed. They still showed a green "Verified at transfer".
- A PDF, CSV or JSON exported later, from the queue, History or a paired device, now says to keep the card if BitMatch has since found that the card or a backup changed. It remembers this after **Clear finished** and a restart. On the Mac this includes a connected drive it could no longer read. Until now the CSV and JSON could still say "Safe to erase".
- The Master Report now says "Keep the card" for a card that this device found changed after its transfer, and no longer counts it as verified. The same goes for a changed backup. A report that is open or being made changes too.
- BitMatch announces a finished card only after its last check of it has ended. If a file on the card or a backup changed, the notice says to keep the card, and the Mac plays its attention sound.
- A clip too large for a backup's format, such as 4 GB or more on FAT32, now gets its own explanation instead of advice to check the drive's connection. The other backups finish.
- BitMatch no longer accepts a cloud drive that is mounted like a disk as a backup. Its files can wait on this Mac before they upload, so a card could have been called safe to erase too early. Drives, disk images and network shares work as before.
- With **Check while copying** off, a backup file BitMatch refused to overwrite is left exactly as it was. It could be renamed and copied over.
- A card that cannot be read stays marked as a card problem in every verification mode, and the results say when a backup could not be opened or written. Retrying after a backup dropped out no longer leaves the card flagged when that backup explains the failure. If another backup already got its ASC MHL record in the first attempt, that record stands when it lists exactly the same files and every checksum in it matches, and the card can be safe to erase. BitMatch never changes it. A record of other files still ends in an ASC MHL issue that says how to finish.
- After a failed check, BitMatch renames and re-copies only a file it wrote itself, recognized by its file number and creation date. If another app replaced the file, BitMatch leaves it alone and the row fails. On FAT32, a replacement within the same second may not be noticed.
- A difference found just before a transfer is stopped is kept, so a later retry still knows about it.
- Before a check, BitMatch asks macOS to clear the file from memory, so a file another app just opened is read from the drive again. This matters most for files already on a backup and for Check. Some drives and network shares may not allow it, and a drive's own internal cache is outside BitMatch's control.
- Thorough and Paranoid compare their reads of the card. If they differ, the file fails as a card problem and BitMatch says to keep the card. It could show as a repaired backup. The same applies when the card reads differently during an automatic re-copy.
- Standard reads three small pieces of each new file of 8 MB or more from the card a second time. If they differ, the file fails as a card problem. This is a sample. Thorough still reads the whole card twice.
- BitMatch recognizes CODEX HDE volumes (ARRI cards shown a second time as "_hde") and stops before copying, with a note to choose the original card volume. Those files are made while they are read, so every one would have failed and the card would have been blamed. This follows CODEX's documentation and has not been tried with a real HDE volume.
- When a card brings its own ASC MHL record, BitMatch now adds an entry to the copy on each backup and keeps every earlier entry. It checks each file against the card's earlier record first, whichever checksum that used. If a file differs or is missing, nothing is added, and BitMatch says to keep the card. That stays with the card through later retries, even with ASC MHL turned off, and also if you stop the transfer or another file fails. Every transfer checks that the card still has the files its record lists, whether ASC MHL is on or off. Files the settings leave out, and files that Finder, Windows or Linux make for themselves, don't count as missing. When BitMatch can't use the record, it says the card was not compared with it. Copying the same card again adds no second entry, and an entry cut off by a crash or an unplugged drive is cleaned up and recorded again the next time. Until now the transfer ended with an error even though every file was verified. Records inside a folder, or with renamed files, are not supported yet, and Setup says so before you start.
- Mac: Automatic eject works whichever screen is open. When a card is safe to erase, it checks the card and backups again and tries once, unless another queued transfer still needs the card.
- While you edit a waiting card, the settings for clip pictures, hidden Mac files, folder naming and choosing a plugged-in card are off, because a change there would be undone when the edit ends. **Clear Job Details** is off too.
- A camera model name that BitMatch filled in is replaced when the next card comes from another camera, also when an older version saved it. The card you have chosen still gets its camera name after you edit another waiting card.
- A card added while a queued card is copying follows **Leave out Finder view files**. With the setting off, its `.DS_Store` files were still left out.
- After you retry a project card, the next one-time card uses your usual choices again. It could be filed in that project's folder, with that project's report details. If you change one choice during the retry, that change stays and the others still come back.
- Mac: Fixed a crash that some drives with unusual device numbers could cause.
- If one retry finds that the card changed or can't be read, even in its last check, retrying the first attempt again also says to keep the card. It could say "Safe to erase".
- Adding a card again after BitMatch could not read it, or after a copy did not match, also says to keep the card. It could say "Safe to erase" and hide the failed attempt. A card that was formatted and used again is not held back, and neither is one that only got a new file during the copy.
- iPhone and iPad: another partition of the source card is refused as a backup, as on the Mac, when the system names the disk behind it.
- Project reports no longer say "Locally Safe" when only a folder of the card was copied.
- Check shows when it was done. Its result goes away when a checked card or drive is removed or swapped, or when a transfer copies to it. "Folders match" could stay on screen for another card with the same name. An iPhone or iPad looks for this when you come back to BitMatch. If a card or drive leaves just as the check ends, Check says so and gives no result.
- Setup counts a chosen card again when you come back to BitMatch, so "Backed up before" goes away if clips were added. It also lists the `._` files to leave out again, so a new one does not stop the copy at the start. On a Mac it does this when that line is showing.
- Setup no longer says "Backed up before" for a card that History says to keep because of an earlier attempt.
- A result in Check keeps the age it had when the folder was checked. Left open for days, it could say "4 days after copying" for a check done on the first day.
- Mac: A camera card or camera SSD of 1 TB or more is listed as a card, not as a backup drive, when the camera's own folders or clips, and no other folders, are at its top level. A paired iPhone or iPad offered it as a backup, and it could not be sent to ParaShoot.
- Mac: A drive that History lists as a backup is never sent to ParaShoot. A copied camera folder at its top level could make it look like a card.
- A Quick copy whose report could not be finished asks for review and pauses the queue. It could look like a clean copy.
- Mac: "Safe to erase" no longer stays when another computer changes or deletes a backup on a network share. BitMatch looks again when you return to it, and otherwise after five minutes and then less and less often, so a sleeping server is seldom woken. If the server does not answer, for example just after the Mac wakes, BitMatch tries again for about a minute. Then the row says it is not connected.
- When `._` files are left out, BitMatch also checks the card and backups once more before it says "Selected files verified".
- Mac: A change to the card or a backup in the last moment of a transfer, while BitMatch checks it once more and saves the result, is noticed.
- Connecting or ejecting another drive just after you choose Start no longer stops the start with "The selection changed". If a project card cannot start because the selection did change, BitMatch says so.
- Stop always stops the transfer. Pressed in the first moment, it could be missed and the whole card was copied.
- A waiting card that the saved queue lost, for example in a crash, is back in the queue when you reopen BitMatch. It was hidden, and could block **Retry** and **Eject** for other cards.
- When a transfer could not start because of a backup, a later retry that verifies every file can say "Safe to erase". It always said to keep the card.
- When a backup disconnected, or a file on it changed, at the very end of a transfer, after every file was verified, a later retry that verifies every file can say "Safe to erase", unless BitMatch saw at that moment that the card had changed too.
- If BitMatch cannot save its list of planned files at the start of a transfer, for example because the Mac is full, it tries again during the copy. One failed save no longer ends a verified transfer with "Keep the card".
- When a folder can't be made on one backup, only the files in it fail there. If the folder is empty, that backup is not called complete. Until now the whole transfer was discarded, including the backups that were fine.
- On APFS and HFS+ backups, BitMatch asks the drive to save the last file name before it says a card is safe to erase. Unplugging at that moment could lose the name.
- Two backup folders on the same drive must now fit there together. Each was checked on its own, so the drive could fill up during the copy. This includes separate volumes that share one drive's free space.
- When making the ASC MHL record finds a copy that changed, that file now shows as failed on that backup. Until now it still showed as verified, though the card was never called safe to erase.
- A file with a resource fork (extra contents some old Mac apps and custom file icons use) on an APFS or Mac OS Extended drive now keeps the source from being called safe to erase, because BitMatch doesn't copy that part. Finder tags, comments and folder icons are not copied either, and don't affect the result. Check lists a resource fork among the items it could not compare, and does not call the folders a match.
- Reports can be saved when the first backup is a network (SMB) share. Such a share can refuse the kind of rename BitMatch uses to put a report in place, and the card then never became safe to erase. BitMatch now writes the report to a new name instead, and still never replaces a file.
- An empty file on an exFAT card or backup whose file number changes on its own no longer makes BitMatch say it changed, neither while the copies are verified, nor at the end, nor later, nor in Check. Its size, dates and drive must still be the same.
- If that happens to an empty file on a backup before the last check of the copy, BitMatch reads the file again, now also for new files, in Thorough and Paranoid, and on iPhone and iPad.
- Other accounts on a Mac can open copied clips on APFS and Mac OS Extended drives. Until now only the account that made the copy could. Clips already copied keep their permissions.
- BitMatch asks the drive to save the finished reports before it says they are saved. Unplugging right away could lose them.
- A folder with a custom Finder icon no longer stops the ASC MHL record, which kept the card from ever being safe to erase. The icon file is listed like every other file.
- iPad: BitMatch now uses one window. A second window showed no history or queue, and cancelling a check there could stop a copy in the first. Split View beside other apps works as before.
- iPhone and iPad: If iOS closes BitMatch's window in the background during a copy, the copy, queue and history are still there when you return.
- Remote: Start says to review, skip or remove the paused card first when the Mac's queue is stopped at a problem. Until now it added the card without copying it, and only said to check the Mac.
- iPhone and iPad: In an open History entry, only the button itself starts "Retry without ASC MHL" or "Mark reports as handled". A tap on the text around it could do so.
- iPhone and iPad: When BitMatch refuses a card or backup folder, the reason also appears if the Files picker is still closing. It could be lost.
- iPhone and iPad: Remote names the card that is safe to erase, and shows it with that card. "Safe to erase" and "Eject card" stood without a name under the progress of another card.
- iPhone and iPad: If you leave BitMatch again while the same card copies, iOS gives it a short time to keep working again, and BitMatch warns again when that runs low. Once the time had run out, it got none for the rest of that card, and it warned only once per card. A paused copy no longer gets this warning.
- iPhone and iPad with iOS 26 or later: If iOS ends the longer background time it gave a copy, or you press Stop on its banner while BitMatch is in the background, the copy pauses and a notice says so. Tap Resume in BitMatch to continue. While BitMatch writes ASC MHL records or reports it cannot pause, so the notice says the copy is not finished. Until now it just stopped without a word. On earlier versions, or when iOS gives no longer time, the copy is not paused: BitMatch warns when the short time runs low, and the copy continues when you return.
- Mac: Notifications now arrive when the BitMatch window is closed or minimized during a copy.
- The offer to turn on notifications now appears beside the first result. It was hidden until you set up another card. BitMatch asks once.
- Mac: When **Add it to the queue while copying** is on and BitMatch cannot add a card you plug in, it now says so in the window and in a notification. If drive checks are busy, it first tries again for a few seconds.
- Mac: A card already waiting in the queue is no longer chosen again when it reconnects. Start could copy it twice.
- A camera name that BitMatch guessed no longer replaces a camera label you typed when that camera's next card is chosen. A label typed for one camera still gives way when you choose a card from another camera that BitMatch named before.
- Project setup no longer says a card "appears to have already been ingested" when the earlier attempt failed, was cancelled or never started. It says the card was not confirmed safe, and so does the report.
- That note about an earlier card leaves the screen when you choose another card or cancel the setup.
- A project made after a restart, or after **Show earlier ingest**, shows its own cards again. Setup could name the earlier project and list its cards instead. The list now says which project it shows.
- BitMatch no longer freezes when a card starts while another card in the queue uses a network drive that has stopped answering. The start itself still waits for that drive.
- Removing a waiting retry from the queue, or changing it to another card at the same path, puts the first card's failed attempt back in the queue. The card vanished from the queue, which could then say that every card was safe to erase.
- When **Check a backup** finds a file that changed, is gone or can't be read, BitMatch remembers it. The queue, exported reports and Setup then no longer vouch for that transfer. It was forgotten when you closed the window. A drive that is unplugged during the check, or a file that another app only touched, changes nothing.
- The notification "A001 is safe to erase" is removed when a card with that name, or the same card, is copied again, when you clear the card from the list or start a new transfer, or when BitMatch finds that the card or a backup changed or can no longer check it. It stayed in Notification Center beside a card with new clips, even if the new copy failed. Warnings stay.
- A card that is waiting or being copied can no longer be a backup for another card, and a drive or folder the queue is still backing up to can't be chosen as the next card or retried. The only copy of one card could have been on another card that was about to be erased. BitMatch checks this when you choose, and checks the backups again before each copy starts. Separate folders on a drive that is not a camera card still work in one queue, such as card to SSD and another folder on that SSD to a RAID. A drive of up to 512 GB that could be a card counts as one; clips that BitMatch copied to it don't make it one. If you move a drive ahead of a card that is still to be copied onto it, the queue stops and asks you to move that card up.
- A card added during a copy gets its own list of `._` files to leave out. It could take over the list of the card being copied, and then it failed with nothing copied, also after **Retry**. A retry now makes the list again.
- iPhone and iPad: **Add card** uses the folder naming and report details of the queue. It took whatever Setup showed for another card. The added card also starts if the last copy ends while it is being read. It could stay waiting.
- A card added during a copy gets the name of its own camera. If BitMatch had filled in the camera name, the new card was filed under the first card's camera. If the first card had no name, the new one got none either. For a name you typed, the rule is the same as in Setup: it stays, unless you or BitMatch already named the new card's camera.
- Mac: With **Add it to the queue while copying** on, only a card you plug in during the copy is added. Cards that were already connected, such as finished ones, and the card you have chosen in Setup are left alone.
- Switching between One-time and Project while you edit a waiting card ends the edit like **Cancel** and puts back the card you had chosen. The waiting card stayed in Setup as a new card and could be copied twice. A card that is already waiting can't be added again.
- Switching to Check just after you choose Start on a project card no longer hides the copy. Quit did not ask first, no notice came when the card was done, and **Pause** did nothing. The tabs are now locked as soon as you choose Start, as they were during a copy.
- iPhone and iPad: Closing Transfers right after **Add card** no longer drops the card. If the card can't be added, the list says why the next time you open it.
- A check can no longer start while a queued card is being prepared. The queue then stood still, and the check could not be stopped.
- Mac: **Stop and Quit** asks again if the queue went on to the next card while the question was open. It did nothing.
- Mac: The question "Cancel this transfer?" from the menu closes when that card ends. It stayed open over the next card, and its button did nothing.
- **Retry** in History copies only that card. It also started every waiting card that nobody had started, and the retried card came last. A card you add meanwhile is copied too, and **Resume queue** goes on with only these cards. A retry in a queue you started still goes on with the queue.
- When the queue stops before the next card, because that card is being edited, a project card is prepared or the drives are busy, BitMatch sends a notice, and the Mac plays its attention sound. Until now only a line in the queue said so. The switch for these notices is now called **A card or the queue needs attention**.
- When a result cannot be saved to History, or a backup folder is refused at the last moment, BitMatch sends the usual notice to keep the card. It only showed this in the queue. If the card is copied again, its new result gets its own notice.
- While BitMatch verifies several backups, the card's row says how many. It always named the first one, so someone could unplug another that was still in use.
- If no file could be copied to one of the backups, its line says "Problem" while the others go on. It said "Verifying" with a full file count.
- After you cancel a transfer, BitMatch says "Stopping" until it has ended, also on a paired iPhone or iPad. It still showed "Copying" with the old speed and time left, and the paired device said "Preparing".
- While a waiting card is being edited on the Mac, a paired iPhone or iPad can no longer choose a card, backups or a project, change options, queue or start. It could save or end the half-finished edit. It says to finish the edit on the Mac first.
- When several cards wait for the same backup and may not fit on it together, Setup says so beside Start. Each card was only checked alone, so the last one could fail hours later. You can still start.

## [0.3.3] - 2026-12-20

- Mac 0.3.3 (39) and iPhone/iPad TestFlight 0.3.1 (38) preserve failure details across interrupted transfers, retries and drive reconnections.
- Recognized audio and video files with zero bytes trigger a warning even when the backup matches.
- Settings → Experiments offers returning-card checks on all devices. Mac also offers project retry review and folder organization by day or department.
- Check reads more classic MHL 1.1 lists automatically. It checks paired XXH64 values for agreement and rejects ambiguous file names across inventories.
- Adaptive writes and read-ahead are optional for new Standard transfers to multiple backups. If a backup cannot open, the remaining drives use ordinary copying and its usual worker count.
- The Mac History search hint fits narrow windows and keeps the full search description for VoiceOver.

## [0.3.2] - 2026-12-14

- The Mac Dock keeps a warning for an unresolved transfer when a later card has the same name. Reviewing the warning or resolving the original attempt clears it.
- The Mac disk image opens to a drag-to-install window with a shortcut to Applications.
- Set up another card while the current transfer runs. Tap the bottom progress bar on iPhone or iPad to open the queue. The iPhone title opens the task menu, and iPad offers a full-screen cart display in Remote.
- History keeps the original checksum warning if an automatic re-copy stops. The Mac Dock follows the live card verdict on every tab. Ejecting a verified card keeps the result on record without claiming the card is still safe to erase.
- A mobile transfer error can finish saving while another sheet is open. Partial copies and incomplete reports explain what still needs checking.
- Project checks for separate backup drives before starting. On iPhone and iPad, use Remote for a Mac project or One-time for a local backup.

## [0.3.1] - 2026-12-13

- The queue counts verified selections by transfer. Exported SHA-256 manifests work with strict shasum checks without a blank-line warning.
- Remote now lives alongside Copy & Verify, Check and Master Report. On iPhone or a narrow iPad, tap the task name to find it. A paired device can reopen directly in Remote. Close returns to your local setup.
- A new BitMatch icon brings the same folded checkmark to Mac, iPhone and iPad.

- When copying or verifying goes quiet for 30 seconds, BitMatch hides the speed and time estimate until progress resumes. Expanded progress can also flag a sustained drop in one backup’s write rate.
- If a failed copy or conflicting file occupies the original name, History explains where to start a new transfer. Retry in the original folders requires review. Remote also checks for a retry already in the queue.
- History can recover some unreadable results after you approve a local archive. Reopen BitMatch to review affected transfers as interrupted and verify the backups again.
- Remote shows the network in use and asks for a fresh connection check when it changes. A wired connection may be USB networking or an Ethernet adapter.
- Expanded progress keeps file counts and copy estimates readable in narrow windows and at larger text sizes. Card names keep their reel suffixes, and matching drive names get backup numbers in setup order.
- Pausing a transfer updates the queue and the backup rows together. The speed display ignores preparation time and uses smaller units for slow copies.
- On Mac, Setup shows reported USB speeds and SD bus modes for supported drives. Expand **Drive connections** to check for a slow link or shared USB bandwidth.
- On Mac, iPhone and iPad, **Reconnect** now offers **Retry transfer** once the original folders are accessible. History and the queue explain common problems alongside the affected backup.
- A one-time re-copy after a checksum mismatch now keeps the original folder path, including nested camera folders such as `DCIM/100CAM`. It uses the same transfer status file.
- Marking a failed copy protects existing filenames, including symbolic links. If the drive cannot guarantee an exclusive rename, BitMatch leaves the failed copy in place and asks you to keep the card.

## [0.3.0] - 2026-12-12

- **BitMatch → Set Up ParaShoot…** opens a dedicated Mac settings pane. Check the running app and its request channel before enabling the optional handoff. You still review and confirm in ParaShoot.

- A verified folder under a mounted card now reads **Selected files verified**. BitMatch withholds whole-card clearance and ejection for that folder, including in saved History.

- After relaunch, Queue shows the interrupted attempt that needs review, even if another attempt for the same card is waiting. A review applies only to the attempt you reviewed.

- Remote now asks you to review changes if the Mac switched transfers, changed the relevant setup or queue, or began a new session before your tap was sent.

- If Retry fails, History stays open and Queue shows the error. Remote confirms the specific retry it requested, even when another operator retries the same transfer.

- Reconnect now shows how many folders still need access before Retry. A delayed folder selection can no longer put a running transfer back in the queue or undo a newer edit.

- Fixed a light mode issue on iPhone and iPad that made toggle labels, help text and the Import and Export buttons disappear in Settings.

- Quitting BitMatch on the Mac during drive checks now waits for the pending Start to stop. If the queue entry is already being saved, it stays in the queue for a later start.

- BitMatch keeps a card mounted while another queued or running transfer needs that volume as a source or backup. Remote withholds the live card verdict during that time and rechecks it when you tap Eject.

- Mac users can choose Send to ParaShoot after whole-card verification. The handoff is off by default. ParaShoot handles confirmation on the Mac. Remote shows the result of the handoff request.

- Saving a queue edit now waits for refreshed folder checks. If you switch folders during Save, the selection still requires review.

- Pairing can be cancelled on iPad and iPhone. Cancelling withdraws the pending approval on the Mac. A stalled pairing times out after two minutes.
- Debug builds include a read-only Remote connection test with reply time, network interface types and reconnection time.

- If a Remote Start reply goes missing, both Start buttons wait for the Mac’s answer or your review. Reconnecting can restore the answer without starting a second copy.

- Remote reconnects if a paired Mac stops responding before the first update or during a command. A reconnect never repeats Start automatically.
- If a file becomes a named pipe during a transfer or check, BitMatch refuses the read instead of waiting for a writer.

- New card transfers reserve the same available folder name on every backup. A second card named A001 gets a fresh folder, and a retry checks the identity of its original folders.
- Pair an iPad or iPhone in Mac Settings → Remote to operate the Mac’s transfers from the cart. The Mac can keep copying and verifying with its window closed. The mobile Remote screen includes queue controls, project setup, progress, history and report export.
- Folder Check can read files through a parent folder’s iOS access grant. It reports ambiguous filenames when two directory entries would otherwise collapse into one comparison.
- The iOS folder picker handles overlapping requests and swipe-to-dismiss. Finishing a transfer restores the prior display and auto-lock settings even if preferences changed during the run.

## [0.2.19] - 2026-12-08

- iPhone and iPad: Setup puts Verification, with a line saying what the chosen level does, and Transfer details in one panel above the card. The task menu is a plain title and the One-time / Project switch no longer carries a second "Mode" label.

- After a card fails, opening it to review now lets you start the next transfer. Start used to stay off until the card was skipped, removed or retried, although the message said review was enough. Nothing starts by itself, and the card stays listed as failed.

- iPhone and iPad: copying to an exFAT or FAT drive works. iOS reports those drives under a name BitMatch did not recognise, so the first TestFlight build (28) refused every file. Found on a real iPad on 2026-12-08.

- iPhone and iPad: a card chosen from Files is named for the card ("A001") on screen, in History and in the backup folder. It used to appear, and be filed, under a long identifier.

- iPhone and iPad: "Choose a card" and "Add a backup" open the folder picker in one tap, and the picker no longer fails to appear. A backup folder shows every level of its path, and its button reads "Change folder" once a folder is chosen.

- iPhone and iPad: the open Advanced section scrolls clear of the Start button, camera label buttons no longer break mid-word, and the transfer row at the bottom fills as the copy progresses. Screen dimming during a copy is now off unless you turn it on in Settings.

- Transfer details sits above the camera label in Advanced.

- Check against another folder no longer reports "Folders match" for two folders with no files to compare, and lists links and special files as not compared instead of leaving them out. Card transfers were not affected.

- Check reads an ASC MHL history that carries a top-level `<metadata>` block, which other tools write. It used to report the whole history as unsupported.

- On iPhone and iPad, the system's background-copy banner now ends as verified, copied but not verified, or not finished. It used to end with a full bar and "Finished" whatever happened.

- The welcome note appears once more on the Mac, with news of the iPhone and iPad TestFlight alpha.

- BitMatch for iPhone and iPad is available as a TestFlight alpha from 2026-12-08: [https://testflight.apple.com/join/eYvCADyn](https://testflight.apple.com/join/eYvCADyn). It needs iOS or iPadOS 18.5 or newer. This is an alpha build with far less testing than the Mac app: test with dummy footage or cards you have already backed up before using it on a shoot. The current TestFlight build is 0.2.18 (31); it replaces build 28, which could not copy to exFAT or FAT drives.

## [0.2.18] - 2026-12-07

- Fixed the Mac window freezing, sometimes for minutes, while a transfer was running with its row expanded and the page was scrolled. Copying stalled until the window recovered or the app was quit. The list of backups in the expanded progress panel was built lazily inside the scrolling page, and after a scroll SwiftUI could keep recalculating which of its rows were visible without finishing. The list is now laid out directly. This addresses GitHub issue #98.
- On iPhone and iPad with iOS 26 or later, a copy asks the system to keep running after you leave the app, and the system shows its progress with a stop button. One request covers the cards of a queue. The system can still refuse or end it; then, and on earlier iOS versions, only the short grace period applies, as before. Checked on an iPad that the system accepts and starts the request; how long a real copy is kept alive in the background is not yet measured. The earlier background task never worked and is removed.

- The iPhone and iPad app can be built for TestFlight (`Scripts/release_ios_testflight.sh`), declares its privacy manifest and shows as BitMatch on the Home Screen.

- The mounted recovery suite fills a real exFAT and FAT32 volume with the clip itself and proves no retry reports the partial copy saved, including after a remount.

## [0.2.17] - 2026-12-06

- Improved transfer queue responsiveness while a copy is in progress, especially when the queue contains many cards. Row controls no longer repeatedly rebuild the full queue to check which card is paused. This addresses a performance problem found while investigating GitHub issue #98.

## [0.2.16] - 2026-12-05

- Fixed a failure saving or withdrawing transfer reports on exFAT and FAT backups that do not support exclusive rename (GitHub issue #97).

## [0.2.15] - 2026-11-27

- Backups on an SMB share (a NAS, or a Mac sharing a folder) work. Every file on such a share used to fail with "This destination filesystem cannot safely publish files" because SMB cannot hard link; an SMB share now publishes the FAT way, writing each file under its final name beneath a visible status marker, and its ASC MHL history tolerates a proven Finder `.DS_Store` in the history directory and is claimed the same way with a `0001_BitMatch_DIRECT_` manifest that Check requires the status record for. Measured against a macOS SMB share with the mounted-filesystem matrix; other network filesystems are unmeasured and keep the link path as before, failing closed if the link is refused. Two things to know: a share is only as durable as its server's own flush, and a verified read-back proves the server returned the bytes, not that they reached its disks. BitMatch 0.2.14 and earlier do not know the `DIRECT` manifest name: their Check refuses such a history, or, if its status record is missing, reads it as an ordinary one.

- Each backup drive verifies in its own lane while verifying during the copy. 0.2.14 gave a run with a spinning drive one verify worker in total, so two backups read back one after the other; now backups on different drives read back side by side, each drive still reading its own files in order, and backups on one drive share its lane. When Thorough or Paranoid verification rereads a spinning card, the lanes collapse to one so the card is not read in two places at once. Most card readers do not report a drive type; for such a card the lanes collapse only when Verify workers is set to a number rather than Auto, so choosing 1 means one card reread at a time, while Auto keeps a lane per backup drive. Verify workers in Settings are per backup drive (per backup volume on iPhone and iPad), with at most 16 verifying at once across the drives; Auto on SSDs shares the previous pool across the drives. Reports state the lanes a run used (GitHub issue #92).

- A read error while verifying one file on a backup fails only that file, naming the phase and the error, and keeps the known size; files already verified on that backup keep their checksums instead of all turning into blank failures (GitHub #95).

- Finder's `.DS_Store` files on the card are skipped, so Finder rewriting one while you browse a backup no longer costs the card its safe-to-erase verdict. A file is skipped only when BitMatch reads it and proves it is a Finder view file (named exactly `.DS_Store`, a regular file with one link and a plausible size, starting with Finder's `Bud1` header with offsets that fit the file, and containing a padded allocator table and single `DSDB` directory entry that resolves to an allocated, in-file B-tree header block); anything else with that name is copied and verified like any other file, and so is one that cannot be read, or changed, between the card scan and Start: it is copied like any other file instead of stopping the run. Every skipped file found at Start is listed: one "⏭ Skipped Finder view file (.DS_Store)" row per backup in results, History, CSV, JSON and PDF, and a summary line ("2 Finder view files (.DS_Store) skipped: not card content; Finder recreates them"). Report totals (files, success rate, files per second and the card's file count) leave the skipped files out, so a clean run with a skip reads as verified in the Master Report. A skipped file does not block "Safe to erase" when every other file verified; the card is checked again at the end, so a skipped file that stopped being a Finder file fails the run with "the card changed", and a FAT or SMB backup's status marker stays incomplete. A Finder `.DS_Store` that appears on the card during the run is ignored at that final check when it proves to be a Finder view file: it is not copied and not listed. ASC MHL histories leave the skipped files out and add no ignore rule; the ASC reference verifier passes on such a backup even with Finder's own `.DS_Store` there. The AppleDouble `._*` exclusion is unchanged: it is still opt-in and still means the card is not safe to erase. Turn it off with Skip Finder view files (.DS_Store) in Settings → File handling, on Mac and iPad; off copies and verifies them as before. Reports state which setting the run used. Transfers queued by 0.2.14 replay with the skip on: their saved settings predate the setting. BitMatch 0.2.14 and earlier read a run with a skipped file as not safe (GitHub issue #93).

- A file that changed on a backup after BitMatch checked it says why. A retry's lineage check now ignores proven skipped Finder files and excluded AppleDouble files on the earlier attempt, since neither says anything about whether the card read cleanly; before, an excluded AppleDouble row on a failed attempt could keep a later clean retry from "safe to erase". When something else wrote to a backup's copy during the run (Finder saving a folder's `.DS_Store` while you watch the folder, for example), the row still fails, but now reads "the backup's copy changed after BitMatch checked it; something else wrote to it, for example Finder" instead of a bare "❌ Failed". If the copy had verified first, the row keeps the checksum that readback recorded as separate evidence, shown in the JSON report only (never as a verified checksum, and never in the checksum manifest, CSV, PDF or History export); Quick mode has no readback, so it keeps none. A copy that vanished or changed size, a different file already at the name on the backup, and a backup that could not be checked at the end each give their own reason too. A file already on the backup with the same size but different contents is reported as leaving the card unproven, because the card may have returned different bytes, so a later retry does not make the card safe to erase on its own. The summary says "1 file not verified" (in Quick, "1 file failed") for a file whose row failed and keeps "has no result" for a file with no row at all. ASC MHL lines name the backup's volume rather than its folder, which two backups often share (two backups on one volume read "VOLUME/folder"), and when one backup cannot get a history the summary says which ones did ("ASC MHL saved on DEST_B; ASC MHL not created on DEST_A: 1 file not verified"). Histories were already written per backup; only the wording was ambiguous (GitHub issue #93).

- Project cards wait for reports and History to finish before showing Locally Safe. Interrupted report publication is withdrawn on recovery, and History retains a visible interrupted attempt if its final write fails.

- Report source sizes include selected files even when copying fails; processed byte totals count successful copies, and History JSON includes `totalBytesProcessed`. History waits for final report publication before marking a transfer complete. If a report or history write fails, BitMatch warns you to keep the card and reports the error.

- Queued backups that reconnect at a new path now retain their run paths for safety checks and History exports. If saving the final transfer record fails, the project card is marked as needing attention. Finder view files must also contain an allocated database header to qualify for skipping.

- Unproven Finder skip records now count as issues in reports and History; a retry cannot claim the card is safe when an earlier skipped row lacks proof. Interrupted backups name any recorded skips, and History's file count leaves out AppleDouble exclusions. Drives whose identity cannot be determined share one conservative verification lane.

- JSON selection evidence records `skippedFinderViewFileCount` when Finder files are skipped. Reports claiming skipped files without an enabled recorded setting are no longer accepted as verified; older reports without skip fields remain readable.

- Finder view files rewritten between the card scan and copying are classified using their current contents, and saved transfers retain the source name used for their backup folders. History can prove those skips without reconnecting the backup, and reports no longer count a skipped Finder file as a selected file when the final card check fails it.

- For anyone reading reports by machine, the JSON report gains these keys: `performance.verifyLanes`, `statistics.skippedFinderViewFiles`, a failed item's `recordedChecksumBeforeFailure`, and `verificationScope.recordedSkippedFinderMetadata`, `skipFinderViewFiles` and `finderViewFilesSetting`; the History CSV summary adds `recordedSkippedFinderViewFiles`, `finderViewFiles` and `finderViewFilesSetting`; the History JSON adds `finderViewFiles` and carries the count and the setting inside `verificationScope` as `recordedSkippedFinderMetadata` and `finderViewFilesSetting`. Every new run writes `verifyLanes`, `skipFinderViewFiles` and `finderViewFilesSetting`; the others appear only when they have a value (a skipped file, a row that changed after it was checked). Reports written by earlier versions are unchanged.

- Groundwork for BitMatch Remote: the protocol, admission store, safety-claim lease and in-process host and client cores. No user-visible change yet.

- Known, not fixed: the same two iPhone/iPad report-text tests fail as in 0.2.13 and 0.2.14 (a History export line and the AppleDouble exclusion note in the details report), as recorded in docs/TODO.md. The iPhone/iPad suite otherwise passes on an iPad simulator.

## [0.2.14] - 2026-11-26

- A symbolic link, named pipe, socket or device on the card is no longer skipped in silence. Each one is a failed row on every backup ("the card holds an item BitMatch does not copy"), so the transfer ends with "Keep the card" instead of "All files copied and verified". Nothing opens or follows such entries. A source holding only such items is refused before copying. Compare and Check still list regular files only.
- History is flushed to the drive before it replaces the previous file. A power cut right after a transfer can no longer lose the record that says it ran; process death alone never could, and that is still tested.
- Settings → Verification gains Copy workers, Verify workers and Verify while copying. Auto now uses one worker per stage when the card or a backup is a spinning hard drive, so the heads read and write in order instead of seeking between files; SSDs keep the previous limits. Reports state the workers a run actually used instead of the machine's core count, and a drive's type comes from the system's medium type rather than from whether its filesystem supports cloning (GitHub issue #92).
- Check reads ASC MHL evidence more strictly: every supported digest a record supplies is required, a recorded size is checked, and conflicting values for one file across generations or nested histories are refused as conflicting evidence instead of "latest wins". Unknown structure in a manifest is unsupported evidence, never skipped. Classic MHL from Offloader reads.
- Existing History may change on upgrade: a retry whose earlier attempt failed without a recorded reason now reads "Needs attention" instead of safe, and saved evidence whose generations disagree about a file is now refused instead of trusting the newest. Both are the honest reading of what was recorded. A verified retry no longer clears an earlier attempt's card fault. Every place that can say "safe to erase" (History rows, CSV, JSON and regenerated PDF exports, the Dock tile, the menu bar, the queue, the eject guard, the finish screen and notifications) sees the whole history. An earlier attempt that failed without a recorded reason counts as unknown, not clean. Rows and reports say when the card changed or could not be read.
- Filesystem work that can stall on a bad card runs on bounded blocking threads; a stalled card no longer ties up the app, and a transfer's final safety check never waits on an advisory scan.
- The backup picker keeps drives with unknown capacity; a drive shared by two backups is described as "appear to be on the same drive".
- Known, not fixed: two iPhone/iPad report-text tests fail as they did in 0.2.13 (a History export line and the AppleDouble exclusion note in the details report). Logged in the TODO.
- Settings can carry folder recipes between Macs; imports add unselected presets and never names or paths. An import interrupted by a quit is finished on the next launch only while every current setting still matches one side of that import; otherwise it is dropped with a visible warning.

- A one-time welcome from the maintainer on first launch, reopenable from Help → Welcome to BitMatch. Help also gains BitMatch on GitHub.

## [0.2.13] - 2026-11-20

- Reports now show clip previews for ProRes clips inside MXF files (ARRI ALEXA family). macOS does not open MXF for third-party apps, so BitMatch finds the first frame itself with a bounded scan and decodes it with the system ProRes decoder. Other MXF content (ARRIRAW, Sony XAVC) still has no preview.
## [0.2.12] - 2026-11-18

- Fix: Retrying a transfer after unplugging and reconnecting the card or a backup drive works again. The journal now remembers each folder by an identifier that survives remounts, while still refusing a different disk or a recreated folder at the same path. Records from older versions keep their previous rule until they are re-picked once while still connected; re-picking one after a reconnect is still refused, so start a new transfer for it.
- Fix: Cards on UDF volumes, such as ARRI Codex Compact Drives, could not be added to the queue; every selection failed with "The original identity of … was never recorded". macOS reports no volume UUID for UDF, so the card's identity is now taken from the volume's name, capacity and creation date instead (GitHub issue #91).
- History, Review and the queue row now say when a backup ran out of space ("BMMID ran out of space · 3 files failed") instead of only counting the failures. The journal summary carries the same reason.
- When an exFAT or FAT backup keeps its own hidden companion file, so the card's AppleDouble file could not be copied there, the row and the summary say so, and the Ignore AppleDouble metadata files setting explains it while it is off.

## [0.2.11] - 2026-10-22

- Queue rows show the card name, a state label that says what to do ("Keep the card", "Didn't verify", "Didn't copy", "Safe to erase"), when it finished, which backups, and the size. A running row shows the phase, the current file and the measured rate, and fills as it copies. Repeated attempts at one card collapse to one row; the paused banner is one sentence and Remove from queue always works.
- The finish names each backup by volume and folder, says exactly what was verified for the chosen mode, and Eject carries through to "Ejected · safe to remove" and "Removed" when the card leaves the reader. Notifications say "safe to erase" or "keep the card".
- Mac: the tab strip stays visible in History, a bottom bar carries the one missing step and the Start, Check or Scan button, and the window follows its content without fighting a manual resize, zoom or tiling.
- Every screen says card and backup instead of source and destination; the mode chooser is a row under the prompt; the two wells are equal.
- One motion system: a settle spring and a 200 ms ease everywhere, the commit choreography when a card becomes safe to erase, and nothing that moves on its own. Spacing, radius and text-style tokens, with iOS light and Increase Contrast tints that clear 4.5:1.
- Reduced memory use when generating PDF reports with many files, including long filenames. Reports keep their file results, previews and verification verdicts.
- Mac drive discovery runs listing and drive checks off the main thread, with bounded workers and serialized checks for one mount path.
- Camera hints scan large folders incrementally and check cancellation between entries.
- Auto-detected cards are checked for readable access off the main thread. Late checks cannot replace an operator's selection or select a removed card.
- Check rejects classic MHL records that give conflicting modification dates for the same file.
- Saved path comparisons stay consistent when files or symlinks appear or disappear. Safety checks recognize source-folder aliases even when final child folders do not exist yet.
- Ordinary test runs no longer touch real drives: real-volume policy checks are opt-in (`BITMATCH_REAL_VOLUME_POLICY=1`), and the test launcher strips drive-access probe controls from ordinary jobs.
- Check gains reader coverage for MD5-only and SHA-1-only classic MHL inventories from an independent writer; size-only and XXH64 record shapes stay explicitly unsupported.
- Dock badge behavior is pinned by tests: the unresolved-attention count, nothing when clean. Idle Quit and queued-card removal semantics are covered by tests without behavior change.
- Selection re-preparation on the bounded worker rechecks identities, names, capacities and readiness after mount changes; last-known free space is dropped while re-probing.
- History profiling now covers model preparation and collapsed/empty window attach on Mac plus an opt-in iPad simulator probe. Attach/show dominates main-actor stalls even for empty journals; no loading, persistence or retention changes.
- History opens faster with large journals: collapsed rows no longer build their full details until expanded, and each row scans its verification evidence once. Window attachment dropped from about 2 seconds to under half a second in the 50,000-row app-host probe; search is unchanged.
- A copied file that fails readback verification is now renamed to `<name>.bitmatch-failed` on the destination, so bad output is unmistakable on disk. This only happens for files this attempt wrote, after identity checks prove the file is unchanged; reused files and read errors are never moved, and the bytes are preserved.
- Diagnostic exports now count dropped events, so a support bundle shows how much diagnostic history was lost under drive contention, not just that some was.
- History now says what happened to a failed file: renamed with the `.bitmatch-failed` suffix, or why it could not be renamed and that it is still at its original name.
- Safety counts are stricter: only destinations proven to be on different physical drives count toward required backup copies. Folders whose drive cannot be identified can still be used, but no longer prove independence on their own.
- When a backup runs out of space, that destination now pauses for the rest of the attempt instead of being retried for every remaining file. Other backups finish normally; the full destination's files are recorded as failed, and copying there resumes on the next attempt after space is freed.
- If a copied file fails verification, BitMatch now re-copies that one file once and verifies it again. The transfer only counts as good when the second copy verifies; History records that the first copy failed and the file recovered, or that the re-copy also failed. Files BitMatch did not write in that attempt, and files that could not be read back at all, are never re-copied or moved.
- When every selected file and requested handoff verifies, ignored AppleDouble metadata stays out of normal warnings and counts. PDFs show selected files with a small disclosure; details and CSV/JSON keep the full exclusion list. Real problems still need attention.
- iPhone and iPad keep Start, Pause, Resume and Cancel at the bottom of the screen. The source name has more room when using larger accessibility text.
- History opens with less repeated work and searches clip names only when you ask. Saved transfers and their evidence stay intact.
- Check can read supported classic MHL 1.1 checksum files. It checks file contents, without claiming to validate their history or authenticity.
- Fixed a case where cancelling a queued card during preparation could let copying start afterward.
- Older Quick transfers keep their “not verified” counts in recovery and results, even when an old record used a verified label.
- Diagnostics handle overlapping writers more reliably and explain which final backup check stopped a transfer, without including footage names or paths.
- Improved Standard retries for empty files on exFAT, with a fresh read before accepting a changed file identifier. Other file changes still stop the transfer.
- Fixed queue row controls (the ⋯ menu and the expand chevron) not responding to clicks in the rebuilt row; the decorative fill layers no longer intercept them.
- When a failed attempt pauses the queue, the Start bar now says "Review, skip, or remove the paused card first." instead of showing a silently disabled button.

## [0.2.10] - 2026-10-20

- Notification permission requests show when they are waiting or fail, with a link to the running app’s system settings. iPhone and iPad Settings also offer Enable Notifications.
- Mac updater requirements now match the built app.
- Mac menu-bar icons use template images for both idle and active progress, with explicit insertion alongside the main window.

- Fixed crashes caused by Unicode-equivalent filenames. Conflicting source names are refused before copying; conflicting existing backup names prevent a successful result.
- Queued transfers can move on to the next card when every selected file verified and only the AppleDouble metadata files you chose to ignore were excluded. Exclusions stay in the report, and other problems still stop the queue for review.

- Check no longer reports preserved Finder metadata as missing when it is listed in the saved checksums.
- Mac: Corrected physical-drive checks for selected subfolders, so two folders on one drive count as one backup.
- Cleaned up long names and page breaks in PDFs; metadata companions no longer inflate the clip-preview count. Job details now share the page footer instead of creating a nearly empty last page.
- Long Master Report details and notes now continue onto another page instead of being cut off.
- Reduced extra work when tracking transfers with lots of files.
- Mac: Advanced points out a selected backup using a reported USB 2 connection.
- Diagnostics exports reject oversized or unreadable local records, keep the usable events, and say when the record is incomplete.
- Destination progress no longer resets to Waiting while ASC MHL and transfer reports are being saved. Processed counts and measured progress stay visible without implying the transfer is complete.
- Mac Settings now scroll when a pane is taller than the window, keeping the first and last controls reachable.
- Importing transfer settings on Mac uses a compact review sheet, with longer change lists scrollable above Cancel and Apply.
- Move reusable transfer settings between Mac, iPad and iPhone from Settings. Imports show the changes before Apply and leave backup locations, camera labels, private report details and saved transfers alone.
- Older History entries without a saved selected-file plan now stay visible but do not claim the whole card is safe to erase, even if their saved rows say verified. They also no longer trigger the “Backed up before…” hint. Quick entries without that plan show Needs attention instead of a clean size-only copy. History exports keep the original message and add the saved safety verdict.
- If a new transfer cannot save its selected-file plan, BitMatch stops before creating a completion report or marking a project card safe. The final record keeps the source unsafe. Finish, queue, menu bar, Dock and notifications follow the saved verdict. A later History-save failure also shows an interruption; any separately saved report or project evidence remains available for review.
- Mac: The menu bar shows the current transfer and its destinations, or the most recent result when idle. The idle icon is a small copy-and-check mark. Closing the main window during a transfer hides it while the work continues; Open BitMatch brings the same window back. Quit still asks before stopping active work.
- Expanded transfer details show bytes written and read back for each destination, with separate live rates. These are measurements of active file I/O, not a drive-health or verification verdict.
- Optional local Apple crash and hang summaries can be added to a diagnostics export. This is off by default, never uploaded by BitMatch, and Apple may not deliver a report.
- Remote backups now claim a new filename before upload and recover only files BitMatch can still identify as its own. Existing remote files are left alone; unsupported server setups stop with an issue.
- Cancelling a remote backup now stops the SSH work it started, including child processes.
- Camera hints skip oversized XML metadata instead of loading it all into memory. This does not change the transfer file list.
- Finish, History and reports separate the selected verification plan from the results actually recorded. Older checksum reports no longer get labeled as a mode they did not record, and unknown or conflicting checksum algorithms stay unverified. Partial results stay visible without claiming the transfer completed.
- Interrupted exFAT copies leave a visible incomplete-transfer warning on the destination. Existing files stay untouched, and unfinished copies cannot earn a safe verdict.
- Made saving ASC MHL histories on exFAT safer: unfinished or damaged histories stay unverified, and an existing history is never replaced.
- Check can validate supported ASC MHL inventory chains, including intact histories extended by another tool, without rewriting them. Directory hashes and recorded renames remain unsupported.
- Large clips now move progress as their bytes are copied and checked. Queue cards are weighted by estimated work, and the bar stays below 100% while reports and final transfer records finish. Failed or interrupted work never appears complete.
- Ignore a disappearing root `.fseventsd` metadata directory during card scans without hiding ordinary files. A regular source file with that name now contributes to the source fingerprint.
- Bound saved JSON, MHL and adjacent checksum-manifest reads during loading. Damaged, oversized, conflicting or empty adjacent records are reported instead of silently falling back to partial evidence, including when another companion looks valid.
- Keep a retained remote verification timestamp from claiming a photographer card is fully backed up when its local evidence is rejected. Remote status labels distinguish downloaded readback from older server-checksum evidence, including backups with mixed evidence. Refreshing a saved backup no longer changes its completion time.
- Expand the independent ASC MHL corpus with unsupported SHA-1/XXH128 inventories and XXH64 block-boundary vectors; add a Linux-compatible reference checker and CI job.

## [0.2.9] - 2026-10-11

- Fixed memory growth while creating ASC MHL checksum histories for large backups, including exFAT destinations. BitMatch still rereads the backup where needed, checks the file, and publishes the history only after it is complete.
- Fixed similar memory growth when Check reads large files against XXH64 saved checksums.

## [0.2.8] - 2026-10-10

- Check recognizes macOS metadata companions of MHL files on exFAT, so they no longer make an intact saved history look unreadable. Other `._` files are still validated normally.

- Fixed saved-checksum checks for nested card folders, leading/trailing filename spaces and namespace-prefixed ASC MHL files.
- Damaged or unsupported checksum records now get a clear explanation instead of silently checking only the readable part. Unknown report algorithms no longer count as verified. ASC results state that file contents were checked, not history chains or directory structure.
- Added permanent synthetic report/MHL compatibility fixtures, checked with the official ASC tools, and repaired the independent reference-validation script.
- Recheck the original source and backup folders when editing or starting a transfer. Replaced or disconnected folders are refused before copying, even when the path looks unchanged.
- Catch queued cards that would share or nest their output folders, including two cards named “NO NAME.”
- Expanded queue and History details show reused, newly copied, failed and pending files for each backup. Retries link to the previous attempt, which stays in History; unknown older counts stay unknown. JSON and CSV history exports retain the recovery details.
- Editing a queued card brings it back up into Setup on Mac and closes the queue sheet on iPhone. Notes, operator and saved transfer settings stay with the card.

## [0.2.7] - 2026-10-10

- Moved AppleDouble handling to Settings → File handling. Recognized metadata companions are ignored by default for unset preferences; saved choices and queued transfers keep their policy. Other hidden files and camera sidecars are preserved.
- Added optional operator and notes under Advanced → Transfer details. Remembered between cards, saved separately for each queued transfer, and included in reports and ASC MHL.
- Added optional clip previews to PDFs, off by default. Supported videos use a small frame from a verified backup; unavailable clips stay listed. A preview is not a new verification.
- PDF reports separate intentional metadata exclusions from file errors, retain the whole-card safety warning, and fit long multiline notes across pages without wasting the first page.
- Simplified PDF reports: a compact verdict, transfer summary and file list, with previews beside filenames. Removed repeated statistics and empty technical fields.
- History can export a PDF with or without previews, without reconnecting the original card. Expanded rows show recorded dates, sizes, copy/verify times and measured average speed; missing measurements stay blank.
- Added a plain-language verification guide and expanded source-preservation tests to include filesystem metadata and extended attributes.

## [0.2.6] - 2026-10-10

An optional way to leave recognized Mac metadata companions out of a transfer.

- Added an optional AppleDouble exclusion setting under Advanced on Mac, iPad and iPhone. Everything is still preserved by default. Review the list before starting; legitimate `._` files and other sidecars stay in the transfer.
- Filtered transfers list their exclusions in history and reports. Selected files are still checked, but the whole card is never marked safe to erase when files were skipped.
- Intentional exclusions are shown separately from failed files in transfer and destination summaries.

## [0.2.5] - 2026-10-05

A reliability update for checking backups and investigating transfer problems.

- Fixed Check closing the app when a saved MHL or BitMatch report contains more than one file.
- Check now explains which folder has missing or extra files. An extra file alone does not mean the copied files are damaged.
- Diagnostics include comparison progress, outcomes and cancellation, without footage names or paths.
- Existing hidden macOS metadata conflicts now give a clearer explanation. Source files and existing backups remain protected from overwrite.
- Eject is no longer offered for folders on internal storage.

Tested locally with signed-app transfers, existing backups, cancellation, MHL and reports across HFS+, exFAT and APFS. The saved-checksum crash is confirmed and fixed; the exact cause of the Sony transfer error in issue #8 remains unconfirmed. If a transfer or check still fails, use **History → Export diagnostics** and include the exact error. Diagnostics exclude footage names and paths.

## [0.2.4] - 2026-10-04

A reliability update for large-file verification.

- Fixed temporary read buffers building up in memory while checking large files. BitMatch now releases them after each chunk.
- Diagnostics now show which numbered file and destination were being checked, how far the read got, and how much memory BitMatch was using. Footage names and paths remain private.
- Verification diagnostics distinguish a matching copy, a mismatch, an error and cancellation, making an interrupted transfer easier to investigate.

Tested with two 45 GB files verifying together, with memory staying flat, plus a signed-app copy, cancellation, retry, ASC MHL and report walkthrough. Synthetic tests do not reproduce every drive or camera setup; the exact cause of the interruption in issue #10 remains unconfirmed. If it happens again, use **History → Export diagnostics** after reopening BitMatch and attach the file to the issue.

## [0.2.3] - 2026-10-01

A reliability update for transfers and reports.

- Fixed transfers sometimes stopping on small macOS metadata files, especially between exFAT drives. These files are still copied and checked; existing files are never overwritten.
- Fixed interrupted verification being treated as normal completion. Partial results remain available for review.
- Fixed reports counting the same source files more than once when copying to multiple backups.
- Master Report now keeps the transfer’s original safety verdict. A transfer that needs attention won’t later appear verified just because its individual files matched.
- Master Report also checks that a requested PDF report was saved and is intact before showing the transfer as verified.

Tested across APFS, HFS+, exFAT, case-sensitive APFS and FAT32, including repeat transfers, project folders, camera labels, reports and injected failures. Quick mode remains a size-only copy, not a verified backup.

The exact cause of the cancellation reported in issue #10 is still unconfirmed. If it happens again, use **History → Export diagnostics** and attach the file to the issue. It excludes footage names and paths; nothing is sent automatically.

## [0.2.2] - 2026-10-01

A small reliability update for verified transfers and handoff records.

- Fixed ASC MHL handoff records failing to save on exFAT drives after the files had copied and verified. Existing histories are preserved; an incomplete handoff is never reported as complete.
- Progress now shows the extra destination read needed to create ASC MHL records, so the transfer no longer looks finished while that work is still running.
- Unexpected transfer interruptions are recorded separately from intentional cancellation, with partial results retained for review.
- Fixed destination setup failing when the selected folder was accessible but a parent folder could not be listed.
- History now has **Export diagnostics**: a small record of recent transfer phases, progress, errors and cancellation origins that survives restarting the app. It excludes footage names and paths, and nothing is sent automatically.

These changes fix a reproduced exFAT handoff problem. The unexpected cancellation reported in GitHub issue #10 has not yet been reproduced, so that issue remains under investigation.

## [0.2.1] - 2026-09-28

Faster, safer, and the same design on every device.

- Faster: each card is read once and written to every drive at the same time. A two-drive Standard copy is about 30% faster; Thorough is about 40% faster.
- Safer: `._` files are copied and verified; a card or destination folder that changes during a copy is never marked safe; online-only iCloud/Dropbox files are refused; two destinations on the same physical drive count as one backup; cards you already backed up are recognized.
- Verification modes: Standard reads the card once and checks every drive; Thorough also re-reads the card; Paranoid also compares every byte.
- iPhone and iPad use the same transfer rows as the Mac: a progress bar on iPhone that opens the queue, and a queue panel on iPad.
- Clips that look cut off (camera stopped early) are flagged; a failed file names its clip and sidecars.
- Copy and verify times are shown separately in History and reports.
- Smoother Mac window: it no longer jumps when you pick a card, Start and Add to queue carry the card down into its queue row, and finished rows open and close smoothly.
- A card you copy again says "Already on … · verified, nothing new copied".
- In-app updates on Mac (Sparkle). Updates are signed and checked before they install.

## [0.2.0] - 2026-09-26

A redesign release. On Mac, BitMatch is now one window that changes as you work: pick a card, pick destinations, Start, and it tells you in plain words when the card is safe to erase. Queue the next card right from the main screen, see past transfers in History, and get a notification when a card is done. Verification now reads the backup drive itself rather than a copy left in memory, and a transfer only counts as complete when every file is verified at its exact place on every destination. Settings, Compare, Master Report and the iPad layout were rebuilt to match, and the copy and verify engine is one Swift 6 package shared by every platform.

- Sandbox: the first time you use a drive, BitMatch asks once ("Allow BitMatch to use your drives") and remembers it; without it the signed app could list drives but not read cards or write copies.
- Words: the places BitMatch copies to are now called destinations (Add destination…); the SFTP Settings pane is Off-site. Advanced lists verification, ASC MHL and reports first; the camera label is one row with a live preview of the folder name, and its finer options moved to Settings › Cameras. Start pulses gently once it can run.
- Destinations are always your choice: plugging in a drive no longer adds it by itself (use Add as destination in Connected drives; last time's destinations still come back at launch). The finish screen, notification and Eject always describe the transfer that just finished, never whatever is selected now.
- Fixed: BitMatch could crash when a drive was mounted or ejected while it was open; APFS and Windows-formatted drives raised a false "A connected card can't be read"; a backup drive full of footage could be taken for a card; BitMatch mounted hidden EFI partitions of external drives (stray "EFI" volumes on the desktop); an old interrupted transfer could come back as a paused queue that blocked Start; a Quick queue stopped after every card.
- Safety: verification reads the backup drive, not memory. Copies are written past the system cache and flushed to the drive (F_FULLFSYNC, then the folder), so the verify pass cannot pass by re-reading data still held in RAM.
- Redesign the Mac as one morphing window with native toolbar controls, compact live progress, inline queue editing, in-window History, and fail-safe PDF verdicts.
- Polish the Mac transfer setup with a unified toolbar, compact drive and queue panels, clearer capacity and empty-source wording, and close and Quit protection during transfers.
- Polish Copying, Finish, Transfers, Settings, Compare, and Master Report with calmer native layouts, clearer folder labels, and accessible status details.
- Safety: A transfer is complete only when every selected backup has exactly one result for every source-manifest file, with no duplicate or unexpected rows.
- Finish the inline Transfer Queue with per-card safety states, pause and recovery controls, queue summaries, notifications, and Dock attention counts.
- Finish and Transfers now share one fail-safe card state, show Copy Summary for every outcome, keep finished records in History, and reserve green and Eject for checksum-verified cards.
- Settings now use the native Mac Settings window and add notification, queue, safe-eject and sound preferences; notification permission is offered after the first transfer starts, and File gains New Transfer and safety-gated Eject shortcuts.
- iPad: Larger mode controls and source/backup pickers at regular widths, plus the three latest transfers below Copy & Verify setup with access to the Transfers sheet.
- Compare Folders and Master Report now share Copy & Verify’s grouped location pickers and full-width action panels on Mac, iPad, and iPhone.
- Reports: PDF pages keep file rows together, repeat column headers, and show page numbers while rendering one page at a time on Mac, iPad, and iPhone.
- Mac: Queue cards from setup while keeping backups, run the queue from its compact strip, and queue connected cards during a one-time transfer.
- Mac: Copy & Verify setup shows connected cards and drives with capacity, selection status, and one-click card and backup actions.
- Transfers: the sheet is redesigned as a compact, native-looking list (Mac, iPad, iPhone) — one row per transfer with a colored status pill, a trailing "..." menu and swipe/context actions in place of stacks of buttons, a Queue/History segmented control with counts, plain empty states, and search that only appears for History (once it has records) and never grabs focus. Every existing action (retry, retry without ASC MHL, reconnect, export, remove from queue, per-file details) is still reachable.
- Finish screen: a big, unmistakable verdict (green "is safe to erase" only when every file on every backup was checksum verified; amber "copied, not verified" for Quick mode; amber "needs attention" for issues; red "Transfer failed"), plain-language safety guidance in place of the old jargon lines, a prominent Eject button on Mac when the source is a removable card (secondary with a caution line for anything short of fully verified, never shown on iPad/iPhone), an optional "eject automatically when it's safe to erase" preference (Mac only, off by default, and gated the same way as the button), and a small "Notify me when a transfer ends" toggle that requests notification permission when turned on.
- New app icon: twelve segments turning blue to green around a check. Mac: the Dock icon shows transfer progress (segments light up, percent in the middle), then the verdict: a green check when every file on every backup verified, amber when something needs a look, red when it failed. It stays until the next transfer.
- Setup: project fields show clear examples ("e.g. Day 3") instead of names that looked filled in, missing fields are listed in one line ("Still needed: client, job name and camera."), and the mode is called Copy & Verify on Mac, iPad and iPhone.
- Wording: Transfer results now read plainly instead of repeating engine language ("Operation completed successfully; contents have not been checksum verified." is now "All files copied. Not verified: Quick mode only compares file sizes."). Queue and history summaries no longer say the same thing twice. "File results" wording throughout the outcome screen and per-backup summaries is now just "files".
- Settings: Mac Preferences tabs are full-size click targets (clicking the empty margin around a tab icon used to do nothing) and the tab icons now sit on one shared baseline. Every Preferences page and the iPad/iPhone Settings sheet are reorganized into Verification, Backups, Reports and (Mac only) Cameras sections with a plain-language sentence explaining each one's current behavior; no setting was added, removed, or changed in what it does.
- Mac: Project transfers show the project dashboard (with off-site backup actions) on the completion screen again; the shared Outcome screen had silently dropped it.
- Engine: copy, verify, compare, evidence and the safety rules are one Swift package (`Packages/BitMatchEngine`), built with Swift 6 strict concurrency, as are both apps. Pausing a transfer pauses only that transfer (it used to hold a Compare or another run's checksum reads too), verification can no longer outlive a finished or cancelled run, and the iPhone Live Activity shows the same time left as the progress screen.
- Copy & Verify: free space is checked by one rule everywhere, the measured source plus 1 GB, which is what Setup shows. The engine no longer runs a second check against the progress estimate, which could refuse a transfer that fit.
- Accessibility: Closed out the remaining items from the 2026-09-25 audit. A checksum mismatch is now shown as a failure (red, distinct icon), not a minor warning, on the Mac results table and everywhere else that reads `ResultStatusPresentation` (Promise 2). The Mac live verified/issues counts have distinct icons and a spoken label each, not just a colored dot. Every Mac result row reads as one VoiceOver stop ("file, status, size, destination") instead of four or five. The Mac results filter toggle has a stable VoiceOver label. Mac Photographer views (`DesignSystem.Typography`) now scale with Dynamic Type instead of using fixed point sizes. The camera-label position picker, custom-label field, and remote-destination fields and menu have real accessibility labels. Cancel and drop-rejection toasts on Mac and iPad are announced to VoiceOver, not just shown briefly on screen.
- Setup: Project setup (client, job, folder-layer presets, package route, "Set up card") is one shared component (`ProjectSetupCard`) on Mac, iPad and iPhone. Presets are creatable, chosen and applied the same way everywhere: iPad and iPhone gain the folder-preset picker and "Save as preset" they never had. SFTP off-site backup stays the documented Mac-only exception; iPad and iPhone can still see and pick a destination already saved on the Mac, but cannot add or edit one.
- iPad and iPhone: The per-transfer report now includes a PDF, rendered from the same `ReportView` the Mac uses (SwiftUI `ImageRenderer` into a PDF, shared in `Shared/Views/ReportPDFRenderer.swift`). CSV and JSON are unchanged. The Advanced report toggle on every platform now says "Create PDF, CSV and JSON reports".
- Reports and results: each file is labelled with the backup it was written to. For a backup folder outside /Volumes (for example on the startup disk), files were labelled with a folder two levels above them, and the outcome screen could list the source folder as a backup.
- Reports: The PDF starts at the top of page 1. Before, most reports began low on the first page under a blank gap (Mac too, since the PDF was added).
- Mac: The menu bar has one View menu (the mode shortcuts ⌘1–⌘3 are in it) and File is back in its usual place, first after the app menu.
- Setup: The project type picker lists Video / DIT first, then Photography, then General, and BitMatch remembers the last type you chose (with its folder layout) for the next project and the next launch.
- Safety: a clean Quick compare (sizes only) is no longer recorded as a success, so it can never turn the Dock tile green; outside Quick, the engine reports success only when every file was verified, so a copied-but-unverified file keeps the Dock tile and the finish notification from saying the card is safe. A Quick transfer that copied everything now says "copied, not verified" (it read as "needs attention"), and only when nothing else failed.
- Camera detection: an ARRI ALEXA Mini LF card whose ALE file writes the model in mixed case ("ALEXA Mini LF") is named Alexa Mini LF, not Alexa LF.

## [0.1.7] - 2026-09-25

- Fix: Reports separate verified files from files copied without verification. The CSV summary lists Verified, "Copied, not verified" and Issues instead of one "Matched" count, and the JSON and PDF count only verified files as matches, so a Quick copy no longer reports every file as matched. The CSV's per-file Timestamp column is left empty rather than estimated from the average speed; the measured start and finish are in the summary.
- Fix (Mac): The live results header showed a verified count that never increased, and "All N files verified" could never appear. Both now come from the results themselves.
- Fix: The JSON report no longer contains invented timings. Copy and verify durations (each was "half the total") and peak speed ("average x 1.2") are left out, because BitMatch does not measure them separately. Measured totals, throughput and file rates stay.
- Mac: The window now sizes itself for the screen it shows (Setup, Progress, Outcome, Compare and Master Report), measured from each screen's layout at the window's current width, so Setup at the 580 pt minimum width no longer scrolls, Master Report no longer asks for less than the window's minimum, and Progress and Outcome no longer keep Setup's height. The window resizes once when a transfer starts and once when it ends, never while it runs; a long file list or many backups still scroll.
- Development (Mac, debug builds): The Developer menu's stress test works whenever the menu is shown, with dev mode on or off (`--dev-mode` also turns dev mode on at launch). It waits for the source scan and the readiness rule before pressing Start, and when Start would refuse (Project transfer chosen, a card set up, something running, a refused backup, too little space) it says why in an alert instead of doing nothing. Its temp backup is never saved as a last-used backup or recent folder, your own backups come back at the next New transfer, and both temp folders are deleted when the run ends (a second run in a row no longer deletes its files before copying them).
- Code: Removed helpers nothing used after the shared screens and the speed-based estimate (per-backup fractions and file counts in the progress model, the coordinator's progress forwards, drive-speed classes and worker/delay calculators, the old Mac completion helpers). No visible change.
- Fix (iPad and iPhone): On a physical device, every backup folder chosen in Files (On My iPad, iCloud Drive, external drives) was refused as a "system folder", because those locations live below /private/var/mobile. They are now treated as user storage; system folders stay protected. Also, the "backup inside the source" check now recognises the same folder written as /private/var/... and /var/....
- Fix: A NAS or SMB share chosen as a backup now comes back at the next Mac launch; it was refused as an "internal volume" when macOS did not say whether it was internal. When BitMatch cannot read the drive details of the source or a backup, a backup that looks to be on the source's drive is refused instead of allowed, so a card can never become its own backup by accident. System volume names are recognised in any letter case ("RECOVERY" as well as "Recovery").
- Setup: The source and backup boxes are one design on Mac, iPad and iPhone. Picking a folder works the same way everywhere: iPad and iPhone now refuse a bad pick at once with the reason (a file instead of a folder, the same backup twice, a backup inside the source or holding it, a source that overlaps a backup), as the Mac always did, instead of letting the preflight card complain later. A backup BitMatch cannot write to now blocks Start with its reason before the copy tries. The Mac keeps drag and drop and the open panel, and dropping a folder onto a backup still replaces it in the same place; iPad and iPhone pick through Files. Selected folders are shown in the accent colour rather than green, every remove button is a 44 pt target, and drop highlights follow Reduce Motion.
- Fix: Nothing can add the startup disk, a macOS system volume or the source's own drive as a backup. On the Mac, drive discovery sized every volume in /Volumes without a system check, so the startup disk (/Volumes/Macintosh HD points at "/") or a mounted Recovery volume could be added by itself on a Mac with a 1 TB or larger internal disk, and at launch the Mac could put back a temporary folder saved by the debug stress test. One rule now covers every way a backup is added (pickers, drag-and-drop, discovery, the launch-time restore, queue replay, readiness and the copy itself). Discovery adds only whole external or removable drives. A folder you choose on the internal disk is still allowed; choosing the startup disk itself, a system volume, the source's drive or a folder on the source card says why it cannot be used. BitMatch also no longer mounts the unmounted system volumes (Recovery, Preboot, VM, Update) that Disk Arbitration reports at launch. The debug stress test now waits for the source scan before it starts, instead of silently not starting.
- Setup: One Setup screen on Mac, iPad and iPhone. Choosing "Project transfer" now keeps Start disabled until a card is set up; the button says so and the project setup box glows (the Mac used to start a plain transfer, and ⌘R obeys the same rule). The Mac puts back last time's backups at launch, but only when every one of them is mounted; otherwise it restores none. Start says what it will do ("Ready to copy 1,204 files (48 GB) to 2 backups") on every platform, and the estimated time sits above Start everywhere. The selected workflow shows a radio mark instead of a green check, so green still means verified.
- Progress: One progress screen on Mac, iPad and iPhone. It names the step from the engine (Preparing, Copying, Verifying, Writing reports), so the Mac no longer reads "Preparing…" with no bar through a normal run. The bar, percentage and file count are the same everywhere, and speed and time left use one method that leaves out paused time; a resumed transfer keeps its totals. Each backup shows its own copy count and never a green "Done" before the outcome is known. Cancel asks once for confirmation, from the button or ⌘., and ⌘. is greyed out when nothing runs. The Mac's second Cancel and speed readout above the live results are gone. iPad and iPhone say plainly to keep BitMatch open (iOS allows only a few minutes in the background), and iPad scrolls the screen so many backups never clip. Progress ticks no longer redraw the whole window.
- Completion: One outcome screen on Mac, iPad and iPhone. It shows the verdict, one line of guidance about the card, what needs attention, each backup, and the file list with a "Show issues only" switch on every width. The Mac completion screen gains Retry and Export (JSON or CSV); iPad and iPhone gain Retry. "New transfer" now clears the source and keeps the backups on every platform (the Mac used to keep both; iPad and iPhone cleared both). A cancelled transfer says "cancelled" throughout, in grey: no "failed file results", no "Completed in", and each backup says how far it got before the stop. The duration comes from the transfer record and now actually appears. The finished verdict is announced to VoiceOver. The Mac no longer shows the verdict a second time above the results table.
- Mac: Removed the old progress views the shared progress screen replaced (`BitMatch/Views/CompactTransfer/`, the Mac `CopyAndVerifyView` progress branch) and the Develop menu's "Add Fake Queue Item", which did nothing. No visible change.
- Master Report: on the Mac, a long "couldn't be read" list now scrolls instead of pushing the transfers off screen. The unused Mac `DriveScanner` wrapper is removed; the Mac calls the shared `ReportScanner` directly.
- Architecture: The Mac now runs on the same `SharedAppCoordinator` as iPad and iPhone (thesis step 3). `AppCoordinator`, which copied shared state into four Mac-only view models by hand, is gone; the Mac keeps small companions only for what is Mac-only (SFTP off-site backups, the drive-speed estimate, volume and backup-drive discovery, and choosing a detected camera card as the source). The Mac no longer scans the source twice per transfer.
- Setup: One readiness rule on every platform. Start waits until the source has been analysed, and a backup needs more free space than the source plus 1 GB, the margin the copy itself requires, so "Ready" can no longer fail at start. Previously iOS blocked only at 90% of free space and the Mac allowed 100 MB of headroom. The Mac now shows the same readiness messages as iPad and iPhone.
- iPad and iPhone: Report settings and the camera label are remembered across launches, and the camera label is suggested from the card and remembered per camera, as on the Mac. Choosing no source clears the label. A project card now uses its job's folder layout (only the Mac applied it before), for that transfer only.
- Queue: Replaying a queued transfer uses its saved report and camera settings for that run only; your current settings are no longer replaced by them.
- Mac Preferences: The "Generate PDF" and "Generate CSV" checkboxes are gone; reports were always written in every format anyway.
- Mac: A connected card that macOS can see but not read now shows a notice instead of nothing. Sony SxS cards point to Sony's SxS UDF Driver, and Sony AXS cards to Sony's AXS reader software.
- Fix: Copying to an exFAT backup drive failed every file with "Destination file appeared during copy; refusing to overwrite it" (0.1.4 through 0.1.6). exFAT has no hard links, which BitMatch used to publish each verified file without any chance of replacing an existing one. On exFAT, BitMatch now claims the file name exclusively and moves the verified copy onto that claim; an existing file is still never replaced.
- Setup: A source or backup not chosen yet is no longer shown as a red "Resolve before starting" error. The next box to fill glows gently (a steady border with Reduce Motion), and Start says what is next, on Mac, iPad and iPhone. The banner is kept for real problems. The separate "Verified copy · SHA-256" line is gone; Advanced lists any changed settings.
- Compare: Works like Setup. The empty folder box to fill next glows (Left first, then Right), and the button says what is next ("Choose the left folder to compare"). The line under the button and the "Checks:" line are gone; Advanced is the same section as on Setup and names a non-default mode. Only same or nested folders still get a warning line. The folder boxes look like Setup's source box, and the clear button has a proper label and hit area.
- Fix: With "Automatically set detected cameras as source" turned on (Mac, off by default), BitMatch could select a card's media subfolder (such as PRIVATE/ on a Sony Alpha or FX3 card) instead of the whole card, leaving the DCIM stills out of a transfer that still verified green. Auto-select now always uses the card root.
- Fix: A transfer's state is stored once, so the screen and pause/resume can no longer disagree. A resumed transfer no longer shows "Resuming" indefinitely, and a transfer that finishes while paused shows how it ended.
- Fix: On iPad and iPhone, switching apps no longer labels a running transfer "Paused" while it keeps copying. Low battery (under 15%) now actually pauses the copy.
- Fix: Report totals (data processed, throughput, average file size) come from the files copied, not an estimate that could read 1 GB when the source had not been measured.
- Fix: Camera detection no longer calls GoPro, DJI, Nikon, Fujifilm, Lumix and Canon video cards "Sony" or "Canon", and now recognises pro cinema cards: Sony VENICE (AXS and SxS), FX6/FX9 XDROOT, XDCAM EX, Canon XF-AVC, ARRI, RED, Blackmagic and Panasonic P2. The Mac card detection, the source label and the iPad/iPhone camera name now come from one set of card-layout rules, so they agree. On iPad and iPhone, a card identified only by brand keeps its folder name (for example GOPRO or SONY), and a card with a known model now gets the same folder name as on the Mac (for example A7SIII rather than A7S3).
- Presentation: Only rows that were checksum- or byte-verified show a green check; a Quick copy's "Copied" rows are neutral. On iPad and iPhone, a cancelled transfer's guidance now says it was cancelled.
- Interface: Mac, iPad and iPhone share one Advanced section for verification mode, ASC MHL and reports. Its label now names only settings changed from their defaults (for example "Quick mode · Reports off") instead of always repeating the mode. iPad and iPhone pick the mode from one menu instead of a nested list with "MHL" badges. The report switch names the formats actually written: "PDF, CSV and JSON" on the Mac, "CSV and JSON" on iPad and iPhone, which write no PDF. Mac Preferences gains the ASC MHL switch that iOS Settings already had. Defaults are unchanged.
- Master Report: Mac, iPad and iPhone find reports with one shared scanner. iPad and iPhone now find the reports BitMatch actually writes (`BitMatch_Report_<date>.json`). A Quick (size-only) copy, or a report that does not say how it was verified, is no longer listed as verified. Both platforms list reports written today (iPad and iPhone used to look back two days), skip reports over 64 MB, and group cards by the card's folder name instead of a guess from the backup path. On the Mac, the report no longer prints the settings' notes as the technician, and no longer says it was generated when saving failed. A report that is too large or can't be read is now named on screen ("2 reports couldn't be read") on every platform, instead of only in the log.
- Transfers: Each transfer shows its state as a word and a symbol (Verified, Needs review, Interrupted, Cancelled, Queued, Copying); only verified transfers are green, and interrupted or issue runs are orange instead of grey. The "review in Transfers" banner is shared by all three platforms and counts interrupted transfers. Row buttons are 44 pt tall on iPad and iPhone and wrap at large text sizes.
- Compare: One Compare screen on Mac, iPad and iPhone. It refuses to compare a folder with itself or with a folder inside it (that always "matched"), waits for folder details before enabling Compare, and says why the button is disabled. Progress, the outcome and Cancel stay on the Compare screen; a finished compare no longer shows the transfer completion screen, and a cancelled or failed compare says so. The verification choice moved under Advanced.
- Compare: A clean Quick compare now says "Sizes match, not verified" in amber instead of "Folders match". Paranoid compare now checks byte-by-byte and SHA-256 (it previously did the byte comparison only).
- Compare: The mode switcher is disabled while a compare, transfer or queue runs, on iPhone too. The cancel notice says "Compare cancelled" or "Transfer cancelled". The Mac accepts dropped folders on either side and explains when a dropped item is not a folder.

## [0.1.6] - 2026-09-25

- Fix: Compare no longer reports "1 only in destination" after an offload when Finder has written a .DS_Store into the copied folder. Finder view files (.DS_Store, ._*, Icon) are ignored on both sides, and checksum manifests written at the destination root (ascmhl/, .mhl, .mhl.md5) no longer count as extra files (GitHub issue #8).

## [0.1.5] - 2026-09-21

- Camera detection: Fix scan/detection races across unmount and same-path remount (per-volume generations, tombstones, owned request handles); a rescan while monitoring is stopped no longer publishes.
- Compare: iPhone and iPad use the real document picker; cancelling any folder picker preserves the existing selection.
- Responsiveness: Mac folder enumeration, camera-hint detection, and camera label memory detection run off the main actor with cancellation and stale-result guards.
- Cancellation: Camera detection honors task cancellation at stage boundaries, inside enumeration loops, and at metadata subprocesses (terminated on cancel, bounded wait); camera memory store is lock-guarded.
- Outcomes: Cancelled operations keep visible partial results on Mac, iPhone, and iPad with explicit cancelled wording.
- Destinations: Volume rediscovery no longer re-adds an explicitly removed destination until the drive is unplugged or re-added.
- Cleanup: Remove dead async utilities, regex helper, and unused test mocks; report exports log through the shared logger.

- Interface: Simplify transfer setup and completion, keep optional controls under Advanced, and show a result for each backup on Mac, iPad, and iPhone.
- ASC MHL: Create initial ASC MHL 2.0 inventories after SHA-256 verification; validate generated manifests and chains with the official reference tooling. Existing histories are preserved and reported as unsupported, never overwritten or presented as extended.
- Recovery: Add a persistent local transfer queue, interrupted-attempt recovery, searchable history, and JSON/CSV exports across all three platforms. Queue entries retain independent settings and original folder identities; issues stop the queue.
- Completion: Keep unverified copies and failed handoff records out of the successful verdict. Preserve complete file results for review and export.

- Usability: Clarify source and backup selection, explain verification modes, show all preflight issues, and add next-step guidance beside Start and after completion.
- Usability: Rename the one-time workflow to avoid confusion with Quick verification; preserve distinguishing suffixes in long destination names.
- Testing: Retain fault/soak evidence and support reusable build directories without modifying their generated test configurations.
- Documentation: Refresh the public README and screenshots; add a hardware validation register, reporting template, and GitHub hardware-test form.

## [0.1.4] - 2026-09-03

- Fix: Read free space correctly on exFAT/FAT destinations; the APFS-only "important usage" capacity reports 0 there, which wrongly aborted transfers with "Insufficient space: 0.0GB available" (GitHub issue).
- Fix: Skip macOS volume metadata folders (.Spotlight-V100, .fseventsd, .Trashes, .TemporaryItems, .DocumentRevisions-V100) when reading a card, so offloads no longer fail with a permission error without Full Disk Access (GitHub issue).
- Fix: Preserve nested folder structure when the source or destination path is reached through a symlink or the /private alias; previously nested files could be flattened to their bare names.
- Fix: A destination that cannot be pinned when its turn comes (for example, permissions changed after preflight) now reports its files as failed and lets other destinations continue. Preflight failures and safety rejections still abort the whole transfer, and cancellation is never recorded as a destination failure.
- Fix: Cancellation again waits for verifier cleanup, and the operation's injected file-system and checksum services are exercised on the pinned copy path while destination reads stay descriptor-pinned.
- Fix: Core Data readiness callbacks fire together with store availability; coordinator bindings no longer invalidate a prepared card on launch.
- Photographer jobs: Add persistent job, photographer, camera, and card identities with reusable folder recipes and preserved local card packages.
- Safety: Require exact verified local-copy manifests before a card becomes locally safe, and surface duplicate-card fingerprint warnings without discarding sidecars or failed rows.
- Reporting: Add photographer-aware PDF, CSV, and enhanced JSON provenance with package paths, companion counts, fingerprints, exact-copy evidence, warnings, and complete authoritative results.

## [0.1.3] - 2026-07-13
- Safety: Reject files that grow, shrink, or change identity during checksum or byte verification, including mismatch paths.
- Safety: Build one fail-closed source manifest and use it for preflight counts, bytes, copying, verification, and final results.
- Reliability: Make result delivery ordered and authoritative; keep exact operation ownership through cancellation and cleanup.
- Reporting: Derive completion verdicts, counts, issue groups, throughput, sizes, and extension breakdowns from every result, including sidecars.
- UX: Simplify Mac and iPad transfer setup with explicit preflight state, blockers, verification choices, and accessible readiness guidance.
- Architecture: Remove orphaned operation layers and centralize shared coordinator bindings and iOS background-task ownership.
- Testing: Add deterministic fixtures, transfer fault injection, seeded soak coverage, strict-concurrency builds, and GitHub CI for macOS tests and iPad builds.
- Design: Refresh the application icon and retain the native, restrained utility interface.

## [0.1.2] - 2026-07-01
- Safety: Fix exported PDF/CSV/JSON reports counting "Checksum Mismatch" and "Size Mismatch" rows as verified matches; status classification now has a single fail-safe rule (`ResultRow.isSuccessStatus`) used by reports, the executor, and view models.
- Safety: Master reports no longer mark transfers "verified" when they completed with failures; Compare mode completes with success only when both folders truly match.
- Safety: Fix a race where an out-of-order "Copied" row could replace a checksum-mismatch row in the results store; result rows now upsert atomically and copy-stage rows can never supersede verify results.
- Safety: Checksum reads now use throwing file reads (a failing card surfaces as a per-file error instead of crashing), refuse to return a checksum when the file shrank mid-read, and Paranoid byte comparison errors promptly instead of hanging on truncated files.
- Recovery: Crash-resume detection now decodes its persisted timestamps correctly, records total counts in checkpoints, and clears completed operation state.
- Stability: Starting a new copy/verify operation clears any stale pause flag so a previously paused run cannot block the next transfer.
- iOS: Compare mode now keeps security-scoped access alive across folder enumeration, size reads, and checksum/byte verification.
- iOS: Retain the Master Report drive picker delegate until selection or cancellation so the document picker continuation cannot be stranded.
- MHL: Remove the uncalled results-to-MHL path that could emit placeholder checksums, reject entries outside the destination manifest, and generate per-destination MHL files for multi-destination transfers.
- Tests: Add regressions for status classification, master-report verified flags, out-of-order result rows, mid-read file truncation, crash-resume detection, stale pause flags, Compare security-scope lifetime, iOS picker delegate retention, and MHL destination integrity.

## [0.1.1] - 2026-05-25
- Safety: Quick mode no longer reuses or pre-counts existing destination files because size and mtime alone cannot prove equality.
- Docs: Update README safety wording to distinguish checksum-verified reuse from Quick mode.
- Development: Make `test.sh` run the contributor-friendly macOS unit target with explicit project, destination, and unsigned build settings.
- Safety: Align drop-zone system-path validation with transfer safety validation for temporary scratch paths.
- Safety: Make automatic report, checksum, and MHL export filenames collision-safe.
- Safety: Validate resolved output folders before any destination directory creation in all copy entry points.
- Safety: Publish copied temp files with a non-overwriting move so destination races fail instead of replacing an existing item.
- Safety: Remove automatic cleanup scans that deleted matching temp/junk files from user folders or mounted volumes.
- Safety: Detect source write protection from volume metadata instead of creating a probe file on the source volume.
- Privacy: Remove opt-in network analytics sharing and community baseline fetching so BitMatch has no app analytics upload path.
- Release: Guard debug-only stress-test and fake-transfer UI call sites so the Release configuration compiles.
- Safety: Make first-run verification default to Standard SHA-256 instead of Quick mode.
- Safety: Add shared-core validation for final resolved destination roots, including duplicates, nesting, source containment, symlinked roots, and file-vs-folder conflicts.
- Safety: Add source-tree preflight for unsafe relative paths and case/Unicode-normalized filename collisions before any copy writes begin.
- Safety: Rework copy behavior to avoid destructive overwrites; existing files are reused only when proven identical.
- Safety: Copy hidden files and preserve empty folders while continuing to skip symlink entries.
- Safety: Detect source mutation during copy and refuse to publish the destination file.
- Verification: Use uncached checksums for live copy/verify/report paths and byte-by-byte comparison for Paranoid mode.
- Reporting: Preserve large result sets and coalesce spilled copy/verify rows so final reports keep the latest status per file/destination.
- UX: Add readiness warnings for Quick mode and unsafe final output roots.
- Tests: Add regressions for destination conflicts, hidden files, empty folders, source mutation, portable path collisions, paranoid verification, result retention, and overflow report coalescing.
- Performance: Add cross-platform persistent checksum cache (actor-based, 1h TTL) with disk persistence; integrated into SharedChecksumService.
- Performance: Move folder info enumeration off the main actor to prevent UI stalls on large folders.
- Performance: Parallelize destination folder info updates with a conservative concurrency cap.
- iOS: Optimize security-scoped resource usage by using a single folder scope and per-file fallback only when required.
- Logging: Consolidate logging by forwarding `AppLogger` to `SharedLogger` for consistent output across platforms.
- Cleanup: Remove legacy `#if false` files and obsolete macOS shim; re-added a minimal shim under the mac target path to fix target resolution until full migration.
- Stability: Remove force-unwrap in iOS PDF generation (`SharedReportGenerationService`) by making the renderer content method non-throwing.
- Stability: Replace `try!` in regex matching (`CameraStructureDetector`) with safe `do/try` handling.
- Diagnostics (iOS): Add DEBUG timing logs to `IOSFileSystemService.getFileList` to report enumeration time and per-file scope fallbacks.

## [2025-09-07]
- Architecture: Shared core services finalized and integrated across iPad and macOS targets.
- iPad: Modular UI with `SharedAppCoordinator` and professional layouts.
- Reporting: Unified PDF/JSON generation via `SharedReportGenerationService` with platform-specific rendering helpers.
- State/Timing: Integrated `OperationStateService` and `OperationTimingService` for pause/resume and rich telemetry.
