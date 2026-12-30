import Foundation
import MacParakeetCore

/// Runs meeting transcription (and optional Whisper enhancement)
/// detached from the meeting flow state machine, so a new recording can start
/// while a previous one is still being transcribed.
///
/// Each `process(...)` call owns one job keyed by the recording's session id.
/// `processingCount` drives the menu-bar "N processing" indicator. Jobs never
/// send events back into the flow state machine — they operate only on their
/// own captured finalization input, which is why concurrent recordings can't
/// collide on shared completion state.
@MainActor
final class MeetingBackgroundProcessor {
    private let transcriptionService: TranscriptionServiceProtocol
    private let meetingRecordingSettlement: MeetingRecordingSettlement
    private let transcriptionRepo: TranscriptionRepositoryProtocol
    private let conversationRepo: ChatConversationRepositoryProtocol
    private let ownershipClaimer: any MeetingFinalizationOwnershipClaiming
    private let onMeetingProcessing: () -> Void
    private let onMeetingFailed: (UUID) -> Void
    private let onTranscriptionReady: (Transcription) -> Void
    private let onProcessingCountChanged: (Int) -> Void
    private let preparePlayback: @Sendable (MeetingRecordingCapture) async throws -> MeetingRecordingOutput

    private var jobs: [UUID: Task<Void, Never>] = [:]
    private(set) var processingCount = 0

    init(
        transcriptionService: TranscriptionServiceProtocol,
        meetingRecordingSettlement: MeetingRecordingSettlement,
        transcriptionRepo: TranscriptionRepositoryProtocol,
        conversationRepo: ChatConversationRepositoryProtocol,
        ownershipClaimer: any MeetingFinalizationOwnershipClaiming = MeetingRecordingLockFileStore(),
        onMeetingProcessing: @escaping () -> Void = {},
        onMeetingFailed: @escaping (UUID) -> Void = { _ in },
        onTranscriptionReady: @escaping (Transcription) -> Void,
        onProcessingCountChanged: @escaping (Int) -> Void,
        preparePlayback: @escaping @Sendable (MeetingRecordingCapture) async throws -> MeetingRecordingOutput = {
            try await $0.preparePlayback()
        }
    ) {
        self.transcriptionService = transcriptionService
        self.meetingRecordingSettlement = meetingRecordingSettlement
        self.transcriptionRepo = transcriptionRepo
        self.conversationRepo = conversationRepo
        self.ownershipClaimer = ownershipClaimer
        self.onMeetingProcessing = onMeetingProcessing
        self.onMeetingFailed = onMeetingFailed
        self.onTranscriptionReady = onTranscriptionReady
        self.onProcessingCountChanged = onProcessingCountChanged
        self.preparePlayback = preparePlayback
    }

    func testHook_waitForAllJobs() async {
        for task in jobs.values {
            await task.value
        }
    }

