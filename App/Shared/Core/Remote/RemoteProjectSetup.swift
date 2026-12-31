import BitMatchEngine
import Foundation

@MainActor
extension SharedAppCoordinator {
    var remoteProjectState: RemoteProjectState {
        let model = photographerJobViewModel
        let active = model.activeJob
        let picker = FolderPresetPickerPresentation.make(defaultRecipe: model.selectedWorkflow.defaultRecipe,
            presets: model.presets, selectedRecipeID: model.draftRecipe.id)
        let card = model.activeCard
        return RemoteProjectState(enabled: usesProjectWorkflow, prepared: model.hasPreparedIngestAwaitingStart,
            jobs: model.jobs.map { RemoteProjectChoice(id: $0.id, name: $0.jobName) },
            presets: picker.options.map { RemoteProjectChoice(id: $0.id, name: $0.name) }, activeJob: active?.id,
            preset: picker.options.first { $0.id == model.draftRecipe.id }?.id ?? picker.options.first?.id,
            clientName: active?.clientName ?? "", jobName: active?.jobName ?? "", eventDate: active?.eventDate,
            camera: card?.provenance.cameraName ?? cameraLabels.detectedCameraName ?? "",
            contributor: card?.provenance.photographerName ?? "", route: model.renderedRecipe?.relativePath,
            uploadStatus: [], // An older iPad cannot read the message without it.
            setupMessage: model.isPreparing ? "Preparing card…" : model.preparationError)
    }

    func configureRemoteProject(_ action: RemoteProjectAction) throws {
        let model = photographerJobViewModel
        guard !isOperationInProgress, !queueIsRunning, !isCommittingSelection, !isProjectRunInProgress,
              !model.isPreparing, !model.hasPreparedIngestAwaitingStart else {
            throw FileOperationError.unsafeOperation("Finish the current card before changing the project.")
        }
        switch action {
        case .enable(let enabled):
            usesProjectWorkflow = enabled
        case .prepare(let jobID, let client, let title, let date, let contributor, let camera, let presetID):
            guard usesProjectWorkflow, let sourceURL else { throw FileOperationError.unsafeOperation("Choose a source and Project first.") }
            let job = jobID.flatMap { id in model.jobs.first { $0.id == id } }
            guard jobID == nil || job != nil else { throw FileOperationError.unsafeOperation("This project is no longer available.") }
            let recipe = FolderRecipe.builtInRecipe(id: presetID) ?? model.presets.first { $0.id == presetID }?.recipe
            guard let recipe else { throw FileOperationError.unsafeOperation("This folder preset is no longer available.") }
            let signature = PhotographerSetupSignature(clientName: job?.clientName ?? client,
                jobName: job?.jobName ?? title, eventDate: job?.eventDate ?? date,
                photographerName: contributor, cameraName: camera,
                cardNumber: model.proposedCardNumber(cameraName: camera), recipe: recipe)
            let presentation = PhotographerJobSetupPresentation.make(clientName: signature.clientName,
                jobName: signature.jobName, eventDate: signature.eventDate, photographerName: contributor,
                cameraName: camera, cardNumber: signature.cardNumber, recipe: recipe,
                workflow: job?.workflow ?? model.selectedWorkflow, duplicateWarningText: nil)
            guard presentation.canSetUpCard else { throw FileOperationError.unsafeOperation(presentation.blockerSentence ?? "Review the project fields.") }
            if let job { model.useSavedProject(job) }
            model.selectPreset(id: presetID)
            let selected = PhotographerSetupSignature(clientName: signature.clientName, jobName: signature.jobName,
                eventDate: signature.eventDate, photographerName: contributor, cameraName: camera,
                cardNumber: model.proposedCardNumber(cameraName: camera), recipe: recipe)
            model.startPreparingDraftCard(sourceURL: sourceURL, setupSignature: selected)
        }
    }

    /// Reply once the run has a durable, running journal entry. The
    /// transfer belongs to the Mac and continues after the client leaves.
    func startRemoteProject() async -> Bool {
        let cardID = photographerJobViewModel.activeCard?.id
        let generation = remoteSelectionGeneration
        return await withCheckedContinuation { reply in
            Task { @MainActor in
                remoteStartBegins()
                defer { startsForRemote = false }
                guard cardID != nil, cardID == photographerJobViewModel.activeCard?.id,
                      generation == remoteSelectionGeneration else {
                    remoteStartFailed()
                    return reply.resume(returning: false)
                }
                var admitted = false
                _ = await startProjectOperation { _ in
                    admitted = true
                    self.startsForRemote = false
                    reply.resume(returning: true)
                }
                if !admitted {
                    remoteStartFailed()
                    reply.resume(returning: false)
                }
            }
        }
    }
}
