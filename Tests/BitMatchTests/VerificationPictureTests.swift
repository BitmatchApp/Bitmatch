import Testing
import BitMatchEngine
@testable import BitMatch

/// The picture in Settings says what each mode reads.
struct VerificationPictureTests {
    /// The same four modes as the engine's `readPassCountsMatchEachVerificationMode`:
    /// the card is read again 0 times in Quick and Standard, once in Thorough
    /// and once for each backup in Paranoid. A backup is read back 0, 1, 1 and
    /// 2 times.
    /// Plant: give Standard the card line of Thorough.
    @Test(arguments: [
        (VerificationMode.quick, "Read once, to copy", "Only sizes are checked"),
        (.standard, "Read once, plus spot checks", "Read back in full"),
        (.thorough, "Read twice", "Read back in full"),
        (.paranoid, "Read again for each backup", "Every byte compared")
    ])
    func itSaysWhatTheModeReads(mode: VerificationMode, card: String, backup: String) {
        let picture = VerificationPicture.make(for: mode)
        #expect(picture.card == card)
        #expect(picture.backup == backup)
        #expect(mode.rereadsSource == ["Read twice", "Read again for each backup"].contains(card))
    }

    /// Plant: let Quick use the caption of the others.
    @Test func onlyQuickNeverMakesACardSafe() {
        for mode in VerificationMode.allCases {
            let picture = VerificationPicture.make(for: mode)
            #expect(picture.isWarning == (mode == .quick))
            #expect((picture.line == nil) == (mode == .quick))
            #expect(picture.caption == (mode == .quick
                ? "Quick never calls a card safe to erase."
                : "When every backup matches, the card can be called safe to erase."))
        }
        #expect(VerificationPicture.spokenChoice(.quick)
            == "Quick. Checks file sizes only. Never marks a card safe to erase.")
        #expect(VerificationPicture.spokenChoice(.thorough) == "Thorough. Also reads the card a second time. Takes longer.")
    }

    /// Without a line VoiceOver reads only the name, not the text for Quick.
    /// Plant: in `spokenChoice`, use the text for Quick when `line` is nil.
    @Test func onlyQuickIsReadAsQuick() {
        for mode in VerificationMode.allCases {
            #expect(VerificationPicture.spokenChoice(mode, line: nil).contains("Never marks") == (mode == .quick))
        }
        #expect(VerificationPicture.spokenChoice(.standard, line: nil) == "Standard.")
        #expect(VerificationPicture.spokenChoice(.standard) == "Standard. Right for most people.")
    }

    /// Plant: leave the caption out of `spoken`.
    @Test func thePictureIsOneSentenceForVoiceOver() {
        #expect(VerificationPicture.make(for: .standard).spoken
            == "Card: Read once, plus spot checks. Backups: Read back in full. When every backup matches, the card can be called safe to erase.")
    }
}