    /// Begin background transcription for a finalized recording. Returns
    /// immediately; the work runs in a detached-from-flow Task.
    func process(
        input: MeetingFinalizationInput,
        operationContext: ObservabilityOperationContext,
        trigger: TelemetryMeetingOperationTrigger?,
        liveWordCount: Int,
        liveTranscriptLagged: Bool,
        carriedChat: [ChatMessage],
        sourceType: Transcription.SourceType = .meeting
    ) {
        let sessionID = input.sessionID
        guard jobs[sessionID] == nil else { return }
        adjustCount(by: 1)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.jobs[sessionID] = nil
                self.adjustCount(by: -1)
            }
            var preparedOutput: MeetingRecordingOutput?
            var processingID: UUID?
            var lease: MeetingFinalizationOwnershipLease?
            do {
                if sourceType == .meeting {
                    let row: Transcription
                    switch input {
                    case .capture(let capture):
                        let ownershipClaimer = self.ownershipClaimer
                        lease = try await Task.detached(priority: .userInitiated) {
                            try ownershipClaimer.claimFinalizationOwnership(folderURL: capture.folderURL)
                        }.value
                        row = capture.makeProcessingTranscription()
                        let repo = self.transcriptionRepo
                        try await Task.detached(priority: .userInitiated) { try repo.save(row) }.value
                    case .prepared(let recording):
                        row = try await self.transcriptionService.prepareMeetingTranscription(recording: recording)
                    }
                    processingID = row.id
                    self.persistCarriedChat(carriedChat, for: row)
                    self.onMeetingProcessing()
                }
                // The source tracks are already durable. Mixing playback scales
                // with meeting length, so it must not hold up the next recording.
                let output: MeetingRecordingOutput
                switch input {
                case .prepared(let prepared): output = prepared
                case .capture(let capture): output = try await self.preparePlayback(capture)
                }
                preparedOutput = output
                var transcription = try await Observability.withOperationContext(operationContext) {
                    var base: Transcription
                    if let processingID {
                        base = try await self.transcriptionService.finalizeMeetingTranscription(
                            recording: output, updating: processingID, onProgress: nil
                        )
                    } else {
                        base = try await self.transcriptionService.transcribeMeeting(recording: output, onProgress: nil)
                    }
                    if sourceType != base.sourceType {
                        // transcribeMeeting has no notion of non-meeting callers
                        // (e.g. voice memos) and always tags .meeting; retag and
                        // persist before settlement so the row lands correctly.
                        base.sourceType = sourceType
                        try self.transcriptionRepo.save(base)
                    }
                    do {
                        try await self.meetingRecordingSettlement.settleCompletedTranscription(
                            folderURL: output.folderURL,
                            transcriptionID: base.id,
                            sessionID: output.sessionID
                        )
                    } catch {
                        guard processingID != nil else { throw error }
                        AudioCaptureDiagnostics.appendAsync(
                            "meeting_background_settlement_failed session=\(sessionID.uuidString) error_type=\(TelemetryErrorClassifier.classify(error))"
                        )
                    }
                    return base
                }

                transcription = await self.enhanceWithWhisperIfAvailable(transcription, output: output)

                if processingID == nil {
                    self.persistCarriedChat(carriedChat, for: transcription)
                }
                await self.release(lease)

                self.emitOperation(
                    operationContext: operationContext,
                    outcome: .success,
                    trigger: trigger,
                    output: output,
                    stage: .completeTranscription,
                    liveWordCount: liveWordCount,
                    liveTranscriptLagged: liveTranscriptLagged
                )
                self.onTranscriptionReady(transcription)
            } catch {
                Telemetry.send(.meetingRecordingFailed(
                    errorType: TelemetryErrorClassifier.classify(error),
                    errorDetail: TelemetryErrorClassifier.errorDetail(error)
                ))
                if let preparedOutput {
                    self.emitOperation(
                        operationContext: operationContext,
                        outcome: .failure,
                        trigger: trigger,
                        output: preparedOutput,
                        stage: .transcription,
                        liveWordCount: liveWordCount,
                        liveTranscriptLagged: liveTranscriptLagged,
                        errorType: TelemetryErrorClassifier.classify(error)
                    )
                }
                AudioCaptureDiagnostics.append(
                    "meeting_background_processing_failed session=\(sessionID.uuidString) error_type=\(TelemetryErrorClassifier.classify(error))"
                )
                if let processingID {
                    let repo = self.transcriptionRepo
                    do {
                        try await Task.detached(priority: .utility) {
                            guard try repo.fetch(id: processingID)?.status == .processing else { return }
                            try repo.updateStatus(
                                id: processingID,
                                status: error is CancellationError ? .cancelled : .error,
                                errorMessage: error is CancellationError ? nil : error.localizedDescription
                            )
                        }.value
                    } catch {
                        AudioCaptureDiagnostics.appendAsync(
                            "meeting_background_status_update_failed session=\(sessionID.uuidString)"
                        )
                    }
                    await self.release(lease)
                    self.onMeetingFailed(processingID)
                } else {
                    await self.release(lease)
                }
            }
        }
        jobs[sessionID] = task
    }

    // MARK: - Steps

    private func enhanceWithWhisperIfAvailable(
        _ transcription: Transcription,
        output: MeetingRecordingOutput
    ) async -> Transcription {
        guard WhisperEngine.isModelDownloaded() else { return transcription }
        do {
            return try await transcriptionService.retranscribeMeeting(
                existing: transcription,
                recording: output,
                speechEngineOverride: SpeechEngineSelection(engine: .whisper),
                onProgress: nil
            )
        } catch {
            // Enhancement is best-effort; keep the Parakeet result on failure.
            return transcription
        }
    }

    private func release(_ lease: MeetingFinalizationOwnershipLease?) async {
        guard let lease else { return }
        let ownershipClaimer = self.ownershipClaimer
        do {
            try await Task.detached(priority: .utility) {
                try ownershipClaimer.releaseFinalizationOwnership(lease)
            }.value
        } catch {
            AudioCaptureDiagnostics.appendAsync(
                "meeting_background_release_failed error_type=\(TelemetryErrorClassifier.classify(error))"
            )
        }
    }

    private func persistCarriedChat(_ messages: [ChatMessage], for transcription: Transcription) {
        guard !messages.isEmpty else { return }
        let firstUser = messages.first(where: { $0.role == .user })?.content ?? "Meeting chat"
        let conversation = ChatConversation(
            transcriptionId: transcription.id,
            title: String(firstUser.prefix(50))
        )
        do {
            try conversationRepo.save(conversation)
            try conversationRepo.updateMessages(id: conversation.id, messages: messages)
        } catch {
            // Best-effort: losing a carried-over live chat thread is preferable
            // to failing the whole background completion.
        }
    }

    // MARK: - Helpers

    private func adjustCount(by delta: Int) {
        processingCount = max(0, processingCount + delta)
        onProcessingCountChanged(processingCount)
    }

    private func emitOperation(
        operationContext: ObservabilityOperationContext,
        outcome: ObservabilityOutcome,
        trigger: TelemetryMeetingOperationTrigger?,
        output: MeetingRecordingOutput,
        stage: TelemetryMeetingOperationStage?,
        liveWordCount: Int?,
        liveTranscriptLagged: Bool?,
        errorType: String? = nil
    ) {
        let notes = output.userNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        Telemetry.send(.meetingOperation(
            operationID: operationContext.operationID,
            operationContext: operationContext,
            outcome: outcome,
            trigger: trigger,
            stage: stage,
            durationSeconds: output.durationSeconds,
            liveWordCount: liveWordCount,
            liveTranscriptLagged: liveTranscriptLagged,
            microphoneTrackPresent: output.sourceAlignment.microphone != nil,
            systemTrackPresent: output.sourceAlignment.system != nil,
            notesUsed: notes.map { !$0.isEmpty },
            notesLengthBucket: Observability.textLengthBucket(output.userNotes),
            errorType: errorType
        ))
    }
}
