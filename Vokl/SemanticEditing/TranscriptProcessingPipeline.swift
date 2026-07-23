import Foundation
import OSLog

struct TranscriptProcessingPipeline: Sendable {
    private static let logger = Logger(
        subsystem: "ru.starmel.Vokl",
        category: "SemanticEditing"
    )

    private let semanticEditingService: any SemanticEditingService
    private let shadowSemanticEditingService: any SemanticEditingService
    private let validator: TranscriptEditValidator
    private let planValidator: SourceFirstSemanticPlanValidator
    private let shadowRecorder: any SemanticEditingShadowRecording

    init(
        semanticEditingService: any SemanticEditingService = SemanticEditingServiceFactory.makeService(),
        shadowSemanticEditingService: (any SemanticEditingService)? = nil,
        validator: TranscriptEditValidator = TranscriptEditValidator(),
        planValidator: SourceFirstSemanticPlanValidator = SourceFirstSemanticPlanValidator(),
        shadowRecorder: any SemanticEditingShadowRecording = SemanticEditingShadowStore.shared
    ) {
        self.semanticEditingService = semanticEditingService
        self.shadowSemanticEditingService = shadowSemanticEditingService
            ?? SemanticEditingServiceFactory.makeService()
        self.validator = validator
        self.planValidator = planValidator
        self.shadowRecorder = shadowRecorder
    }

