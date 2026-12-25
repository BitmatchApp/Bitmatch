import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

struct PhotographerJobPresentationTests {
    private let eventDate = Date(timeIntervalSince1970: 100)

    @Test func validWeddingSetupHasCompactCollapsedSummary() {
        let presentation = setup()

        #expect(presentation.presetTitle == "Wedding")
        #expect(presentation.collapsedSummary == "Smith Wedding · Mike · Sony A7 IV · Card 001")
        #expect(presentation.blockers.isEmpty)
    }

    @Test func disabledLayerIsOmittedFromLivePreview() {
        var recipe = FolderRecipe.wedding
        recipe.layers[2].isEnabled = false

        let presentation = setup(recipe: recipe)

        #expect(presentation.pathPreview == "1970-01-01_Smith-Wedding/Originals/Sony-A7-IV/Card-001")
        #expect(!presentation.pathPreview.contains("/Mike/"))
    }

    @Test func missingPhotographerAndCameraAreSetupBlockers() {
        let presentation = setup(photographerName: "  ", cameraName: "")

        #expect(presentation.blockers == ["photographer", "camera"])
        #expect(presentation.blockerSentence == "Still needed: photographer and camera.")
        #expect(!presentation.canSetUpCard)
    }

    @Test func missingClientAndJobAreSetupBlockers() {
        let presentation = PhotographerJobSetupPresentation.make(
            clientName: "",
            jobName: " ",
            eventDate: eventDate,
            photographerName: "Mike",
            cameraName: "Sony A7 IV",
            cardNumber: 1,
            recipe: .wedding,
            duplicateWarningText: nil
        )

        #expect(presentation.blockers == ["client", "job name"])
        #expect(presentation.blockerSentence == "Still needed: client and job name.")
    }

    /// Fails on "Enter a operator" (the old per-field sentences) or a list
    /// without "and".
    @Test func videoMissingEverythingReadsAsOneSentence() {
        let presentation = PhotographerJobSetupPresentation.make(
            clientName: "", jobName: "", eventDate: eventDate, photographerName: "", cameraName: "",
            cardNumber: 1, recipe: ProjectWorkflow.videoDIT.defaultRecipe, workflow: .videoDIT,
            duplicateWarningText: nil, hasSource: false
        )
        #expect(presentation.blockerSentence == "Still needed: client, job name, operator, camera and source media.")
    }

    @Test func duplicateWarningUsesPlainCopyAndEarlierIngestLinkLabel() {
        let presentation = setup(
            duplicateWarningText: "This card appears to have already been ingested for Smith Wedding."
        )

        #expect(presentation.duplicateWarningText == "This card appears to have already been ingested for Smith Wedding.")
        #expect(presentation.duplicateLinkTitle == "Show earlier ingest")
    }

    @Test func everyLocalStateUsesExplicitStatusCopyAndSymbol() {
        let expected: [(PhotographerLocalState, String, String)] = [
            (.notStarted, "Not Started", "circle"),
            (.copying, "Copying", "doc.on.doc.fill"),
            (.verifying, "Verifying", "checkmark.shield"),
            (.locallySafe, "Locally Safe", "checkmark.shield.fill"),
            (.issues, "Issues", "exclamationmark.triangle.fill"),
            (.cancelled, "Cancelled", "xmark.circle.fill")
        ]

        for (state, title, symbol) in expected {
            let row = PhotographerCardRowPresentation.make(
                card: card(number: 1, state: state),
                verifiedDestinationCount: state == .locallySafe ? 2 : 0
            )
            #expect(row.statusTitle == title)
            #expect(row.statusSymbol == symbol)
        }
    }