    func process(
        _ transcript: EngineTranscript,
        settings: Settings,
        purpose: TranscriptionPurpose,
        onStageChange: @escaping @Sendable (TranscriptionProcessingStage) -> Void = { _ in }
    ) async throws -> TranscriptionOutcome {
        guard transcript.detectedSpeech, !transcript.text.isEmpty else {
            return .noSpeech
        }

        if settings.semanticEditingPipelineVersion == .v4 {
            return try await processV4(
                transcript,
                settings: settings,
                purpose: purpose,
                onStageChange: onStageChange
            )
        }
        if settings.semanticEditingPipelineVersion == .v5Shadow {
            let delivered = try await processV4(
                transcript,
                settings: settings,
                purpose: purpose,
                onStageChange: onStageChange
            )
            let shadowRecorder = self.shadowRecorder
            let shadowPipeline = TranscriptProcessingPipeline(
                semanticEditingService: shadowSemanticEditingService,
                shadowSemanticEditingService: shadowSemanticEditingService,
                validator: validator,
                planValidator: planValidator,
                shadowRecorder: shadowRecorder
            )
            Task(priority: .background) { [self] in
                let startedAt = Date()
                let started = ContinuousClock().now
                var shadowSettings = settings
                shadowSettings.semanticEditingPipelineVersion = .v5
                do {
                    let shadow = try await shadowPipeline.process(
                        transcript,
                        settings: shadowSettings,
                        purpose: purpose
                    )
                    let record = SemanticEditingShadowRecord(
                        sourceText: transcript.text,
                        delivered: delivered,
                        shadow: shadow,
                        errorCode: nil,
                        startedAt: startedAt,
                        elapsedMilliseconds: self.elapsedMilliseconds(since: started),
                        attemptedShadowPipelineVersion:
                            SemanticEditingPipelineVersion.v5,
                        attemptedShadowPromptRevision:
                            SemanticEditingPromptRevision.v5OperationSelector
                    )
                    await Self.persistShadowRecord(record, using: shadowRecorder)
                } catch is CancellationError {
                    let record = SemanticEditingShadowRecord(
                        sourceText: transcript.text,
                        delivered: delivered,
                        shadow: nil,
                        errorCode: "canceled",
                        startedAt: startedAt,
                        elapsedMilliseconds: self.elapsedMilliseconds(since: started),
                        attemptedShadowPipelineVersion:
                            SemanticEditingPipelineVersion.v5,
                        attemptedShadowPromptRevision:
                            SemanticEditingPromptRevision.v5OperationSelector
                    )
                    await Self.persistShadowRecord(record, using: shadowRecorder)
                } catch {
                    let record = SemanticEditingShadowRecord(
                        sourceText: transcript.text,
                        delivered: delivered,
                        shadow: nil,
                        errorCode: "generationFailed",
                        startedAt: startedAt,
                        elapsedMilliseconds: self.elapsedMilliseconds(since: started),
                        attemptedShadowPipelineVersion:
                            SemanticEditingPipelineVersion.v5,
                        attemptedShadowPromptRevision:
                            SemanticEditingPromptRevision.v5OperationSelector
                    )
                    await Self.persistShadowRecord(record, using: shadowRecorder)
                }
            }
            return delivered
        }

        try Task.checkCancellation()
        onStageChange(.deterministicCleanup)

        let started = ContinuousClock().now
        let requestMetadata = SemanticEditingRequestMetadata(
            purpose: purpose,
            engineIdentifier: settings.selectedEngine
        )
        let hasAuthoritativeLanguage = transcript.outputLanguageCode != nil
            && transcript.localeProvenance.permitsLanguageSpecificSemanticEditing
        // Text-only language inference is useful metadata, but it must not
        // activate locale-specific source edits. Preparing under `und` keeps
        // the mandatory baseline byte-for-byte source-derived until the
        // eligibility result is returned below.
        let localeIdentifier = hasAuthoritativeLanguage
            ? (transcript.outputLanguageCode ?? "und")
            : "und"
        let locale = Locale(identifier: localeIdentifier)
        let prepared = planValidator.prepare(
            text: transcript.text,
            mode: settings.semanticEditingMode,
            locale: locale,
            removeFillerWords: settings.removeFillerWords,
            glossaryTerms: settings.semanticEditingGlossary
        )
        let isSemanticRoute = settings.semanticEditingEnabled
            && purpose == .dictation
            && !settings.showTimestamps
        // File import and disabled semantic editing retain the historical
        // filler-only behavior. Required correction/repetition operations are
        // activated for the source-first semantic route.
        let fillerParentIDs = Set(
            prepared.candidates.mandatoryHesitations.map(\.operationID)
        )
        let activeMandatory = isSemanticRoute
            ? prepared.mandatoryOperations
            : prepared.mandatoryOperations.filter {
                $0.kind == .mandatoryHesitation
                    || $0.parentOperationID.map(fillerParentIDs.contains) == true
            }
        let baseline = SourceEditLedger(snapshot: prepared.snapshot)
            .applyValidated(activeMandatory)
        let activePreparation = SourceFirstPreparation(
            snapshot: prepared.snapshot,
            candidates: prepared.candidates,
            mandatoryOperations: activeMandatory,
            optionalOperations: isSemanticRoute ? prepared.optionalOperations : [],
            derivedOperations: prepared.derivedOperations,
            baseline: baseline
        )
        let deterministicText = baseline.text
        var baselineDiagnostics = diagnostics(
            from: baseline,
            tokenEvidenceCount: transcript.tokenEvidence.count
        )
        baselineDiagnostics.runID = requestMetadata.requestID.uuidString
        baselineDiagnostics.tokenEvidenceSummary = tokenEvidenceSummary(
            transcript.tokenEvidence
        )
        baselineDiagnostics.phaseTimingsMilliseconds["deterministicBaseline"] =
            elapsedMilliseconds(since: started)

        guard settings.semanticEditingEnabled else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .disabled,
                requestSnapshot: prepared.snapshot,
                diagnostics: finishing(
                    baselineDiagnostics,
                    started: started
                ),
                pipelineVersion: SemanticEditingPipelineVersion.v5
            ))
        }

        guard purpose == .dictation, !settings.showTimestamps else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(nil),
                requestSnapshot: prepared.snapshot,
                diagnostics: finishing(
                    baselineDiagnostics,
                    started: started
                ),
                pipelineVersion: SemanticEditingPipelineVersion.v5
            ))
        }

        guard hasAuthoritativeLanguage else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(.unknownLanguage),
                requestSnapshot: prepared.snapshot,
                diagnostics: finishing(
                    baselineDiagnostics,
                    started: started
                ),
                pipelineVersion: SemanticEditingPipelineVersion.v5
            ))
        }

        guard settings.semanticEditingMode.supportsSpecializedEditing(locale: locale) else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(.unsupportedProfileLocale),
                requestSnapshot: prepared.snapshot,
                diagnostics: finishing(
                    baselineDiagnostics,
                    started: started
                ),
                pipelineVersion: SemanticEditingPipelineVersion.v5
            ))
        }

        let availability = await semanticEditingService.availability(for: locale)
        guard availability == .available else {
            let reason: SemanticEditingUnavailableReason?
            if case .unavailable(let unavailableReason) = availability {
                reason = unavailableReason
            } else {
                reason = nil
            }
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(reason),
                requestSnapshot: prepared.snapshot,
                diagnostics: finishing(
                    baselineDiagnostics,
                    started: started
                ),
                pipelineVersion: SemanticEditingPipelineVersion.v5
            ))
        }

        var editingResponseForFallback: SemanticEditingResponse?
        do {
            try Task.checkCancellation()
            onStageChange(.semanticEditing)
            let editingResponse = try await semanticEditingService.edit(
                SemanticEditingRequest(
                    text: deterministicText,
                    locale: locale,
                    removeFillerWords: settings.removeFillerWords,
                    mode: settings.semanticEditingMode,
                    glossaryTerms: settings.semanticEditingGlossary,
                    snapshot: prepared.snapshot,
                    mandatoryOperations: activePreparation.mandatoryOperations,
                    optionalOperations: activePreparation.optionalOperations,
                    derivedOperations: activePreparation.derivedOperations,
                    tokenEvidence: transcript.tokenEvidence,
                    pipelineVersion: SemanticEditingPipelineVersion.v5,
                    metadata: requestMetadata
                )
            )
            editingResponseForFallback = editingResponse
            if !editingResponse.transportDiagnosticCodes.isEmpty {
                Self.logger.notice(
                    "Semantic editing transport diagnostics: \(editingResponse.transportDiagnosticCodes.joined(separator: ","), privacy: .public)"
                )
            }

            try Task.checkCancellation()
            onStageChange(.validating)

            if let plan = editingResponse.semanticPlan {
                let application = planValidator.apply(
                    plan,
                    to: activePreparation,
                    mode: settings.semanticEditingMode,
                    locale: locale,
                    removeFillerWords: settings.removeFillerWords,
                    glossaryTerms: settings.semanticEditingGlossary,
                    tokenEvidence: transcript.tokenEvidence,
                    requiresASROwnership: true
                )
                var diagnostics = application.diagnostics
                diagnostics.runID = requestMetadata.requestID.uuidString
                diagnostics.tokenEvidenceSummary = tokenEvidenceSummary(
                    transcript.tokenEvidence
                )
                diagnostics.phaseTimingsMilliseconds["sourceFirstTotal"] =
                    elapsedMilliseconds(since: started)
                let deadlineFinalized = editingResponse.transportDiagnosticCodes
                    .contains("ops.deadlineFinalized")
                if deadlineFinalized {
                    diagnostics.baselineReason = "ops.deadlineFinalized"
                } else if plan.chunkOutcomes.contains(where: \.usedBaseline) {
                    diagnostics.baselineReason = plan.chunkOutcomes
                        .flatMap(\.diagnosticCodes).first ?? "ops.partialBaseline"
                }
                diagnostics.rejected.append(contentsOf: editingResponse
                    .transportDiagnosticCodes.map {
                        SemanticEditingDiagnosticDetail(
                            code: $0,
                            operationID: nil,
                            chunkIndex: nil,
                            detail: nil
                        )
                    })
                diagnostics = finishing(diagnostics, started: started)
                let outcome: SemanticEditingOutcome
                if !diagnostics.residualRequiredOperationIDs.isEmpty {
                    outcome = .degraded(.residualWork)
                } else if deadlineFinalized {
                    outcome = application.text == deterministicText
                        ? .degraded(.baselineOnly)
                        : .degraded(.partialChunkFailure)
                } else if plan.chunkOutcomes.contains(where: \.usedBaseline) {
                    outcome = application.text == deterministicText
                        ? .degraded(.baselineOnly)
                        : .degraded(.partialChunkFailure)
                } else if application.text == transcript.text,
                          application.appliedOperations.isEmpty {
                    outcome = .unchangedClean
                } else {
                    outcome = .edited
                }
                return .transcript(result(
                    transcript,
                    deterministicText: deterministicText,
                    finalText: application.text,
                    outcome: outcome,
                    semanticCandidateText: editingResponse.rawText,
                    semanticEditingMode: settings.semanticEditingMode,
                    semanticPromptVersion: SemanticEditingPromptRevision.v5OperationSelector,
                    validationReasonCodes: editingResponse.transportDiagnosticCodes
                        + diagnostics.reasonCodes,
                    requestSnapshot: prepared.snapshot,
                    diagnostics: diagnostics,
                    semanticEngineIdentifier: editingResponse.engineIdentifier,
                    semanticModelIdentifier: editingResponse.modelIdentifier,
                    pipelineVersion: SemanticEditingPipelineVersion.v5
                ))
            }

            // v4 rollback bridge: validate a full-text candidate against the
            // mandatory baseline. Because cleanup has already been committed
            // to the source ledger, restoring an unsafe v4 hunk cannot bring
            // removed filler back.
            let validation = try validate(
                source: deterministicText,
                response: editingResponse,
                mode: settings.semanticEditingMode,
                locale: locale,
                removeFillerWords: settings.removeFillerWords,
                glossaryTerms: settings.semanticEditingGlossary
            )

            if validation.wasSanitized {
                let reasonCodes = validation.reasonCounts
                    .map { "\($0.reason.logCode)=\($0.count)" }
                    .joined(separator: ",")
                Self.logger.notice(
                    "Semantic editing restored \(validation.revertedChangeCount, privacy: .public) unsafe change(s): \(reasonCodes, privacy: .public)"
                )
            }

            baselineDiagnostics.rejected.append(contentsOf: validation.reasonCounts
                .flatMap { reasonCount in
                    Array(repeating: reasonCount.reason.logCode, count: reasonCount.count)
                }.map {
                    SemanticEditingDiagnosticDetail(
                        code: "v4.\($0)",
                        operationID: nil,
                        chunkIndex: nil,
                        detail: nil
                    )
                })
            let completedDiagnostics = finishing(baselineDiagnostics, started: started)
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: validation.text,
                outcome: validation.wasSanitized
                    ? .sanitized(SemanticEditingSanitizationSummary(
                        revertedChangeCount: validation.revertedChangeCount,
                        reasons: validation.reasons,
                        preservedOriginal: validation.text == deterministicText
                    ))
                    : (validation.text == transcript.text && baseline.applied.isEmpty
                        ? .unchangedClean
                        : .edited),
                semanticCandidateText: editingResponse.rawText,
                semanticEditingMode: settings.semanticEditingMode,
                semanticPromptVersion: SemanticEditingPromptRevision.v5OperationSelector,
                validationReasonCodes: editingResponse.transportDiagnosticCodes
                    + validation.reasonCounts.flatMap { reasonCount in
                        Array(repeating: reasonCount.reason.logCode, count: reasonCount.count)
                    },
                requestSnapshot: prepared.snapshot,
                diagnostics: completedDiagnostics,
                semanticEngineIdentifier: editingResponse.engineIdentifier,
                semanticModelIdentifier: editingResponse.modelIdentifier,
                pipelineVersion: SemanticEditingPipelineVersion.v5
            ))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = SemanticEditingFallbackReason(error: error)
            Self.logger.error(
                "Semantic editing fell back: \(reason.logCode, privacy: .public)"
            )
            baselineDiagnostics.baselineReason = reason.logCode
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .fallback(reason),
                semanticCandidateText: editingResponseForFallback?.rawText,
                semanticEditingMode: settings.semanticEditingMode,
                semanticPromptVersion: SemanticEditingPromptRevision.v5OperationSelector,
                validationReasonCodes: editingResponseForFallback?
                    .transportDiagnosticCodes ?? [],
                requestSnapshot: prepared.snapshot,
                diagnostics: finishing(baselineDiagnostics, started: started),
                semanticEngineIdentifier: editingResponseForFallback?.engineIdentifier,
                semanticModelIdentifier: editingResponseForFallback?.modelIdentifier,
                pipelineVersion: SemanticEditingPipelineVersion.v5
            ))
        }
    }

    private static func persistShadowRecord(
        _ record: SemanticEditingShadowRecord,
        using recorder: any SemanticEditingShadowRecording
    ) async {
        do {
            try await recorder.append(record)
        } catch {
            // Shadow evidence must never alter delivered v4 output, but a
            // persistence failure must remain observable during rollout.
            logger.error("Failed to persist semantic-editing shadow evidence")
        }
    }

    /// Rollback implementation retained for one release. It intentionally
    /// preserves the v4 full-text generation/restoration contract while v5 is
    /// evaluated behind the internal pipeline flag.
    private func processV4(
        _ transcript: EngineTranscript,
        settings: Settings,
        purpose: TranscriptionPurpose,
        onStageChange: @escaping @Sendable (TranscriptionProcessingStage) -> Void
    ) async throws -> TranscriptionOutcome {
        try Task.checkCancellation()
        onStageChange(.deterministicCleanup)

        let deterministicText: String
        let shouldRunDeterministicFillerCleanup = settings.removeFillerWords
            && !(settings.semanticEditingEnabled
                && settings.semanticEditingMode != .general
                && purpose == .dictation)
        if shouldRunDeterministicFillerCleanup,
           let languageCode = transcript.outputLanguageCode {
            deterministicText = TranscriptCleanupService.shared.clean(
                transcript.text,
                languageCode: languageCode
            )
        } else {
            deterministicText = transcript.text
        }

        guard settings.semanticEditingEnabled else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .disabled,
                pipelineVersion: SemanticEditingPipelineVersion.v4
            ))
        }
        guard purpose == .dictation, !settings.showTimestamps else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(nil),
                pipelineVersion: SemanticEditingPipelineVersion.v4
            ))
        }
        guard let languageCode = transcript.outputLanguageCode,
              transcript.localeProvenance != .unknown else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(.unknownLanguage),
                pipelineVersion: SemanticEditingPipelineVersion.v4
            ))
        }

        let locale = Locale(identifier: languageCode)
        guard settings.semanticEditingMode.supportsSpecializedEditing(locale: locale) else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(.unsupportedProfileLocale),
                pipelineVersion: SemanticEditingPipelineVersion.v4
            ))
        }
        let availability = await semanticEditingService.availability(for: locale)
        guard availability == .available else {
            let reason: SemanticEditingUnavailableReason?
            if case .unavailable(let unavailableReason) = availability {
                reason = unavailableReason
            } else {
                reason = nil
            }
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(reason),
                pipelineVersion: SemanticEditingPipelineVersion.v4
            ))
        }

        var editingResponseForFallback: SemanticEditingResponse?
        do {
            try Task.checkCancellation()
            onStageChange(.semanticEditing)
            let editingResponse = try await semanticEditingService.edit(
                SemanticEditingRequest(
                    text: deterministicText,
                    locale: locale,
                    removeFillerWords: settings.removeFillerWords,
                    mode: settings.semanticEditingMode,
                    glossaryTerms: settings.semanticEditingGlossary,
                    pipelineVersion: SemanticEditingPipelineVersion.v4,
                    metadata: SemanticEditingRequestMetadata(
                        purpose: purpose,
                        engineIdentifier: settings.selectedEngine
                    )
                )
            )
            editingResponseForFallback = editingResponse
            if !editingResponse.transportDiagnosticCodes.isEmpty {
                Self.logger.notice(
                    "v4 semantic editing transport diagnostics: \(editingResponse.transportDiagnosticCodes.joined(separator: ","), privacy: .public)"
                )
            }

            try Task.checkCancellation()
            onStageChange(.validating)
            let validation = try validate(
                source: deterministicText,
                response: editingResponse,
                mode: settings.semanticEditingMode,
                locale: locale,
                removeFillerWords: settings.removeFillerWords,
                glossaryTerms: settings.semanticEditingGlossary
            )
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: validation.text,
                outcome: validation.wasSanitized
                    ? .sanitized(SemanticEditingSanitizationSummary(
                        revertedChangeCount: validation.revertedChangeCount,
                        reasons: validation.reasons,
                        preservedOriginal: validation.text == deterministicText
                    ))
                    : (validation.text == deterministicText ? .unchanged : .edited),
                semanticCandidateText: editingResponse.rawText,
                semanticEditingMode: settings.semanticEditingMode,
                semanticPromptVersion: SemanticEditingPromptCatalog.version(
                    for: settings.semanticEditingMode
                ),
                validationReasonCodes: editingResponse.transportDiagnosticCodes
                    + validation.reasonCounts.flatMap { reasonCount in
                        Array(
                            repeating: reasonCount.reason.logCode,
                            count: reasonCount.count
                        )
                    },
                semanticEngineIdentifier: editingResponse.engineIdentifier,
                semanticModelIdentifier: editingResponse.modelIdentifier,
                pipelineVersion: SemanticEditingPipelineVersion.v4
            ))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = SemanticEditingFallbackReason(error: error)
            Self.logger.error(
                "v4 semantic editing fell back: \(reason.logCode, privacy: .public)"
            )
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .fallback(reason),
                semanticCandidateText: editingResponseForFallback?.rawText,
                semanticEditingMode: settings.semanticEditingMode,
                semanticPromptVersion: SemanticEditingPromptCatalog.version(
                    for: settings.semanticEditingMode
                ),
                validationReasonCodes: editingResponseForFallback?
                    .transportDiagnosticCodes ?? [],
                semanticEngineIdentifier: editingResponseForFallback?.engineIdentifier,
                semanticModelIdentifier: editingResponseForFallback?.modelIdentifier,
                pipelineVersion: SemanticEditingPipelineVersion.v4
            ))
        }
    }

    private func result(
        _ transcript: EngineTranscript,
        deterministicText: String,
        finalText: String,
        outcome: SemanticEditingOutcome,
        semanticCandidateText: String? = nil,
        semanticEditingMode: SemanticEditingMode? = nil,
        semanticPromptVersion: String? = nil,
        validationReasonCodes: [String] = [],
        requestSnapshot: TranscriptSnapshot? = nil,
        diagnostics: SemanticEditingDiagnostics = SemanticEditingDiagnostics(),
        semanticEngineIdentifier: String? = nil,
        semanticModelIdentifier: String? = nil,
        pipelineVersion: String? = nil
    ) -> ProcessedTranscription {
        var persistedDiagnostics = diagnostics
        if let requestSnapshot {
            persistedDiagnostics.requestSnapshot = SemanticEditingSnapshotRecord(
                snapshot: requestSnapshot
            )
        }
        return ProcessedTranscription(
            engineText: transcript.text,
            deterministicText: deterministicText,
            finalText: finalText,
            semanticEditingOutcome: outcome,
            semanticCandidateText: semanticCandidateText,
            semanticEditingMode: semanticEditingMode,
            semanticPromptVersion: semanticPromptVersion,
            validationReasonCodes: validationReasonCodes,
            engineConfidence: transcript.confidence,
            requestSnapshot: requestSnapshot,
            semanticEditingDiagnostics: persistedDiagnostics,
            semanticEngineIdentifier: semanticEngineIdentifier,
            semanticModelIdentifier: semanticModelIdentifier,
            pipelineVersion: pipelineVersion
        )
    }

    private func diagnostics(
        from application: SourceEditApplication,
        tokenEvidenceCount: Int
    ) -> SemanticEditingDiagnostics {
        var diagnostics = SemanticEditingDiagnostics(
            appliedOperationIDs: application.applied.map(\.id),
            appliedOperationRecords: application.applied.map {
                SemanticEditingOperationRecord(operation: $0)
            },
            tokenEvidenceCount: tokenEvidenceCount
        )
        diagnostics.rejected = application.rejected.map { rejection in
            SemanticEditingDiagnosticDetail(
                code: ledgerCode(rejection.reason),
                operationID: rejection.operation.id,
                chunkIndex: nil,
                detail: nil
            )
        }
        diagnostics.rejectedOperationRecords = application.rejected.map { rejection in
            SemanticEditingOperationRecord(
                operation: rejection.operation,
                rejectionCode: ledgerCode(rejection.reason)
            )
        }
        return diagnostics
    }

    private func finishing(
        _ diagnostics: SemanticEditingDiagnostics,
        started: ContinuousClock.Instant
    ) -> SemanticEditingDiagnostics {
        var result = diagnostics
        result.elapsedMilliseconds = elapsedMilliseconds(since: started)
        result.phaseTimingsMilliseconds["total"] = result.elapsedMilliseconds
        return result
    }

    private func elapsedMilliseconds(
        since started: ContinuousClock.Instant
    ) -> Int {
        let duration = started.duration(to: ContinuousClock().now)
        let components = duration.components
        let milliseconds = components.seconds * 1_000
            + components.attoseconds / 1_000_000_000_000_000
        return Int(clamping: milliseconds)
    }

    private func tokenEvidenceSummary(
        _ evidence: [EngineTranscriptTokenEvidence]
    ) -> SemanticEditingTokenEvidenceSummary {
        let mean: Float? = evidence.isEmpty
            ? nil
            : evidence.reduce(0) { $0 + $1.confidence } / Float(evidence.count)
        return SemanticEditingTokenEvidenceSummary(
            tokenCount: evidence.count,
            tokensWithAlternatives: evidence.filter { !$0.alternatives.isEmpty }.count,
            meanConfidence: mean
        )
    }

    private func ledgerCode(_ error: SourceEditLedgerError) -> String {
        switch error {
        case .outOfBounds: return "ops.outOfBounds"
        case .staleSnapshot: return "ops.staleSnapshot"
        case .duplicateID: return "ops.duplicateID"
        case .protectedIntersection: return "ops.protectedIntersection"
        case .sourceMismatch: return "ops.sourceMismatch"
        case .overlappingOperation: return "ops.overlap"
        case .inactiveDependent: return "ops.inactiveDependent"
        }
    }

    private func validate(
        source: String,
        response: SemanticEditingResponse,
        mode: SemanticEditingMode,
        locale: Locale,
        removeFillerWords: Bool,
        glossaryTerms: [String]
    ) throws -> TranscriptEditValidationResult {
        guard let plan = response.validationPlan else {
            return try validator.validateAndSanitize(
                source: source,
                candidate: response.text,
                mode: mode,
                locale: locale,
                removeFillerWords: removeFillerWords,
                glossaryTerms: glossaryTerms
            )
        }
        guard plan.reconstructedSource == source,
              plan.assemble(plan.chunks.map(\.candidate)) == response.text else {
            throw TranscriptEditValidationError.unsafeSubstitution
        }

        var editedChunks: [String] = []
        var revertedChangeCount = 0
        var orderedReasons: [TranscriptEditValidationError] = []
        var reasonCounts: [String: Int] = [:]

        for chunk in plan.chunks {
            do {
                let result = try validator.validateAndSanitize(
                    source: chunk.source,
                    candidate: chunk.candidate,
                    mode: mode,
                    locale: locale,
                    scope: chunk.scope,
                    removeFillerWords: removeFillerWords,
                    glossaryTerms: glossaryTerms
                )
                editedChunks.append(result.text)
                revertedChangeCount += result.revertedChangeCount
                for reasonCount in result.reasonCounts {
                    let code = reasonCount.reason.logCode
                    if reasonCounts[code] == nil {
                        orderedReasons.append(reasonCount.reason)
                    }
                    reasonCounts[code, default: 0] += reasonCount.count
                }
            } catch let reason as TranscriptEditValidationError {
                // A catastrophic candidate in one chunk must not discard
                // independently validated edits in other chunks.
                editedChunks.append(chunk.source)
                revertedChangeCount += 1
                let code = reason.logCode
                if reasonCounts[code] == nil {
                    orderedReasons.append(reason)
                }
                reasonCounts[code, default: 0] += 1
            }
        }

        let combinedReasonCounts = orderedReasons.map { reason in
            TranscriptEditValidationReasonCount(
                reason: reason,
                count: reasonCounts[reason.logCode, default: 0]
            )
        }
        return TranscriptEditValidationResult(
            text: plan.assemble(editedChunks),
            revertedChangeCount: revertedChangeCount,
            reasons: combinedReasonCounts.map(\.reason),
            reasonCounts: combinedReasonCounts
        )
    }
}