    @Test func locallySafeCardUsesExplicitStatusCopy() {
        let photographerID = UUID(uuidString: "00000000-0000-0000-0000-000000000201")!
        let card = CardIngest(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000202")!,
            provenance: CardProvenance(
                photographerID: photographerID,
                photographerName: "Mike",
                cameraName: "Sony A7 IV",
                cardNumber: 1,
                preliminaryFingerprint: "preliminary",
                confirmedFingerprint: "confirmed"
            ),
            sourceDisplayName: "CARD1",
            renderedRelativePath: "2026-07-13_Smith-Wedding/Originals/Mike/Sony-A7-IV/Card-001",
            localState: .locallySafe,
            startedAt: Date(timeIntervalSince1970: 100),
            locallySafeAt: Date(timeIntervalSince1970: 200),
            fileCount: 1,
            totalBytes: 100
        )
        let row = PhotographerCardRowPresentation.make(card: card, verifiedDestinationCount: 2)
        #expect(row.statusTitle == "Locally Safe")
        #expect(row.statusSymbol == "checkmark.shield.fill")
    }

    /// BitMatch no longer runs these uploads, so nothing is waiting or paused.
    /// Plant: in `RemoteBackupStatusPresentation.make`, return "Remote Paused" for `.paused` again.
    @Test func unfinishedServerUploadsSayOnlyThatTheyNeverFinished() {
        let digest = String(repeating: "a", count: 64)
        let recorded: [(RemoteBackupState, RemoteVerificationEvidence, String, Bool)] = [
            (.uploadedUnverified, .none, "Uploaded · Unverified", false),
            (.verified, .none, "Verification Evidence Missing", false),
            (.verified, .sha256(digest), "Remote checksum verified", true),
            (.verified, .readBackSHA256(digest), "Uploaded · Downloaded and checked", true)
        ]
        for (state, evidence, title, isFullyBackedUp) in recorded {
            let shown = RemoteBackupStatusPresentation.make(state: state, evidence: evidence)
            #expect(shown.title == title)
            #expect(shown.isFullyBackedUp == isFullyBackedUp)
        }
        let unfinished: [RemoteBackupState] = [
            .queued, .uploading, .retrying, .paused, .verifying, .failed, .cancelled, .conflict
        ]
        for state in unfinished {
            let shown = RemoteBackupStatusPresentation.make(state: state, evidence: .none)
            #expect(shown.title == "Server upload never finished")
            #expect(!shown.isFullyBackedUp)
        }
        // A new state has to be put into one of the two lists.
        #expect(Set(unfinished + recorded.map { $0.0 }) == Set(RemoteBackupState.allCases))
    }

    @Test func malformedVerifiedEvidenceIsNotPresentedAsFullyBackedUp() {
        let malformedEvidence: [RemoteVerificationEvidence] = [
            .sha256("not-a-checksum"),
            .readBackSHA256(String(repeating: "a", count: 63)),
            .sha256(String(repeating: "g", count: 64))
        ]

        for evidence in malformedEvidence {
            let presentation = RemoteBackupStatusPresentation.make(
                state: .verified,
                evidence: evidence
            )
            #expect(presentation.title == "Verification Evidence Missing")
            #expect(!presentation.isFullyBackedUp)
        }
    }

    /// Plant: in `PhotographerCardRowPresentation.make`, leave out the `Set`.
    @Test func rowNamesAnUnfinishedServerUploadOnceAndKeepsTheLocalVerdict() {
        var saved = card(number: 1, state: .locallySafe)
        let before = PhotographerCardRowPresentation.make(card: saved, verifiedDestinationCount: 2, requiredCopyCount: 2)
        for state in [RemoteBackupState.paused, .failed] {
            let server = UUID()
            saved.remoteBackupSummaries[server] = RemoteBackupCardSummary(
                targetID: server, state: state, totalFileCount: 1, totalByteCount: 100)
        }
        let after = PhotographerCardRowPresentation.make(card: saved, verifiedDestinationCount: 2, requiredCopyCount: 2)
        #expect(before.serverUploadLines.isEmpty)
        #expect(after.serverUploadLines == ["Server upload never finished"])
        #expect(after.statusTitle == before.statusTitle)
        #expect(after.status == before.status)
        #expect(after.verifiedCopyTitle == before.verifiedCopyTitle)
        #expect(after.spokenLabel == before.spokenLabel + ", Server upload never finished")
        #expect(!before.spokenLabel.hasSuffix(", "))
    }

    /// Plant: in `PhotographerCardRowPresentation.make`, ignore `hasChanged`.
    @Test func aChangedCardAsksToBeKept() throws {
        var safe = card(number: 1, state: .locallySafe)
        safe.verifiedDestinationCount = 2
        let copying = card(number: 2, state: .copying)
        let job = makeJob(cards: [safe, copying], requiredCopies: 2)

        let rows = PhotographerSessionPresentation.make(job: job, changedCards: [safe.id, copying.id]).rows
        let changed = try #require(rows.first { $0.id == safe.id })
        #expect(changed.statusTitle == "Keep the card")
        #expect(changed.status == .init(tone: .warning, symbol: "exclamationmark.triangle.fill"))
        #expect(changed.verifiedCopyTitle == "0 of 2 verified")
        #expect(!changed.spokenLabel.contains("Locally Safe"))
        #expect(rows.first { $0.id == copying.id }?.statusTitle == "Copying")
        #expect(PhotographerSessionPresentation.make(job: job).rows.first { $0.id == safe.id }?.statusTitle == "Locally Safe")
    }

    /// Plant: in `changedCards(projectID:)`, drop the `laterCheckFailed` check.
    @MainActor
    @Test func onlyTheChangedCardsOfThisProjectAreNamed() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let project = UUID(), changed = UUID(), clean = UUID()
        func finishACopy(of card: UUID) throws -> UUID {
            let id = try journal.enqueue(sourceURL: folders.source, destinationURLs: [folders.primary],
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(),
                projectID: project, projectCardID: card)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: [1])
            try journal.finish(id: id, results: [ResultRow(
                path: folders.source.appendingPathComponent("A.ARW").path,
                status: ResultOutcome.verified.statusText, size: 4, checksum: "verified",
                destination: folders.primary.lastPathComponent,
                destinationPath: folders.primary.appendingPathComponent("A.ARW").path
            )], summary: "Verified", hadIssues: false)
            return id
        }
        _ = try finishACopy(of: clean)
        journal.changedForGoodIDs.insert(try finishACopy(of: changed))
        #expect(journal.changedCards(projectID: project) == [changed])
        #expect(journal.changedCards(projectID: UUID()).isEmpty)
    }

    @Test func sessionShowsRequiredAndVerifiedCopyCounts() {
        var completed = card(number: 1, state: .locallySafe)
        completed.verifiedDestinationCount = 3
        let job = makeJob(cards: [completed], requiredCopies: 2)

        let session = PhotographerSessionPresentation.make(job: job)

        #expect(session.heading == "Project media: Smith Wedding")
        #expect(session.requiredCopyTitle == "2 verified local copies required")
        #expect(session.rows.first?.verifiedCopyTitle == "3 of 2 verified")
    }

    @Test func startPresentationOwnsEveryPhotographyBlockerString() {
        let cases: [(PhotographerStartContext, String)] = [
            (.init(preflightReady: false, isPreparing: false, activeCardState: .notStarted, sourceMatches: true, setupMatches: true, destinationCount: 2, requiredDestinationCount: 2), "Resolve transfer preflight issues"),
            (.init(preflightReady: true, isPreparing: true, activeCardState: .notStarted, sourceMatches: true, setupMatches: true, destinationCount: 2, requiredDestinationCount: 2), "Card setup is still preparing"),
            (.init(preflightReady: true, isPreparing: false, activeCardState: nil, sourceMatches: false, setupMatches: false, destinationCount: 2, requiredDestinationCount: 2), "Set up this card before starting"),
            (.init(preflightReady: true, isPreparing: false, activeCardState: .locallySafe, sourceMatches: true, setupMatches: true, destinationCount: 2, requiredDestinationCount: 2), "Set up the next card before starting"),
            (.init(preflightReady: true, isPreparing: false, activeCardState: .notStarted, sourceMatches: false, setupMatches: true, destinationCount: 2, requiredDestinationCount: 2), "Source changed; set up the card again"),
            (.init(preflightReady: true, isPreparing: false, activeCardState: .notStarted, sourceMatches: true, setupMatches: false, destinationCount: 2, requiredDestinationCount: 2), "Setup changed; set up the card again"),
            (.init(preflightReady: true, isPreparing: false, activeCardState: .notStarted, sourceMatches: true, setupMatches: true, destinationCount: 1, requiredDestinationCount: 2), "Add 1 more destination for this 2-copy job")
        ]

        for (context, expected) in cases {
            let presentation = PhotographerStartPresentation.make(context: context)
            #expect(presentation.blocker == expected)
            #expect(!presentation.canStart)
        }
    }

    @Test func cardIngestDecodesLegacyPayloadWithZeroVerifiedDestinations() throws {
        let legacy = """
        {"id":"00000000-0000-0000-0000-000000000202","provenance":{"photographerID":"00000000-0000-0000-0000-000000000201","photographerName":"Mike","cameraName":"Sony","cardNumber":1},"sourceDisplayName":"CARD1","renderedRelativePath":"Card-001","localState":"locallySafe","fileCount":1,"totalBytes":100}
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(CardIngest.self, from: legacy)

        #expect(decoded.verifiedDestinationCount == 0)
    }

    @Test func sessionSortsActiveThenNewestCards() {
        var oldSafe = card(number: 1, state: .locallySafe)
        oldSafe.startedAt = Date(timeIntervalSince1970: 100)
        var newSafe = card(number: 2, state: .locallySafe)
        newSafe.startedAt = Date(timeIntervalSince1970: 300)
        let pending = card(number: 3, state: .notStarted)

        let session = PhotographerSessionPresentation.make(
            job: makeJob(cards: [oldSafe, pending, newSafe], requiredCopies: 2)
        )

        #expect(session.rows.map(\.cardTitle) == ["Card 003", "Card 002", "Card 001"])
    }

    private func setup(
        photographerName: String = "Mike",
        cameraName: String = "Sony A7 IV",
        recipe: FolderRecipe = .wedding,
        duplicateWarningText: String? = nil
    ) -> PhotographerJobSetupPresentation {
        PhotographerJobSetupPresentation.make(
            clientName: "Smith",
            jobName: "Smith Wedding",
            eventDate: eventDate,
            photographerName: photographerName,
            cameraName: cameraName,
            cardNumber: 1,
            recipe: recipe,
            duplicateWarningText: duplicateWarningText
        )
    }

    private func card(number: Int, state: PhotographerLocalState) -> CardIngest {
        CardIngest(
            id: UUID(),
            provenance: CardProvenance(
                photographerID: UUID(),
                photographerName: "Mike",
                cameraName: "Sony A7 IV",
                cardNumber: number,
                preliminaryFingerprint: "preliminary-\(number)",
                confirmedFingerprint: state == .locallySafe ? "confirmed-\(number)" : nil
            ),
            sourceDisplayName: "CARD\(number)",
            renderedRelativePath: "Smith-Wedding/Originals/Mike/Sony-A7-IV/Card-\(number)",
            localState: state,
            startedAt: nil,
            locallySafeAt: nil,
            fileCount: number,
            totalBytes: Int64(number * 100)
        )
    }

    private func makeJob(cards: [CardIngest], requiredCopies: Int) -> PhotographerJob {
        PhotographerJob(
            id: UUID(),
            eventDate: eventDate,
            clientName: "Smith",
            jobName: "Smith Wedding",
            eventType: .wedding,
            photographers: [],
            recipe: .wedding,
            requiredLocalCopyCount: requiredCopies,
            cardIngests: cards,
            createdAt: eventDate,
            updatedAt: eventDate
        )
    }
}
