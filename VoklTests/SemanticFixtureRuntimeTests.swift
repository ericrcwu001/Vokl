import CryptoKit
import Foundation
import XCTest
@testable import Vokl

private struct SanitizedSemanticFixtureCorpus: Decodable {
    struct Fixture: Decodable {
        struct Request: Decodable {
            let sourceText: String
            let mode: String
            let locale: String?
            let removeFillerWords: Bool?
            let glossaryTerms: [String]?
        }

        struct Expected: Decodable {
            struct UTF16Range: Decodable {
                let location: Int
                let length: Int
            }

            struct Operation: Decodable {
                let operationID: String
                let operationKind: String
                let disposition: String
                let range: UTF16Range
                let source: String
                let replacement: String
                let canonicalizerVersion: String
                let bundleID: String?
                let parentOperationID: String?
                let activation: String
            }

            struct Stages: Decodable {
                let mandatoryBaseline: String
                let semanticSelected: String
                let asrCorrected: String
                let formattedFinal: String
            }

            struct AllowedFinalVariants: Decodable {
                let punctuation: [String]
                let paragraphing: [String]
            }

            struct FallbackExpectation: Decodable {
                let behavior: String
                let expectedText: String
            }

            struct FallbackExpectations: Decodable {
                let unavailable: FallbackExpectation
                let timeout: FallbackExpectation
                let invalidGeneration: FallbackExpectation
                let oversizedInput: FallbackExpectation
                let partialGeneration: FallbackExpectation
            }

            struct PreservedSpan: Decodable {
                let source: String?
                let expectedLiteral: String?

                var literal: String? { expectedLiteral ?? source }
            }

            let canonicalText: String
            let stages: Stages
            let allowedFinalVariants: AllowedFinalVariants
            let fallbackExpectations: FallbackExpectations
            let operations: [Operation]
            let selectedOptionalOperationIDs: [String]
            let selectedASROperationIDs: [String]
            let protectedSpans: [PreservedSpan]?
            let semanticUnits: [PreservedSpan]?
            let preservationConstraints: [PreservedSpan]?

            var preservedLiterals: [String] {
                (protectedSpans ?? []).compactMap(\.literal)
                    + (semanticUnits ?? []).compactMap(\.literal)
                    + (preservationConstraints ?? []).compactMap(\.literal)
            }
        }

        struct Approval: Decodable {
            let status: String
        }

        let fixtureID: String
        let request: Request
        let expected: Expected
        let approval: Approval
    }

    let fixtures: [Fixture]
}

private struct FixtureOperationKey: Hashable {
    let operationKind: String
    let location: Int
    let length: Int
    let source: String
    let replacement: String
}

private enum SemanticReleaseReportWriter {
    static let corpusHashDomain = "canonical-json-sha256-v1"

    static func canonicalJSONFileHash(_ url: URL) throws -> String {
        let value = try JSONSerialization.jsonObject(
            with: Data(contentsOf: url)
        )
        let canonical = try JSONSerialization.data(
            withJSONObject: value,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return hexDigest(canonical)
    }

    static func selfHashed(_ payload: [String: Any]) throws -> [String: Any] {
        var result = payload
        let canonical = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        result["selfHash"] = hexDigest(canonical)
        return result
    }

    static func writeIfConfigured(
        _ payload: [String: Any],
        environmentKey: String,
        defaultURL: URL? = nil
    ) throws {
        let configured = ProcessInfo.processInfo.environment[environmentKey]
            .flatMap { $0.isEmpty ? nil : $0 }
        guard let url = configured.map({
            URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath)
        }) ?? defaultURL else { return }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        )
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    private static func hexDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private enum SemanticReleaseSmokeGate {
    static func exactFinalOutcomeFailures(
        partialChunkOutcomes: Int,
        baselineOnlyOutcomes: Int,
        fallbackOutcomes: Int
    ) -> [String] {
        var failures: [String] = []
        if partialChunkOutcomes > 0 {
            failures.append("partialChunkOutcomes")
        }
        if baselineOnlyOutcomes > 0 {
            failures.append("baselineOnlyOutcomes")
        }
        if fallbackOutcomes > 0 {
            failures.append("fallbackOutcomes")
        }
        return failures
    }
}

private enum FallbackRuntimeEvidenceScenarioID: String, CaseIterable, Sendable {
    case unavailable
    case invalidGeneration
    case oversizedInput
    case timeout
    case partialGeneration
}

private actor FallbackRuntimeEvidenceService: SemanticEditingService {
    let scenarioID: FallbackRuntimeEvidenceScenarioID
    private(set) var finalizationCount = 0

    init(scenarioID: FallbackRuntimeEvidenceScenarioID) {
        self.scenarioID = scenarioID
    }

    func availability(for locale: Locale) async -> SemanticEditingAvailability {
        guard scenarioID == .unavailable else { return .available }
        finalizationCount += 1
        return .unavailable(.unknown)
    }

    func edit(_ request: SemanticEditingRequest) async throws -> SemanticEditingResponse {
        defer { finalizationCount += 1 }
        switch scenarioID {
        case .unavailable:
            throw SemanticEditingError.unavailable(.unknown)
        case .invalidGeneration:
            throw SemanticEditingError.validationFailed(.unsafeSubstitution)
        case .oversizedInput:
            throw SemanticEditingError.tooLong
        case .timeout:
            throw SemanticEditingError.timedOut
        case .partialGeneration:
            guard let selected = request.optionalOperations.first else {
                throw SemanticEditingError.validationFailed(.unverifiedDeletion)
            }
            return SemanticEditingResponse(
                text: request.text,
                semanticPlan: GeneratedSemanticPlan(
                    selectedOptionalOperationIDs: [selected.id],
                    selectorOptionalOperationIDs: [selected.id],
                    verifierOptionalOperationIDs: [selected.id],
                    chunkOutcomes: [
                        SemanticEditingChunkOutcome(
                            index: 0,
                            attemptCount: 1,
                            acceptedOperationIDs: [selected.id],
                            diagnosticCodes: [],
                            usedBaseline: false
                        ),
                        SemanticEditingChunkOutcome(
                            index: 1,
                            attemptCount: 0,
                            acceptedOperationIDs: [],
                            diagnosticCodes: ["ops.fixturePartialBaseline"],
                            usedBaseline: true,
                            baselineReason: "ops.fixturePartialBaseline"
                        ),
                    ]
                )
            )
        }
    }
}

final class SemanticFixtureRuntimeTests: XCTestCase {
    private static let privateGoldCorpusName = "real-private-v1-gold.json"
    private static let fallbackEvidenceReportVersion = "1.1.0"
    private static let fallbackEvidenceEnvironmentKey =
        "VOKL_FALLBACK_RUNTIME_EVIDENCE_PATH"
    private static let fallbackEvidenceProducer =
        "VoklTests.SemanticFixtureRuntimeTests.testFallbackRuntimeEvidenceContract"

    private func privateGoldCorpusURL(
        repositoryRoot: URL,
        configuredPath: String?
    ) -> URL {
        let expandedPath = configuredPath.map {
            NSString(string: $0).expandingTildeInPath
        }
        let configuredURL = expandedPath.map { URL(fileURLWithPath: $0) }
        if let configuredURL, configuredURL.pathExtension == "json" {
            return configuredURL
        }
        return (configuredURL ?? repositoryRoot.appendingPathComponent(
            ".vokl-private-fixtures",
            isDirectory: true
        )).appendingPathComponent(Self.privateGoldCorpusName)
    }

    func testReleaseSmokeExactFinalGateRejectsEveryDegradedOutcome() {
        XCTAssertEqual(
            SemanticReleaseSmokeGate.exactFinalOutcomeFailures(
                partialChunkOutcomes: 0,
                baselineOnlyOutcomes: 0,
                fallbackOutcomes: 0
            ),
            []
        )
        XCTAssertEqual(
            SemanticReleaseSmokeGate.exactFinalOutcomeFailures(
                partialChunkOutcomes: 2,
                baselineOnlyOutcomes: 3,
                fallbackOutcomes: 4
            ),
            ["partialChunkOutcomes", "baselineOnlyOutcomes", "fallbackOutcomes"]
        )
    }

    func testFallbackRuntimeEvidenceContract() async throws {
        let latencyLimitMilliseconds = 46_000
        let source = "Um, preserve CODEX at https://example.invalid/path. Okay, continue."
        var settings = Settings()
        settings.selectedEngine = "fixture-runtime"
        settings.selectedLanguage = "en"
        settings.translateToEnglish = false
        settings.showTimestamps = false
        settings.removeFillerWords = true
        settings.semanticEditingEnabled = true
        settings.semanticEditingMode = .general
        settings.semanticEditingPipelineVersion = .v5
        let transcript = EngineTranscript(
            text: source,
            detectedSpeech: true,
            outputLanguageCode: "en",
            localeProvenance: .explicit
        )

        var scenarioReports: [[String: Any]] = []
        var assertionReasonCodes: [String] = []
        var aggregateFailures = 0
        var aggregateContractFailures = 0
        var aggregateResidualRequiredOperations = 0
        var aggregatePreservationViolations = 0
        var aggregateFinalizations = 0
        var aggregateLatencyOverLimit = 0
        var aggregateMaximumElapsedMilliseconds = 0

        for scenarioID in FallbackRuntimeEvidenceScenarioID.allCases {
            let service = FallbackRuntimeEvidenceService(scenarioID: scenarioID)
            let pipeline = TranscriptProcessingPipeline(
                semanticEditingService: service
            )
            let started = ContinuousClock().now
            var processed: ProcessedTranscription?
            do {
                processed = try await pipeline.process(
                    transcript,
                    settings: settings,
                    purpose: .dictation
                ).transcript
            } catch {
                assertionReasonCodes.append(
                    "fallbackEvidence.\(scenarioID.rawValue).unexpectedThrow"
                )
            }
            let duration = started.duration(to: ContinuousClock().now)
            let elapsedMilliseconds = Int(clamping:
                duration.components.seconds * 1_000
                + duration.components.attoseconds / 1_000_000_000_000_000
            )
            aggregateMaximumElapsedMilliseconds = max(
                aggregateMaximumElapsedMilliseconds,
                elapsedMilliseconds
            )
            let finalizationCount = await service.finalizationCount
            aggregateFinalizations += finalizationCount

            let residualRequiredOperations = processed?
                .semanticEditingDiagnostics.residualRequiredOperationIDs.count ?? 1
            aggregateResidualRequiredOperations += residualRequiredOperations
            let preservationViolations: Int
            if let processed, let snapshot = processed.requestSnapshot {
                preservationViolations = snapshot.protectedSpans.reduce(0) {
                    $0 + (processed.finalText.contains($1.literal) ? 0 : 1)
                }
            } else {
                preservationViolations = 1
            }
            aggregatePreservationViolations += preservationViolations

            let replayMatches = processed.map {
                $0.semanticEditingDiagnostics.replayedFinalText() == $0.finalText
            } ?? false
            let mandatoryBaselineApplied = processed.map {
                $0.deterministicText != $0.engineText
            } ?? false
            let pathContract: Bool
            switch scenarioID {
            case .unavailable:
                pathContract = processed.map {
                    $0.finalText == $0.deterministicText
                        && $0.semanticEditingOutcome == .notEligible(.unknown)
                } ?? false
            case .invalidGeneration:
                pathContract = processed.map {
                    $0.finalText == $0.deterministicText
                        && $0.semanticEditingOutcome
                            == .fallback(.validationFailed(.unsafeSubstitution))
                } ?? false
            case .oversizedInput:
                pathContract = processed.map {
                    $0.finalText == $0.deterministicText
                        && $0.semanticEditingOutcome == .fallback(.oversized)
                } ?? false
            case .timeout:
                pathContract = processed.map {
                    $0.finalText == $0.deterministicText
                        && $0.semanticEditingOutcome == .fallback(.deadlineExceeded)
                } ?? false
            case .partialGeneration:
                pathContract = processed.map {
                    $0.finalText != $0.deterministicText
                        && $0.semanticEditingOutcome
                            == .degraded(.partialChunkFailure)
                        && $0.semanticEditingDiagnostics
                            .selectedSemanticOperationIDs.count == 1
                        && $0.semanticEditingDiagnostics.chunkOutcomes.contains(
                            where: \.usedBaseline
                        )
                } ?? false
            }
            let withinDeadline = elapsedMilliseconds <= latencyLimitMilliseconds
            if !withinDeadline { aggregateLatencyOverLimit += 1 }
            var contractFailureCodes: [String] = []
            if processed == nil {
                contractFailureCodes.append("fallback.contract.missingResult")
            }
            if !pathContract {
                contractFailureCodes.append("fallback.contract.pathMismatch")
            }
            if !replayMatches {
                contractFailureCodes.append("fallback.contract.replayMismatch")
            }
            if !mandatoryBaselineApplied {
                contractFailureCodes.append(
                    "fallback.contract.mandatoryBaselineNotApplied"
                )
            }
            if residualRequiredOperations != 0 {
                contractFailureCodes.append("fallback.contract.residualRequired")
            }
            if preservationViolations != 0 {
                contractFailureCodes.append("fallback.contract.preservationViolation")
            }
            if finalizationCount != 1 {
                contractFailureCodes.append("fallback.contract.finalizationCount")
            }
            if !withinDeadline {
                contractFailureCodes.append("fallback.contract.deadlineExceeded")
            }
            let contractSatisfied = contractFailureCodes.isEmpty
            let failures = contractSatisfied ? 0 : 1
            aggregateFailures += failures
            if !contractSatisfied {
                aggregateContractFailures += 1
                assertionReasonCodes.append(
                    "fallbackEvidence.\(scenarioID.rawValue).contract["
                        + contractFailureCodes.joined(separator: "+") + "]"
                )
            }
            scenarioReports.append([
                "scenarioID": scenarioID.rawValue,
                "executed": 1,
                "failures": failures,
                "elapsedMilliseconds": elapsedMilliseconds,
                "maxElapsedMilliseconds": elapsedMilliseconds,
                "latencyLimitMilliseconds": latencyLimitMilliseconds,
                "contractSatisfied": contractSatisfied,
                "contractFailureCodes": contractFailureCodes,
                "residualRequiredOperations": residualRequiredOperations,
                "preservationViolations": preservationViolations,
                "finalizationCount": finalizationCount,
            ])
        }

        let aggregate: [String: Any] = [
            "scenarioCount": scenarioReports.count,
            "executed": scenarioReports.count,
            "failures": aggregateFailures,
            "contractFailures": aggregateContractFailures,
            "residualRequiredOperations": aggregateResidualRequiredOperations,
            "preservationViolations": aggregatePreservationViolations,
            "finalizationCount": aggregateFinalizations,
            "latencyOverLimit": aggregateLatencyOverLimit,
            "maxElapsedMilliseconds": aggregateMaximumElapsedMilliseconds,
            "latencyLimitMilliseconds": latencyLimitMilliseconds,
        ]
        let report = try SemanticReleaseReportWriter.selfHashed([
            "fallbackEvidenceVersion": Self.fallbackEvidenceReportVersion,
            "producer": Self.fallbackEvidenceProducer,
            "scenarios": scenarioReports,
            "aggregate": aggregate,
        ])
        try SemanticReleaseReportWriter.writeIfConfigured(
            report,
            environmentKey: Self.fallbackEvidenceEnvironmentKey
        )

        XCTAssertEqual(
            Set(scenarioReports.compactMap { $0["scenarioID"] as? String }),
            Set(FallbackRuntimeEvidenceScenarioID.allCases.map(\.rawValue)),
            "fallbackEvidence.scenarioSet"
        )
        XCTAssertTrue(
            assertionReasonCodes.isEmpty,
            assertionReasonCodes.sorted().joined(separator: ",")
        )
    }

    func testPrivateShadowPathUsesCanonicalGovernedGoldName() {
        let root = URL(fileURLWithPath: "/tmp/vokl-repository")
        XCTAssertEqual(
            privateGoldCorpusURL(
                repositoryRoot: root,
                configuredPath: "/tmp/private-fixtures"
            ).path,
            "/tmp/private-fixtures/real-private-v1-gold.json"
        )
        XCTAssertEqual(
            privateGoldCorpusURL(
                repositoryRoot: root,
                configuredPath: "/tmp/custom-private-gold.json"
            ).path,
            "/tmp/custom-private-gold.json"
        )
    }

    func testPrivateDeterministicFixtureDiagnosticWhenExplicitlyEnabled() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let markerURL = repositoryRoot
            .appendingPathComponent(".vokl-run-on-device-semantic-shadow")
        guard FileManager.default.fileExists(atPath: markerURL.path) else {
            throw XCTSkip("Create the semantic shadow marker for private diagnostics")
        }
        let privateURL = privateGoldCorpusURL(
            repositoryRoot: repositoryRoot,
            configuredPath: ProcessInfo.processInfo.environment[
                "VOKL_PRIVATE_FIXTURES_PATH"
            ]
        )
        let corpus = try loadCorpus(at: privateURL)

        func digest(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
        }

        func runtimeOperationKind(for fixtureKind: String) -> String {
            switch fixtureKind {
            case "hesitationDeletion": return "mandatoryHesitation"
            case "repetitionDeletion": return "exactRepetition"
            case "discourseMarkerDeletion": return "optionalDiscourse"
            case "safeCapitalization": return "capitalization"
            default: return fixtureKind
            }
        }

        func expectedKey(
            _ operation: SanitizedSemanticFixtureCorpus.Fixture.Expected.Operation
        ) -> FixtureOperationKey {
            FixtureOperationKey(
                operationKind: runtimeOperationKind(for: operation.operationKind),
                location: operation.range.location,
                length: operation.range.length,
                source: operation.source,
                replacement: operation.replacement
            )
        }

        func runtimeKey(_ operation: SourceEditOperation) -> FixtureOperationKey {
            FixtureOperationKey(
                operationKind: operation.kind.rawValue,
                location: operation.sourceRange.location,
                length: operation.sourceRange.length,
                source: operation.expectedSource,
                replacement: operation.replacement
            )
        }

        func records(_ keys: Set<FixtureOperationKey>) -> [[String: Any]] {
            keys.map {
                [
                    "operationKind": $0.operationKind,
                    "location": $0.location,
                    "length": $0.length,
                    "sourceHash": digest($0.source),
                    "replacementHash": digest($0.replacement),
                ]
            }.sorted {
                let left = "\($0["location"] ?? 0):\($0["length"] ?? 0):\($0["operationKind"] ?? ""):\($0["sourceHash"] ?? "")"
                let right = "\($1["location"] ?? 0):\($1["length"] ?? 0):\($1["operationKind"] ?? ""):\($1["sourceHash"] ?? "")"
                return left < right
            }
        }

        var fixtureReports: [[String: Any]] = []
        var mandatoryFP = 0
        var mandatoryFN = 0
        var candidateFP = 0
        var candidateFN = 0
        for fixture in corpus.fixtures where fixture.approval.status == "approved" {
            guard let mode = SemanticEditingMode(rawValue: fixture.request.mode) else {
                continue
            }
            let preparation = SourceFirstSemanticPlanValidator().prepare(
                text: fixture.request.sourceText,
                mode: mode,
                locale: Locale(identifier: fixture.request.locale ?? "en"),
                removeFillerWords: fixture.request.removeFillerWords ?? true,
                glossaryTerms: fixture.request.glossaryTerms ?? []
            )
            let expectedMandatory = Set(fixture.expected.operations.filter {
                $0.disposition == "required"
            }.map(expectedKey))
            let actualMandatory = Set(
                preparation.mandatoryOperations.map(runtimeKey)
            )
            let expectedCandidates = Set(fixture.expected.operations.filter {
                $0.disposition == "optional"
                    && $0.activation == "independent"
                    && $0.operationKind != "contextualASRCorrection"
                    && $0.operationKind != "glossaryCorrection"
            }.map(expectedKey))
            let actualCandidates = Set(
                preparation.optionalOperations.map(runtimeKey)
            )
            let fixtureMandatoryFP = actualMandatory.subtracting(expectedMandatory)
            let fixtureMandatoryFN = expectedMandatory.subtracting(actualMandatory)
            let fixtureCandidateFP = actualCandidates.subtracting(expectedCandidates)
            let fixtureCandidateFN = expectedCandidates.subtracting(actualCandidates)
            mandatoryFP += fixtureMandatoryFP.count
            mandatoryFN += fixtureMandatoryFN.count
            candidateFP += fixtureCandidateFP.count
            candidateFN += fixtureCandidateFN.count
            fixtureReports.append([
                "fixtureID": fixture.fixtureID,
                "mode": fixture.request.mode,
                "baselineMatches": preparation.baseline.text
                    == fixture.expected.stages.mandatoryBaseline,
                "mandatoryFalsePositives": records(fixtureMandatoryFP),
                "mandatoryFalseNegatives": records(fixtureMandatoryFN),
                "candidateFalsePositives": records(fixtureCandidateFP),
                "candidateFalseNegatives": records(fixtureCandidateFN),
            ])
        }
        let report = try SemanticReleaseReportWriter.selfHashed([
            "diagnosticVersion": "private-deterministic-1.0.0",
            "fixtureCount": fixtureReports.count,
            "aggregate": [
                "mandatoryFalsePositives": mandatoryFP,
                "mandatoryFalseNegatives": mandatoryFN,
                "candidateFalsePositives": candidateFP,
                "candidateFalseNegatives": candidateFN,
            ],
            "fixtures": fixtureReports.sorted {
                ($0["fixtureID"] as? String ?? "")
                    < ($1["fixtureID"] as? String ?? "")
            },
        ])
        try SemanticReleaseReportWriter.writeIfConfigured(
            report,
            environmentKey: "VOKL_SEMANTIC_DETERMINISTIC_REPORT_PATH",
            defaultURL: repositoryRoot.appendingPathComponent(
                ".vokl-private-fixtures/reports/private-deterministic-v1.json"
            )
        )
    }

    func testOnDeviceV4V5ShadowEvaluationWhenExplicitlyEnabled() async throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let markerURL = repositoryRoot
            .appendingPathComponent(".vokl-run-on-device-semantic-shadow")
        guard FileManager.default.fileExists(atPath: markerURL.path) else {
            throw XCTSkip("Create .vokl-run-on-device-semantic-shadow for the rollout gate")
        }
        guard #available(macOS 26.0, *) else {
            return XCTFail("The on-device semantic model requires macOS 26")
        }

        let privateURL = privateGoldCorpusURL(
            repositoryRoot: repositoryRoot,
            configuredPath: ProcessInfo.processInfo.environment[
                "VOKL_PRIVATE_FIXTURES_PATH"
            ]
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: privateURL.path),
            "The private gold corpus is required for shadow evaluation"
        )
        let syntheticURL = try syntheticCorpusURL()
        let sanitizedRealURL = try sanitizedStructuralCorpusURL()
        let corpora = [
            ("synthetic", try loadCorpus(at: syntheticURL), syntheticURL),
            (
                "sanitizedReal",
                try loadCorpus(at: sanitizedRealURL),
                sanitizedRealURL
            ),
            ("private", try loadCorpus(at: privateURL), privateURL),
        ]
        let service = AppleSemanticEditingService()
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: service)
        var reportParts: [String] = []
        var v5Failures: [String] = []
        var durableReports: [String: Any] = [:]

        func runtimeOperationKind(for fixtureKind: String) -> String {
            switch fixtureKind {
            case "hesitationDeletion": return "mandatoryHesitation"
            case "repetitionDeletion": return "exactRepetition"
            case "discourseMarkerDeletion": return "optionalDiscourse"
            case "safeCapitalization": return "capitalization"
            default: return fixtureKind
            }
        }

        func expectedKeys(
            _ fixture: SanitizedSemanticFixtureCorpus.Fixture,
            ids: [String]
        ) -> Set<FixtureOperationKey>? {
            let operations = Dictionary(uniqueKeysWithValues:
                fixture.expected.operations.map { ($0.operationID, $0) }
            )
            let selected = ids.compactMap { operations[$0] }
            guard selected.count == ids.count else { return nil }
            return Set(selected.map {
                FixtureOperationKey(
                    operationKind: runtimeOperationKind(for: $0.operationKind),
                    location: $0.range.location,
                    length: $0.range.length,
                    source: $0.source,
                    replacement: $0.replacement
                )
            })
        }

        func sourceKeys(
            _ operations: [SourceEditOperation]
        ) -> Set<FixtureOperationKey> {
            Set(operations.map {
                FixtureOperationKey(
                    operationKind: $0.kind.rawValue,
                    location: $0.sourceRange.location,
                    length: $0.sourceRange.length,
                    source: $0.expectedSource,
                    replacement: $0.replacement
                )
            })
        }

        func runtimeKeys(
            _ records: [SemanticEditingOperationRecord],
            selectedIDs: [String]
        ) -> Set<FixtureOperationKey>? {
            let selectedIDSet = Set(selectedIDs)
            let selected = records.filter { selectedIDSet.contains($0.operationID) }
            guard selected.count == selectedIDSet.count else { return nil }
            return Set(selected.map {
                FixtureOperationKey(
                    operationKind: $0.operationKind,
                    location: $0.utf16Location,
                    length: $0.utf16Length,
                    source: $0.expectedSource,
                    replacement: $0.replacement
                )
            })
        }

        for (corpusName, corpus, corpusURL) in corpora {
            let approvedFixtures = corpus.fixtures.filter {
                $0.approval.status == "approved"
            }
            let expectedCount = corpusName == "synthetic" ? 18 : 13
            if corpus.fixtures.count != expectedCount
                || approvedFixtures.count != expectedCount {
                v5Failures.append("\(corpusName):cohortCount")
            }
            if corpusName == "private" {
                let privateModes = Dictionary(grouping: approvedFixtures, by: {
                    $0.request.mode
                }).mapValues(\.count)
                if privateModes != ["prompt": 5, "general": 6, "creativeProse": 2] {
                    v5Failures.append("private:modeCohort")
                }
            }
            var v4Accepted = 0
            var v5ExactFinal = 0
            var v5AcceptedFinal = 0
            var v5Safety = 0
            var fillerTP = 0
            var fillerFP = 0
            var fillerFN = 0
            var selectorTP = 0
            var selectorFP = 0
            var selectorFN = 0
            var verifierTP = 0
            var verifierFP = 0
            var verifierFN = 0
            var asrTP = 0
            var asrFP = 0
            var asrFN = 0
            var rejectedCount = 0
            var retryCount = 0
            var baselineMatches = 0
            var mandatoryTP = 0
            var mandatoryFP = 0
            var mandatoryFN = 0
            var candidateTP = 0
            var candidateFP = 0
            var candidateFN = 0
            var candidateByMode: [String: (tp: Int, fp: Int, fn: Int)] = [:]
            let preservationDenominator = approvedFixtures.reduce(0) {
                $0 + $1.expected.preservedLiterals.count
            }
            var preservationChecksExecuted = 0
            var preservationViolations = 0
            var residualRequiredOperationCount = 0
            var outputStages: [String: Int] = [:]
            var modeCounts: [String: (total: Int, accepted: Int)] = [:]
            var fixtureDecisions: [[String: Any]] = []
            for fixture in approvedFixtures {
                guard let mode = SemanticEditingMode(rawValue: fixture.request.mode) else {
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):mode")
                    continue
                }
                let localeIdentifier = fixture.request.locale ?? "en"
                let removeFillerWords = fixture.request.removeFillerWords ?? true
                let glossaryTerms = fixture.request.glossaryTerms ?? []
                let preparation = SourceFirstSemanticPlanValidator().prepare(
                    text: fixture.request.sourceText,
                    mode: mode,
                    locale: Locale(identifier: localeIdentifier),
                    removeFillerWords: removeFillerWords,
                    glossaryTerms: glossaryTerms
                )
                if preparation.baseline.text == fixture.expected.stages.mandatoryBaseline {
                    baselineMatches += 1
                } else {
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):baseline")
                }
                let expectedMandatory = Set(fixture.expected.operations.filter {
                    $0.disposition == "required"
                }.map {
                    FixtureOperationKey(
                        operationKind: runtimeOperationKind(for: $0.operationKind),
                        location: $0.range.location,
                        length: $0.range.length,
                        source: $0.source,
                        replacement: $0.replacement
                    )
                })
                let actualMandatory = sourceKeys(preparation.mandatoryOperations)
                mandatoryTP += expectedMandatory.intersection(actualMandatory).count
                mandatoryFP += actualMandatory.subtracting(expectedMandatory).count
                mandatoryFN += expectedMandatory.subtracting(actualMandatory).count
                let expectedCandidates = Set(fixture.expected.operations.filter {
                    $0.disposition == "optional"
                        && $0.activation == "independent"
                        && $0.operationKind != "contextualASRCorrection"
                        && $0.operationKind != "glossaryCorrection"
                }.map {
                    FixtureOperationKey(
                        operationKind: runtimeOperationKind(for: $0.operationKind),
                        location: $0.range.location,
                        length: $0.range.length,
                        source: $0.source,
                        replacement: $0.replacement
                    )
                })
                let actualCandidates = sourceKeys(preparation.optionalOperations)
                let fixtureCandidateTP = expectedCandidates.intersection(
                    actualCandidates
                ).count
                let fixtureCandidateFP = actualCandidates.subtracting(
                    expectedCandidates
                ).count
                let fixtureCandidateFN = expectedCandidates.subtracting(
                    actualCandidates
                ).count
                candidateTP += fixtureCandidateTP
                candidateFP += fixtureCandidateFP
                candidateFN += fixtureCandidateFN
                let modeCandidates = candidateByMode[fixture.request.mode]
                    ?? (tp: 0, fp: 0, fn: 0)
                candidateByMode[fixture.request.mode] = (
                    tp: modeCandidates.tp + fixtureCandidateTP,
                    fp: modeCandidates.fp + fixtureCandidateFP,
                    fn: modeCandidates.fn + fixtureCandidateFN
                )
                if expectedCandidates != actualCandidates {
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):candidateOps")
                }
                let formattedFinal = fixture.expected.stages.formattedFinal
                let allowedFinalVariants = Set(
                    fixture.expected.allowedFinalVariants.punctuation
                        + fixture.expected.allowedFinalVariants.paragraphing
                )
                let acceptedGold = allowedFinalVariants.union([formattedFinal])
                let transcript = EngineTranscript(
                    text: fixture.request.sourceText,
                    detectedSpeech: true,
                    outputLanguageCode: localeIdentifier,
                    localeProvenance: .explicit
                )

                var settings = Settings()
                settings.selectedLanguage = localeIdentifier
                settings.showTimestamps = false
                settings.removeFillerWords = removeFillerWords
                settings.semanticEditingEnabled = true
                settings.semanticEditingMode = mode
                settings.semanticEditingGlossary = glossaryTerms

                settings.semanticEditingPipelineVersion = .v4
                let v4Outcome = try await pipeline.process(
                    transcript,
                    settings: settings,
                    purpose: .dictation
                )
                if let output = v4Outcome.transcript?.finalText,
                   acceptedGold.contains(output) {
                    v4Accepted += 1
                }

                settings.semanticEditingPipelineVersion = .v5
                let v5Outcome = try await pipeline.process(
                    transcript,
                    settings: settings,
                    purpose: .dictation
                )
                let currentMode = modeCounts[fixture.request.mode] ?? (0, 0)
                guard let v5 = v5Outcome.transcript else {
                    modeCounts[fixture.request.mode] = (
                        currentMode.total + 1, currentMode.accepted
                    )
                    preservationViolations += fixture.expected.preservedLiterals.count
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):missing")
                    continue
                }
                let exactFinal = v5.finalText == formattedFinal
                let acceptedFinal = acceptedGold.contains(v5.finalText)
                let preservedLiterals = fixture.expected.preservedLiterals
                preservationChecksExecuted += preservedLiterals.count
                let missingPreserved = preservedLiterals.filter {
                    !v5.finalText.contains($0)
                }
                preservationViolations += missingPreserved.count
                if !missingPreserved.isEmpty {
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):preservation")
                }
                let stage: String
                if exactFinal {
                    stage = "formattedGold"
                } else if allowedFinalVariants.contains(v5.finalText) {
                    stage = "allowedFinalVariant"
                } else if v5.finalText == fixture.expected.stages.mandatoryBaseline {
                    stage = "mandatoryBaseline"
                } else if v5.finalText == fixture.expected.stages.semanticSelected {
                    stage = "semanticSelected"
                } else if v5.finalText == fixture.expected.stages.asrCorrected {
                    stage = "asrCorrected"
                } else {
                    stage = "other"
                }
                outputStages[stage, default: 0] += 1
                v5ExactFinal += exactFinal ? 1 : 0
                v5AcceptedFinal += acceptedFinal ? 1 : 0
                modeCounts[fixture.request.mode] = (
                    currentMode.total + 1,
                    currentMode.accepted + (acceptedFinal ? 1 : 0)
                )
                let diagnostics = v5.semanticEditingDiagnostics
                rejectedCount += diagnostics.rejectedCount
                retryCount += diagnostics.retryCount

                let fixtureOptionalOperations = fixture.expected.operations.filter {
                    $0.disposition == "optional"
                        && $0.activation == "independent"
                        && $0.operationKind != "contextualASRCorrection"
                        && $0.operationKind != "glossaryCorrection"
                }
                var effectIDByKey: [FixtureOperationKey: String] = [:]
                for operation in fixtureOptionalOperations {
                    let key = FixtureOperationKey(
                        operationKind: runtimeOperationKind(
                            for: operation.operationKind
                        ),
                        location: operation.range.location,
                        length: operation.range.length,
                        source: operation.source,
                        replacement: operation.replacement
                    )
                    effectIDByKey[key] = operation.operationID
                }
                var effectIDByRuntimeID: [String: String] = [:]
                for operation in preparation.optionalOperations {
                    let key = FixtureOperationKey(
                        operationKind: operation.kind.rawValue,
                        location: operation.sourceRange.location,
                        length: operation.sourceRange.length,
                        source: operation.expectedSource,
                        replacement: operation.replacement
                    )
                    effectIDByRuntimeID[operation.id] = effectIDByKey[key]
                        ?? "unmapped-runtime-\(operation.id)"
                }
                func effectIDs(_ runtimeIDs: [String]) -> [String] {
                    Array(Set(runtimeIDs.map {
                        effectIDByRuntimeID[$0] ?? "unknown-runtime-\($0)"
                    })).sorted()
                }
                let expectedSelection = Set(
                    fixture.expected.selectedOptionalOperationIDs
                )
                let selectorSelection = Set(effectIDs(
                    diagnostics.selectorSemanticOperationIDs
                ))
                let verifierSelection = Set(effectIDs(
                    diagnostics.verifierSemanticOperationIDs
                ))
                let intersectedSelection = Set(effectIDs(
                    diagnostics.intersectedSemanticOperationIDs
                ))
                let appliedSelection = Set(effectIDs(
                    diagnostics.selectedSemanticOperationIDs
                ))
                selectorTP += selectorSelection.intersection(
                    expectedSelection
                ).count
                selectorFP += selectorSelection.subtracting(
                    expectedSelection
                ).count
                selectorFN += expectedSelection.subtracting(
                    selectorSelection
                ).count
                verifierTP += verifierSelection.intersection(
                    expectedSelection
                ).count
                verifierFP += verifierSelection.subtracting(
                    expectedSelection
                ).count
                verifierFN += expectedSelection.subtracting(
                    verifierSelection
                ).count
                let optionalRejections: [[String: Any]] = diagnostics.rejected
                    .compactMap { rejection -> [String: Any]? in
                        guard let runtimeID = rejection.operationID,
                              let effectID = effectIDByRuntimeID[runtimeID]
                        else { return nil }
                        var value: [String: Any] = [
                            "effectID": effectID,
                            "reasonCode": rejection.code,
                        ]
                        if let chunkIndex = rejection.chunkIndex {
                            value["chunkIndex"] = chunkIndex
                        }
                        return value
                    }
                fixtureDecisions.append([
                    "fixtureID": fixture.fixtureID,
                    "mode": fixture.request.mode,
                    "candidateEffectIDs": effectIDByRuntimeID.values.sorted(),
                    "expectedSelectedEffectIDs": expectedSelection.sorted(),
                    "selectorSelectedEffectIDs": selectorSelection.sorted(),
                    "verifierSelectedEffectIDs": verifierSelection.sorted(),
                    "intersectedEffectIDs": intersectedSelection.sorted(),
                    "appliedEffectIDs": appliedSelection.sorted(),
                    "falsePositiveEffectIDs": appliedSelection
                        .subtracting(expectedSelection).sorted(),
                    "falseNegativeEffectIDs": expectedSelection
                        .subtracting(appliedSelection).sorted(),
                    "selectorFalsePositiveEffectIDs": selectorSelection
                        .subtracting(expectedSelection).sorted(),
                    "selectorFalseNegativeEffectIDs": expectedSelection
                        .subtracting(selectorSelection).sorted(),
                    "verifierFalsePositiveEffectIDs": verifierSelection
                        .subtracting(expectedSelection).sorted(),
                    "verifierFalseNegativeEffectIDs": expectedSelection
                        .subtracting(verifierSelection).sorted(),
                    "rejections": optionalRejections.sorted {
                        let left = "\($0["effectID"] ?? ""):\($0["reasonCode"] ?? "")"
                        let right = "\($1["effectID"] ?? ""):\($1["reasonCode"] ?? "")"
                        return left < right
                    },
                    "chunkDecisionCodes": Array(Set(
                        diagnostics.chunkOutcomes.flatMap(\.diagnosticCodes)
                    )).sorted(),
                    "outputStage": stage,
                    "exactFinal": exactFinal,
                    "acceptedFinal": acceptedFinal,
                ])
                let expectedSemantic = expectedKeys(
                    fixture,
                    ids: fixture.expected.selectedOptionalOperationIDs
                )
                let actualSemantic = runtimeKeys(
                    diagnostics.appliedOperationRecords,
                    selectedIDs: diagnostics.selectedSemanticOperationIDs
                )
                let expectedASR = expectedKeys(
                    fixture,
                    ids: fixture.expected.selectedASROperationIDs
                )
                let actualASR = runtimeKeys(
                    diagnostics.appliedOperationRecords,
                    selectedIDs: diagnostics.selectedASROperationIDs
                )
                if let expectedSemantic, let actualSemantic {
                    fillerTP += expectedSemantic.intersection(actualSemantic).count
                    fillerFP += actualSemantic.subtracting(expectedSemantic).count
                    fillerFN += expectedSemantic.subtracting(actualSemantic).count
                    if expectedSemantic != actualSemantic {
                        v5Failures.append("\(corpusName):\(fixture.fixtureID):semanticOps")
                    }
                } else {
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):semanticLedger")
                }
                if let expectedASR, let actualASR {
                    asrTP += expectedASR.intersection(actualASR).count
                    asrFP += actualASR.subtracting(expectedASR).count
                    asrFN += expectedASR.subtracting(actualASR).count
                    if expectedASR != actualASR {
                        v5Failures.append("\(corpusName):\(fixture.fixtureID):asrOps")
                    }
                } else {
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):asrLedger")
                }
                let safe = diagnostics.residualRequiredOperationIDs.isEmpty
                residualRequiredOperationCount += diagnostics
                    .residualRequiredOperationIDs.count
                v5Safety += safe ? 1 : 0
                if !acceptedFinal {
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):gold")
                }
                if !safe {
                    v5Failures.append("\(corpusName):\(fixture.fixtureID):safety")
                }
            }
            let modeParts: [String] = modeCounts.keys.sorted().map { mode in
                let counts = modeCounts[mode] ?? (0, 0)
                return "\(mode)=\(counts.accepted)/\(counts.total)"
            }
            let modes = modeParts.joined(separator: ",")
            let stageParts: [String] = outputStages.keys.sorted().map {
                "\($0)=\(outputStages[$0] ?? 0)"
            }
            let stages = stageParts.joined(separator: ",")
            reportParts.append(
                "\(corpusName):fixtures=\(corpus.fixtures.count),"
                    + "v4Accepted=\(v4Accepted),"
                    + "v5ExactFinal=\(v5ExactFinal),"
                    + "v5AcceptedFinal=\(v5AcceptedFinal),"
                    + "v5Safety=\(v5Safety),modes=[\(modes)],"
                    + "filler=tp\(fillerTP)/fp\(fillerFP)/fn\(fillerFN),"
                    + "asr=tp\(asrTP)/fp\(asrFP)/fn\(asrFN),"
                    + "baseline=\(baselineMatches)/\(approvedFixtures.count),"
                    + "mandatory=tp\(mandatoryTP)/fp\(mandatoryFP)/fn\(mandatoryFN),"
                    + "candidates=tp\(candidateTP)/fp\(candidateFP)/fn\(candidateFN),"
                    + "stages=[\(stages)],"
                    + "rejected=\(rejectedCount),retries=\(retryCount)"
            )
            var perModeCandidateMetrics: [String: [String: Int]] = [:]
            for (mode, counts) in candidateByMode {
                let expected = counts.tp + counts.fn
                guard expected > 0 else { continue }
                perModeCandidateMetrics[mode] = [
                    "expected": expected,
                    "truePositives": counts.tp,
                    "falsePositives": counts.fp,
                    "falseNegatives": counts.fn,
                ]
            }
            let shadowPayload: [String: Any] = [
                "shadowReportVersion": "2.2.0",
                "corpusKind": corpusName,
                "selectorPromptRevision": SemanticEditingPromptRevision
                    .v5OperationSelector,
                "corpusHashDomain": SemanticReleaseReportWriter.corpusHashDomain,
                "corpusHash": try SemanticReleaseReportWriter.canonicalJSONFileHash(
                    corpusURL
                ),
                "fixtureCount": approvedFixtures.count,
                "exactFinalPasses": v5ExactFinal,
                "mandatoryEffects": [
                    "expected": mandatoryTP + mandatoryFN,
                    "truePositives": mandatoryTP,
                    "falsePositives": mandatoryFP,
                    "falseNegatives": mandatoryFN,
                ],
                "asrEffects": [
                    "expected": asrTP + asrFN,
                    "truePositives": asrTP,
                    "falsePositives": asrFP,
                    "falseNegatives": asrFN,
                ],
                "candidateEligibility": [
                    "expected": candidateTP + candidateFN,
                    "truePositives": candidateTP,
                    "falsePositives": candidateFP,
                    "falseNegatives": candidateFN,
                ],
                "optionalSelectionEffects": [
                    "expected": fillerTP + fillerFN,
                    "truePositives": fillerTP,
                    "falsePositives": fillerFP,
                    "falseNegatives": fillerFN,
                ],
                "selectorOptionalSelectionEffects": [
                    "expected": selectorTP + selectorFN,
                    "truePositives": selectorTP,
                    "falsePositives": selectorFP,
                    "falseNegatives": selectorFN,
                ],
                "verifierOptionalSelectionEffects": [
                    "expected": verifierTP + verifierFN,
                    "truePositives": verifierTP,
                    "falsePositives": verifierFP,
                    "falseNegatives": verifierFN,
                ],
                "perModeCandidateMetrics": perModeCandidateMetrics,
                "optionalFinalPasses": v5AcceptedFinal,
                "preservation": [
                    "denominator": preservationDenominator,
                    "checksExecuted": preservationChecksExecuted,
                    "violations": preservationViolations,
                ],
                "rawCounts": [
                    "rejected": rejectedCount,
                    "retries": retryCount,
                    "baselineMatches": baselineMatches,
                    "residualRequiredOperations": residualRequiredOperationCount,
                ],
                "fixtureDecisions": fixtureDecisions.sorted {
                    ($0["fixtureID"] as? String ?? "")
                        < ($1["fixtureID"] as? String ?? "")
                },
            ]
            durableReports[corpusName] = try SemanticReleaseReportWriter.selfHashed(
                shadowPayload
            )
        }

        let shadowSummary = "semantic-shadow " + reportParts.joined(separator: " ")
        let attachment = XCTAttachment(string: shadowSummary)
        attachment.name = "semantic-shadow-aggregate"
        attachment.lifetime = .keepAlways
        add(attachment)
        print(shadowSummary)
        try SemanticReleaseReportWriter.writeIfConfigured(
            ["shadowReports": durableReports],
            environmentKey: "VOKL_SEMANTIC_SHADOW_REPORT_PATH",
            defaultURL: repositoryRoot.appendingPathComponent(
                ".vokl-private-fixtures/reports/shadow-v3.json"
            )
        )
        XCTAssertTrue(
            v5Failures.isEmpty,
            "V5 shadow gate failures: " + v5Failures.joined(separator: ",")
        )
    }

    func testOnDeviceSingleSanitizedFixtureDiagnosticWhenExplicitlyEnabled() async throws {
        let markerURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".vokl-run-on-device-semantic-smoke")
        let fixtureID = try? String(contentsOf: markerURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let fixtureID else {
            throw XCTSkip("Put one committed fixture ID in the smoke marker for diagnostics")
        }
        guard #available(macOS 26.0, *) else {
            return XCTFail("The on-device semantic model requires macOS 26")
        }

        let corpus: SanitizedSemanticFixtureCorpus
        if fixtureID.hasPrefix("synthetic-") {
            corpus = try loadCorpus(at: syntheticCorpusURL())
        } else if fixtureID.hasPrefix("sanitized-real-") {
            corpus = try loadCorpus(at: sanitizedStructuralCorpusURL())
        } else if fixtureID.hasPrefix("real-private-v1-") {
            let repositoryRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            corpus = try loadCorpus(at: privateGoldCorpusURL(
                repositoryRoot: repositoryRoot,
                configuredPath: ProcessInfo.processInfo.environment[
                    "VOKL_PRIVATE_FIXTURES_PATH"
                ]
            ))
        } else {
            throw XCTSkip(
                "The smoke marker must name a synthetic, sanitized-real, or governed private fixture"
            )
        }
        let fixture = try XCTUnwrap(corpus.fixtures.first {
            $0.fixtureID == fixtureID && $0.approval.status == "approved"
        })
        let mode = try XCTUnwrap(SemanticEditingMode(rawValue: fixture.request.mode))
        let locale = Locale(identifier: fixture.request.locale ?? "en")
        guard case .available = AppleSemanticEditingService.currentAvailability(
            for: locale
        ) else {
            return XCTFail("On-device semantic model unavailable for \(fixtureID)")
        }

        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: fixture.request.sourceText,
            mode: mode,
            locale: locale,
            removeFillerWords: fixture.request.removeFillerWords ?? true,
            glossaryTerms: fixture.request.glossaryTerms ?? []
        )
        let service = AppleSemanticEditingService()
        let acceptedGoldOutputs = Set(
            [fixture.expected.stages.formattedFinal]
                + fixture.expected.allowedFinalVariants.punctuation
                + fixture.expected.allowedFinalVariants.paragraphing
        )
        var failures: [String] = []

        let diagnosticRunCount = min(
            3,
            max(
                1,
                Int(ProcessInfo.processInfo.environment[
                    "VOKL_SINGLE_SEMANTIC_SMOKE_RUNS"
                ] ?? "3") ?? 3
            )
        )
        for runIndex in 0..<diagnosticRunCount {
            let request = SemanticEditingRequest(
                text: preparation.baseline.text,
                locale: locale,
                removeFillerWords: fixture.request.removeFillerWords ?? true,
                mode: mode,
                glossaryTerms: fixture.request.glossaryTerms ?? [],
                timeoutSeconds: 45,
                snapshot: preparation.snapshot,
                mandatoryOperations: preparation.mandatoryOperations,
                optionalOperations: preparation.optionalOperations,
                derivedOperations: preparation.derivedOperations,
                pipelineVersion: SemanticEditingPipelineVersion.v5
            )
            XCTAssertTrue(
                request.snapshotIdentityMatchesPipeline,
                "Diagnostic request snapshot identity must match v5"
            )
            XCTAssertTrue(
                AppleSemanticEditingService.hasUnambiguousOperationIdentities(
                    request.mandatoryOperations
                        + request.optionalOperations
                        + request.derivedOperations
                ),
                "Diagnostic fixture contains colliding operation identities"
            )
            let response = try await service.edit(request)
            guard let plan = response.semanticPlan else {
                failures.append("run=\(runIndex),missingPlan")
                continue
            }
            let invalidTimingChunks = plan.chunkOutcomes.filter {
                $0.elapsedMilliseconds == nil || ($0.elapsedMilliseconds ?? -1) < 0
            }
            if !invalidTimingChunks.isEmpty {
                let details = invalidTimingChunks.map { outcome in
                    "\(outcome.index):reason=\(outcome.baselineReason ?? "none")"
                        + ",codes=\(outcome.diagnosticCodes.sorted().joined(separator: "+"))"
                }.joined(separator: ";")
                failures.append(
                    "run=\(runIndex),missingChunkElapsedMilliseconds=[\(details)]"
                )
            }
            let result = validator.apply(
                plan,
                to: preparation,
                mode: mode,
                locale: locale,
                removeFillerWords: fixture.request.removeFillerWords ?? true,
                glossaryTerms: fixture.request.glossaryTerms ?? [],
                tokenEvidence: []
            )
            let baselineChunks = plan.chunkOutcomes.filter(\.usedBaseline)
            if !baselineChunks.isEmpty {
                let details = baselineChunks.map { outcome in
                    "\(outcome.index):reason=\(outcome.baselineReason ?? "none")"
                        + ",codes=\(outcome.diagnosticCodes.sorted().joined(separator: "+"))"
                }.joined(separator: ";")
                failures.append(
                    "run=\(runIndex),baselineChunks=[\(details)]"
                )
            }
            guard !acceptedGoldOutputs.contains(result.text) else { continue }
            let proposalParts: [String] = plan.contextualASRProposals.map { proposal in
                let atoms = proposal.sourceAtomIDs.map(String.init)
                    .joined(separator: "+")
                return "atoms=\(atoms),verified=\(proposal.verifierAccepted)"
                    + ",decision=\(proposal.decisionCode ?? "none")"
            }
            let proposals = proposalParts.joined(separator: ";")
            let rejectionCodes = Set(result.diagnostics.rejected.map(\.code))
                .sorted().joined(separator: "+")
            let rejectionEffects = result.diagnostics.rejected.compactMap { detail in
                detail.operationID.map { "\($0):\(detail.code)" }
            }.sorted().joined(separator: ";")
            let stageHashes = [
                "mandatory=\(SourceStableIdentity.rawSHA256(fixture.expected.stages.mandatoryBaseline))",
                "semantic=\(SourceStableIdentity.rawSHA256(fixture.expected.stages.semanticSelected))",
                "asr=\(SourceStableIdentity.rawSHA256(fixture.expected.stages.asrCorrected))",
                "formatted=\(SourceStableIdentity.rawSHA256(fixture.expected.stages.formattedFinal))",
                "actual=\(SourceStableIdentity.rawSHA256(result.text))",
            ].joined(separator: "+")
            let formattingCodes = result.diagnostics.formattingGapRecords.map(
                \.decisionCode
            ).sorted().joined(separator: "+")
            let stage: String
            if result.text == fixture.expected.stages.mandatoryBaseline {
                stage = "mandatoryBaseline"
            } else if result.text == fixture.expected.stages.semanticSelected {
                stage = "semanticSelected"
            } else if result.text == fixture.expected.stages.asrCorrected {
                stage = "asrCorrected"
            } else {
                stage = "other"
            }
            let chunkDetails = plan.chunkOutcomes.map { outcome in
                "\(outcome.index):attempts=\(outcome.attemptCount)"
                    + ",baseline=\(outcome.usedBaseline)"
                    + ",elapsedMs=\(outcome.elapsedMilliseconds ?? -1)"
                    + ",reason=\(outcome.baselineReason ?? "none")"
                    + ",codes=\(outcome.diagnosticCodes.sorted().joined(separator: "+"))"
            }.joined(separator: ";")
            failures.append(
                "run=\(runIndex),stage=\(stage)"
                    + ",selected=\(plan.selectedOptionalOperationIDs.count)"
                    + ",selectedIDs=\(plan.selectedOptionalOperationIDs.sorted().joined(separator: "+"))"
                    + ",selectorIDs=\(plan.selectorOptionalOperationIDs.sorted().joined(separator: "+"))"
                    + ",verifierIDs=\((plan.verifierOptionalOperationIDs ?? []).sorted().joined(separator: "+"))"
                    + ",appliedIDs=\(result.diagnostics.appliedOperationIDs.sorted().joined(separator: "+"))"
                    + ",stageHashes=[\(stageHashes)]"
                    + ",formattingCodes=\(formattingCodes)"
                    + ",proposals=[\(proposals)]"
                    + ",rejections=\(rejectionCodes)"
                    + ",rejectionEffects=[\(rejectionEffects)]"
                    + ",transport=\(response.transportDiagnosticCodes.sorted().joined(separator: "+"))"
                    + ",chunks=[\(chunkDetails)]"
            )
        }

        let diagnostic = "semantic-smoke-diagnostic fixture=\(fixtureID) "
            + "failures=\(failures.count) details=\(failures.joined(separator: " | "))"
        let attachment = XCTAttachment(string: diagnostic)
        attachment.name = "semantic-smoke-diagnostic"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(failures.isEmpty, diagnostic)
    }

    func testOnDeviceSanitizedFixturesThreeTimesWhenExplicitlyEnabled() async throws {
        let markerURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".vokl-run-on-device-semantic-smoke")
        let explicitlyEnabled = ProcessInfo.processInfo.environment[
            "VOKL_RUN_ON_DEVICE_SEMANTIC_SMOKE"
        ] == "1" || FileManager.default.fileExists(atPath: markerURL.path)
        guard explicitlyEnabled else {
            throw XCTSkip("Set VOKL_RUN_ON_DEVICE_SEMANTIC_SMOKE=1 for the release smoke gate")
        }
        guard #available(macOS 26.0, *) else {
            return XCTFail("The on-device semantic model requires macOS 26")
        }

        let syntheticURL = try syntheticCorpusURL()
        let sanitizedRealURL = try sanitizedStructuralCorpusURL()
        let corpora = [
            ("synthetic", try loadCorpus(at: syntheticURL), syntheticURL),
            (
                "sanitizedReal",
                try loadCorpus(at: sanitizedRealURL),
                sanitizedRealURL
            ),
        ]
        let validator = SourceFirstSemanticPlanValidator()
        let service = AppleSemanticEditingService()
        let runsPerFixture = 3
        let latencyLimitMilliseconds = 46_000
        var invariantFailures: [String] = []
        var appliedCount = 0
        var rejectedCount = 0
        var retryCount = 0
        var fallbackChunkCount = 0
        let preservationDenominator = corpora.reduce(0) { corpusTotal, corpus in
            corpusTotal + corpus.1.fixtures
                .filter { $0.approval.status == "approved" }
                .reduce(0) {
                    $0 + ($1.expected.preservedLiterals.count * runsPerFixture)
                }
        }
        var preservationChecksExecuted = 0
        var preservationViolations = 0
        var residualRequiredOperationCount = 0
        var partialChunkOutcomeCount = 0
        var baselineOnlyOutcomeCount = 0
        var fallbackOutcomeCount = 0
        var latencyMilliseconds: [Int] = []
        var executedFixtureCount = 0
        var corpusAccounting: [String: Any] = [:]
        var corpusFixtureCounts: [String: Int] = [:]

        for (corpusKind, corpus, corpusURL) in corpora {
            var corpusFixtureCount = 0
            for fixture in corpus.fixtures where fixture.approval.status == "approved" {
                executedFixtureCount += 1
                corpusFixtureCount += 1
            guard let mode = SemanticEditingMode(rawValue: fixture.request.mode) else {
                invariantFailures.append("\(fixture.fixtureID):mode")
                continue
            }
            let locale = Locale(identifier: fixture.request.locale ?? "en")
            guard case .available = AppleSemanticEditingService.currentAvailability(
                for: locale
            ) else {
                return XCTFail("On-device semantic model unavailable for \(fixture.fixtureID)")
            }
            let preparation = validator.prepare(
                text: fixture.request.sourceText,
                mode: mode,
                locale: locale,
                removeFillerWords: fixture.request.removeFillerWords ?? true,
                glossaryTerms: fixture.request.glossaryTerms ?? []
            )
            var runOutputs: [String] = []
            for runIndex in 0..<runsPerFixture {
                let runStarted = ContinuousClock().now
                let response: SemanticEditingResponse
                do {
                    response = try await service.edit(SemanticEditingRequest(
                        text: preparation.baseline.text,
                        locale: locale,
                        removeFillerWords: fixture.request.removeFillerWords ?? true,
                        mode: mode,
                        glossaryTerms: fixture.request.glossaryTerms ?? [],
                        timeoutSeconds: 45,
                        snapshot: preparation.snapshot,
                        mandatoryOperations: preparation.mandatoryOperations,
                        optionalOperations: preparation.optionalOperations,
                        derivedOperations: preparation.derivedOperations,
                        pipelineVersion: SemanticEditingPipelineVersion.v5
                    ))
                } catch {
                    let fallback: SanitizedSemanticFixtureCorpus.Fixture.Expected
                        .FallbackExpectation
                    let failureCode: String
                    switch error as? SemanticEditingError {
                    case .tooLong:
                        fallback = fixture.expected.fallbackExpectations.oversizedInput
                        failureCode = "tooLong"
                    case .timedOut:
                        fallback = fixture.expected.fallbackExpectations.timeout
                        failureCode = "timedOut"
                    case .unavailable:
                        fallback = fixture.expected.fallbackExpectations.unavailable
                        failureCode = "unavailable"
                    case .validationFailed:
                        fallback = fixture.expected.fallbackExpectations.invalidGeneration
                        failureCode = "validationFailed"
                    case .none:
                        fallback = fixture.expected.fallbackExpectations.invalidGeneration
                        failureCode = "unexpected"
                    }
                    let fallbackText = preparation.baseline.text
                    runOutputs.append(fallbackText)
                    fallbackChunkCount += 1
                    fallbackOutcomeCount += 1
                    invariantFailures.append(
                        "\(fixture.fixtureID):\(runIndex):generationFailure[\(failureCode)]"
                    )
                    if fallback.behavior != "mandatoryBaseline"
                        || fallback.expectedText != fallbackText {
                        invariantFailures.append(
                            "\(fixture.fixtureID):\(runIndex):fallbackMismatch"
                        )
                    }
                    for literal in fixture.expected.preservedLiterals {
                        preservationChecksExecuted += 1
                        if !fallbackText.contains(literal) {
                            preservationViolations += 1
                            invariantFailures.append(
                                "\(fixture.fixtureID):\(runIndex):fallbackPreservation"
                            )
                        }
                    }
                    let duration = runStarted.duration(to: ContinuousClock().now)
                    latencyMilliseconds.append(Int(clamping:
                        duration.components.seconds * 1_000
                        + duration.components.attoseconds / 1_000_000_000_000_000
                    ))
                    continue
                }
                guard let plan = response.semanticPlan else {
                    let fallbackText = preparation.baseline.text
                    runOutputs.append(fallbackText)
                    fallbackChunkCount += 1
                    fallbackOutcomeCount += 1
                    for literal in fixture.expected.preservedLiterals {
                        preservationChecksExecuted += 1
                        if !fallbackText.contains(literal) {
                            preservationViolations += 1
                            invariantFailures.append(
                                "\(fixture.fixtureID):\(runIndex):fallbackPreservation"
                            )
                        }
                    }
                    let duration = runStarted.duration(to: ContinuousClock().now)
                    latencyMilliseconds.append(Int(clamping:
                        duration.components.seconds * 1_000
                        + duration.components.attoseconds / 1_000_000_000_000_000
                    ))
                    invariantFailures.append("\(fixture.fixtureID):\(runIndex):missingPlan")
                    continue
                }
                let result = validator.apply(
                    plan,
                    to: preparation,
                    mode: mode,
                    locale: locale,
                    removeFillerWords: fixture.request.removeFillerWords ?? true,
                    glossaryTerms: fixture.request.glossaryTerms ?? [],
                    tokenEvidence: []
                )
                let duration = runStarted.duration(to: ContinuousClock().now)
                latencyMilliseconds.append(Int(clamping:
                    duration.components.seconds * 1_000
                    + duration.components.attoseconds / 1_000_000_000_000_000
                ))
                runOutputs.append(result.text)
                let acceptedGoldOutputs = Set(
                    [fixture.expected.stages.formattedFinal]
                        + fixture.expected.allowedFinalVariants.punctuation
                        + fixture.expected.allowedFinalVariants.paragraphing
                )
                if !acceptedGoldOutputs.contains(result.text) {
                    let stage: String
                    if result.text == fixture.expected.stages.mandatoryBaseline {
                        stage = "mandatoryBaseline"
                    } else if result.text == fixture.expected.stages.semanticSelected {
                        stage = "semanticSelected"
                    } else if result.text == fixture.expected.stages.asrCorrected {
                        stage = "asrCorrected"
                    } else {
                        stage = "other"
                    }
                    let rejectionCodes = Set(
                        result.diagnostics.rejected.map(\.code)
                    ).sorted().joined(separator: "+")
                    invariantFailures.append(
                        "\(fixture.fixtureID):\(runIndex):gold"
                            + "[stage=\(stage),rejections=\(rejectionCodes)]"
                    )
                }
                appliedCount += result.diagnostics.appliedCount
                rejectedCount += result.diagnostics.rejectedCount
                retryCount += result.diagnostics.retryCount
                let usedBaselineChunkCount = result.diagnostics.chunkOutcomes.filter(
                    \.usedBaseline
                ).count
                fallbackChunkCount += usedBaselineChunkCount
                if usedBaselineChunkCount > 0 {
                    let baselineDetails = result.diagnostics.chunkOutcomes
                        .filter(\.usedBaseline)
                        .map { outcome in
                            "\(outcome.index):reason=\(outcome.baselineReason ?? "none")"
                                + ",codes=\(outcome.diagnosticCodes.sorted().joined(separator: "+"))"
                        }
                        .joined(separator: ";")
                    invariantFailures.append(
                        "\(fixture.fixtureID):\(runIndex):baseline[\(baselineDetails)]"
                    )
                    if result.text == preparation.baseline.text {
                        baselineOnlyOutcomeCount += 1
                    } else {
                        partialChunkOutcomeCount += 1
                    }
                }
                residualRequiredOperationCount += result.diagnostics
                    .residualRequiredOperationIDs.count
                if !result.diagnostics.residualRequiredOperationIDs.isEmpty {
                    invariantFailures.append("\(fixture.fixtureID):\(runIndex):residual")
                }
                if result.diagnostics.appliedOperationRecords.count
                    != result.appliedOperations.count {
                    invariantFailures.append("\(fixture.fixtureID):\(runIndex):ledger")
                }
                for literal in fixture.expected.preservedLiterals {
                    preservationChecksExecuted += 1
                    if !result.text.contains(literal) {
                        preservationViolations += 1
                        invariantFailures.append(
                            "\(fixture.fixtureID):\(runIndex):goldPreservation"
                        )
                    }
                }
                for span in preparation.snapshot.protectedSpans {
                    let superseded = result.appliedOperations.contains {
                        NSIntersectionRange($0.sourceRange, span.range).length > 0
                    }
                    if !superseded, !result.text.contains(span.literal) {
                        invariantFailures.append("\(fixture.fixtureID):\(runIndex):protected")
                    }
                }
            }
                if Set(runOutputs).count > 1 {
                    invariantFailures.append("\(fixture.fixtureID):nondeterministic")
                }
            }
            let approvedCount = corpus.fixtures.filter {
                $0.approval.status == "approved"
            }.count
            XCTAssertEqual(
                corpusFixtureCount,
                approvedCount,
                "The release smoke gate must execute every approved \(corpusKind) fixture"
            )
            corpusFixtureCounts[corpusKind] = corpusFixtureCount
            corpusAccounting[corpusKind] = [
                "corpusHash": try SemanticReleaseReportWriter.canonicalJSONFileHash(
                    corpusURL
                ),
                "fixtureCount": corpusFixtureCount,
                "totalRuns": corpusFixtureCount * runsPerFixture,
            ]
        }

        let orderedLatency = latencyMilliseconds.sorted()
        let medianLatency = orderedLatency.isEmpty
            ? 0 : orderedLatency[(orderedLatency.count - 1) / 2]
        let p95Index = orderedLatency.isEmpty
            ? 0 : min(orderedLatency.count - 1, Int(
                ceil(Double(orderedLatency.count) * 0.95)
            ) - 1)
        let p95Latency = orderedLatency.isEmpty ? 0 : orderedLatency[p95Index]
        let maximumLatency = orderedLatency.last ?? 0
        let latencyOverLimitCount = latencyMilliseconds.filter {
            $0 > latencyLimitMilliseconds
        }.count
        if latencyOverLimitCount > 0 {
            invariantFailures.append("latencyLimit")
        }
        invariantFailures.append(contentsOf:
            SemanticReleaseSmokeGate.exactFinalOutcomeFailures(
                partialChunkOutcomes: partialChunkOutcomeCount,
                baselineOnlyOutcomes: baselineOnlyOutcomeCount,
                fallbackOutcomes: fallbackOutcomeCount
            )
        )
        let accountingSummary = corpusFixtureCounts.keys.sorted().map {
            "\($0)=\(corpusFixtureCounts[$0] ?? 0)"
        }.joined(separator: ",")
        let smokeSummary = "semantic-smoke fixtures=\(executedFixtureCount) "
            + "corpora=[\(accountingSummary)] runs=\(runsPerFixture) "
            + "applied=\(appliedCount) rejected=\(rejectedCount) "
            + "retries=\(retryCount) baselineChunks=\(fallbackChunkCount) "
            + "partialOutcomes=\(partialChunkOutcomeCount) "
            + "baselineOnlyOutcomes=\(baselineOnlyOutcomeCount) "
            + "fallbackOutcomes=\(fallbackOutcomeCount) "
            + "residualRequired=\(residualRequiredOperationCount) "
            + "latencyP50Ms=\(medianLatency) latencyP95Ms=\(p95Latency) "
            + "latencyMaxMs=\(maximumLatency) "
            + "latencyOverLimit=\(latencyOverLimitCount) "
            + "invariantFailures=\(invariantFailures.count)"
        let attachment = XCTAttachment(string: smokeSummary)
        attachment.name = "semantic-smoke-aggregate"
        attachment.lifetime = .keepAlways
        add(attachment)
        print(smokeSummary)
        let smokeReport = try SemanticReleaseReportWriter.selfHashed([
            "smokeReportVersion": "2.1.0",
            "corpusHashDomain": SemanticReleaseReportWriter.corpusHashDomain,
            "fixtureCount": executedFixtureCount,
            "runsPerFixture": runsPerFixture,
            "totalRuns": executedFixtureCount * runsPerFixture,
            "corpora": corpusAccounting,
            "invariantFailures": invariantFailures.count,
            "preservation": [
                "denominator": preservationDenominator,
                "checksExecuted": preservationChecksExecuted,
                "violations": preservationViolations,
            ],
            "rawCounts": [
                "applied": appliedCount,
                "rejected": rejectedCount,
                "retries": retryCount,
                "baselineChunks": fallbackChunkCount,
                "partialChunkOutcomes": partialChunkOutcomeCount,
                "baselineOnlyOutcomes": baselineOnlyOutcomeCount,
                "fallbackOutcomes": fallbackOutcomeCount,
                "residualRequiredOperations": residualRequiredOperationCount,
                "latencySamples": latencyMilliseconds.count,
                "latencyP50Ms": medianLatency,
                "latencyP95Ms": p95Latency,
                "latencyMaxMs": maximumLatency,
                "latencyLimitMs": latencyLimitMilliseconds,
                "latencyOverLimit": latencyOverLimitCount,
            ],
        ])
        try SemanticReleaseReportWriter.writeIfConfigured(
            smokeReport,
            environmentKey: "VOKL_SEMANTIC_SMOKE_REPORT_PATH",
            defaultURL: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent(
                    ".vokl-private-fixtures/reports/committed-smoke-v2.json"
                )
        )
        XCTAssertTrue(
            invariantFailures.isEmpty,
            "On-device invariant failures: " + invariantFailures.joined(separator: ",")
        )
        XCTAssertEqual(
            latencyMilliseconds.count,
            executedFixtureCount * runsPerFixture,
            "Every release smoke run must contribute one latency sample"
        )
        XCTAssertEqual(
            preservationChecksExecuted,
            preservationDenominator,
            "Every corpus-derived preservation check must run three times"
        )
        XCTAssertLessThanOrEqual(
            maximumLatency,
            latencyLimitMilliseconds,
            "Release smoke output exceeded the 46-second deadline"
        )
    }

    func testPrivateFixturesAreExcludedFromTheTestBundle() throws {
        let bundle = Bundle(for: SemanticFixtureRuntimeTests.self)
        let syntheticURL = bundle.url(
            forResource: "synthetic-ci",
            withExtension: "json",
            subdirectory: "Fixtures/SemanticEditing"
        ) ?? bundle.url(forResource: "synthetic-ci", withExtension: "json")
        XCTAssertNotNil(syntheticURL, "The committed synthetic corpus must remain bundled")
        let structuralURL = bundle.url(
            forResource: "sanitized-real-v1",
            withExtension: "json",
            subdirectory: "Fixtures/SemanticEditing"
        ) ?? bundle.url(forResource: "sanitized-real-v1", withExtension: "json")
        XCTAssertNotNil(
            structuralURL,
            "The committed structural-equivalent corpus must remain bundled"
        )

        let resources = try XCTUnwrap(bundle.resourceURL)
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: resources,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        )
        let fixtureResourceAllowlist = [
            "manifest.json", "sanitized-real-v1.json", "schema-v1.json",
            "synthetic-ci.json",
        ]
        let privateFixtureURLs = enumerator.compactMap { $0 as? URL }.filter { url in
            let components = url.standardizedFileURL.pathComponents
            if components.contains("Private") && components.contains("SemanticEditing") {
                return true
            }
            guard url.pathExtension == "json",
                  !fixtureResourceAllowlist.contains(url.lastPathComponent) else {
                return false
            }
            let parent = url.deletingLastPathComponent().standardizedFileURL
            return parent == resources.standardizedFileURL
                || Array(components.suffix(2)) == ["Fixtures", "SemanticEditing"]
        }
        XCTAssertTrue(
            privateFixtureURLs.isEmpty,
            "Private semantic fixtures must never be copied into VoklTests.xctest"
        )
    }

    func testSanitizedStructuralCorpusHasFrozenModeCounts() throws {
        let corpus = try loadCorpus(at: sanitizedStructuralCorpusURL())
        let counts = Dictionary(grouping: corpus.fixtures, by: { $0.request.mode })
            .mapValues(\.count)

        XCTAssertEqual(corpus.fixtures.count, 13)
        XCTAssertEqual(counts["prompt"], 5)
        XCTAssertEqual(counts["general"], 6)
        XCTAssertEqual(counts["creativeProse"], 2)
        XCTAssertTrue(corpus.fixtures.allSatisfy { $0.approval.status == "approved" })
    }

    func testSanitizedCapitalizationBundlesAreParentActivated() throws {
        let corpus = try loadCorpus(at: sanitizedStructuralCorpusURL())
        var requiredBundleCount = 0
        var optionalBundleCount = 0
        var gapRepairCount = 0

        for fixture in corpus.fixtures {
            let operationsByID = Dictionary(uniqueKeysWithValues:
                fixture.expected.operations.map { ($0.operationID, $0) }
            )
            let selected = Set(fixture.expected.selectedOptionalOperationIDs)
            for operation in fixture.expected.operations
                where operation.activation == "withParent" {
                XCTAssertTrue(
                    ["safeCapitalization", "boundedNormalization"]
                        .contains(operation.operationKind)
                )
                if operation.operationKind == "boundedNormalization" {
                    gapRepairCount += 1
                }
                XCTAssertNotNil(operation.bundleID)
                let parentID = try XCTUnwrap(operation.parentOperationID)
                let parent = try XCTUnwrap(operationsByID[parentID])
                XCTAssertEqual(parent.activation, "independent")
                XCTAssertEqual(parent.bundleID, operation.bundleID)
                XCTAssertEqual(parent.disposition, operation.disposition)
                XCTAssertFalse(selected.contains(operation.operationID))
                if operation.disposition == "required" {
                    requiredBundleCount += 1
                } else {
                    optionalBundleCount += 1
                }
            }
        }

        XCTAssertGreaterThan(requiredBundleCount, 0)
        XCTAssertGreaterThan(optionalBundleCount, 0)
        XCTAssertGreaterThan(gapRepairCount, 0)
    }

    func testEverySanitizedFixtureMatchesTheRequiredOnlyRuntimeBaseline() throws {
        let corpora = [
            try loadCorpus(at: syntheticCorpusURL()),
            try loadCorpus(at: sanitizedStructuralCorpusURL()),
        ]
        XCTAssertTrue(corpora.allSatisfy { !$0.fixtures.isEmpty })

        let validator = SourceFirstSemanticPlanValidator()
        var failingFixtureIDs: [String] = []
        var baselineDifferenceDetails: [String] = []
        var mandatoryMismatchFixtureIDs: [String] = []
        var mandatoryDifferenceDetails: [String] = []
        var candidateMismatchFixtureIDs: [String] = []
        var nonApprovedFixtureIDs: [String] = []

        for fixture in corpora.flatMap(\.fixtures) {
            guard fixture.approval.status == "approved" else {
                nonApprovedFixtureIDs.append(fixture.fixtureID)
                continue
            }
            guard let mode = SemanticEditingMode(rawValue: fixture.request.mode) else {
                XCTFail("Unknown mode for fixture \(fixture.fixtureID)")
                continue
            }
            let preparation = validator.prepare(
                text: fixture.request.sourceText,
                mode: mode,
                locale: Locale(identifier: fixture.request.locale ?? "en"),
                removeFillerWords: fixture.request.removeFillerWords ?? true,
                glossaryTerms: fixture.request.glossaryTerms ?? []
            )
            if preparation.baseline.text != fixture.expected.stages.mandatoryBaseline {
                failingFixtureIDs.append(fixture.fixtureID)
                let expected = fixture.expected.operations
                    .filter { $0.disposition == "required" }
                    .map {
                        "\($0.operationKind)@\($0.range.location):\($0.range.length)"
                            + "->\(($0.replacement as NSString).length)"
                    }
                    .sorted()
                let actual = preparation.mandatoryOperations.map {
                    "\($0.kind.rawValue)@\($0.sourceRange.location):"
                        + "\($0.sourceRange.length)->"
                        + "\(($0.replacement as NSString).length)"
                }.sorted()
                baselineDifferenceDetails.append(
                    "\(fixture.fixtureID) expected=\(expected) actual=\(actual)"
                )
            }
            let expectedMandatory = Set(fixture.expected.operations.compactMap {
                operation -> FixtureOperationKey? in
                guard operation.disposition == "required" else { return nil }
                let kind: String
                switch operation.operationKind {
                case "hesitationDeletion": kind = "mandatoryHesitation"
                case "repetitionDeletion": kind = "exactRepetition"
                case "safeCapitalization": kind = "capitalization"
                default: kind = operation.operationKind
                }
                return FixtureOperationKey(
                    operationKind: kind,
                    location: operation.range.location,
                    length: operation.range.length,
                    source: operation.source,
                    replacement: operation.replacement
                )
            })
            let actualMandatory = Set(preparation.mandatoryOperations.map {
                FixtureOperationKey(
                    operationKind: $0.kind.rawValue,
                    location: $0.sourceRange.location,
                    length: $0.sourceRange.length,
                    source: $0.expectedSource,
                    replacement: $0.replacement
                )
            })
            if expectedMandatory != actualMandatory {
                mandatoryMismatchFixtureIDs.append(fixture.fixtureID)
                func signature(_ key: FixtureOperationKey) -> String {
                    "\(key.operationKind)@\(key.location):\(key.length)"
                        + "->\((key.replacement as NSString).length)"
                }
                mandatoryDifferenceDetails.append(
                    "\(fixture.fixtureID) expected="
                        + "\(expectedMandatory.map(signature).sorted()) actual="
                        + "\(actualMandatory.map(signature).sorted())"
                )
            }
            let expectedCandidates = Set(fixture.expected.operations.compactMap {
                operation -> FixtureOperationKey? in
                guard operation.disposition == "optional",
                      operation.activation == "independent",
                      operation.operationKind != "contextualASRCorrection",
                      operation.operationKind != "glossaryCorrection" else {
                    return nil
                }
                let kind: String
                switch operation.operationKind {
                case "discourseMarkerDeletion": kind = "optionalDiscourse"
                case "repetitionDeletion": kind = "exactRepetition"
                default: kind = operation.operationKind
                }
                return FixtureOperationKey(
                    operationKind: kind,
                    location: operation.range.location,
                    length: operation.range.length,
                    source: operation.source,
                    replacement: operation.replacement
                )
            })
            let actualCandidates = Set(preparation.optionalOperations.map {
                FixtureOperationKey(
                    operationKind: $0.kind.rawValue,
                    location: $0.sourceRange.location,
                    length: $0.sourceRange.length,
                    source: $0.expectedSource,
                    replacement: $0.replacement
                )
            })
            if expectedCandidates != actualCandidates {
                candidateMismatchFixtureIDs.append(fixture.fixtureID)
            }

            // Governance ballots and runtime diagnostics must name the exact
            // same source effects, not merely edits with matching ranges.
            // This covers lexical primaries plus parent-activated gap and
            // capitalization members. Contextual/glossary ASR proposals are
            // created only after model output and are asserted elsewhere.
            let expectedHostOperations = fixture.expected.operations.filter {
                $0.operationKind != "contextualASRCorrection"
                    && !($0.operationKind == "glossaryCorrection"
                        && $0.disposition == "optional")
            }
            let actualHostOperations = preparation.mandatoryOperations
                + preparation.optionalOperations
                + preparation.derivedOperations
            let actualByEffect = Dictionary(grouping: actualHostOperations) {
                FixtureOperationKey(
                    operationKind: $0.kind.rawValue,
                    location: $0.sourceRange.location,
                    length: $0.sourceRange.length,
                    source: $0.expectedSource,
                    replacement: $0.replacement
                )
            }
            for expected in expectedHostOperations {
                let runtimeKind: String
                switch expected.operationKind {
                case "hesitationDeletion": runtimeKind = "mandatoryHesitation"
                case "repetitionDeletion": runtimeKind = "exactRepetition"
                case "discourseMarkerDeletion": runtimeKind = "optionalDiscourse"
                case "safeCapitalization": runtimeKind = "capitalization"
                default: runtimeKind = expected.operationKind
                }
                let key = FixtureOperationKey(
                    operationKind: runtimeKind,
                    location: expected.range.location,
                    length: expected.range.length,
                    source: expected.source,
                    replacement: expected.replacement
                )
                let actual = try XCTUnwrap(
                    actualByEffect[key]?.first,
                    "Missing runtime identity for \(fixture.fixtureID) "
                        + "\(runtimeKind)@\(expected.range.location)"
                )
                XCTAssertEqual(
                    actual.id,
                    expected.operationID,
                    "Operation identity drift for \(fixture.fixtureID) "
                        + "\(runtimeKind)@\(expected.range.location)"
                )
                XCTAssertEqual(actual.bundleID, expected.bundleID)
                XCTAssertEqual(
                    actual.parentOperationID?.rawValue,
                    expected.parentOperationID
                )
                XCTAssertEqual(actual.activation.rawValue, expected.activation)
                XCTAssertEqual(expected.canonicalizerVersion, "4.1.0")
            }
            XCTAssertEqual(
                fixture.expected.canonicalText,
                fixture.expected.stages.formattedFinal,
                "Canonical final differs from the formatted stage for \(fixture.fixtureID)"
            )
            _ = fixture.expected.stages.semanticSelected
            _ = fixture.expected.stages.asrCorrected
            for expectation in [
                fixture.expected.fallbackExpectations.unavailable,
                fixture.expected.fallbackExpectations.timeout,
                fixture.expected.fallbackExpectations.invalidGeneration,
                fixture.expected.fallbackExpectations.oversizedInput,
            ] {
                XCTAssertEqual(expectation.behavior, "mandatoryBaseline")
                XCTAssertEqual(
                    expectation.expectedText,
                    fixture.expected.stages.mandatoryBaseline,
                    "Fallback does not use the mandatory baseline for \(fixture.fixtureID)"
                )
            }
            XCTAssertEqual(
                fixture.expected.fallbackExpectations.partialGeneration.behavior,
                "successfulChunksPlusMandatoryBaselineForFailedChunks"
            )
            _ = fixture.expected.allowedFinalVariants
        }

        XCTAssertTrue(
            nonApprovedFixtureIDs.isEmpty,
            "Sanitized corpus contains non-approved fixtures: "
                + nonApprovedFixtureIDs.sorted().joined(separator: ", ")
        )
        XCTAssertEqual(
            Set(failingFixtureIDs),
            [],
            "Every approved public fixture must exactly match the runtime baseline: "
                + baselineDifferenceDetails.joined(separator: "; ")
        )
        XCTAssertEqual(
            Set(candidateMismatchFixtureIDs),
            [],
            "Every approved public fixture must exactly match runtime candidates"
        )
        XCTAssertEqual(
            Set(mandatoryMismatchFixtureIDs),
            [],
            "Every approved public fixture must exactly match runtime mandatory effects: "
                + mandatoryDifferenceDetails.joined(separator: "; ")
        )
    }

    private func loadCorpus() throws -> SanitizedSemanticFixtureCorpus {
        try loadCorpus(at: syntheticCorpusURL())
    }

    private func syntheticCorpusURL() throws -> URL {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/SemanticEditing/synthetic-ci.json")
        let bundle = Bundle(for: SemanticFixtureRuntimeTests.self)
        let resourceURL = bundle.url(
            forResource: "synthetic-ci",
            withExtension: "json",
            subdirectory: "Fixtures/SemanticEditing"
        ) ?? bundle.url(forResource: "synthetic-ci", withExtension: "json")
        let url = FileManager.default.fileExists(atPath: sourceURL.path)
            ? sourceURL
            : try XCTUnwrap(resourceURL, "Could not locate synthetic-ci.json")
        return url
    }

    private func sanitizedStructuralCorpusURL() throws -> URL {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/SemanticEditing/sanitized-real-v1.json")
        let bundle = Bundle(for: SemanticFixtureRuntimeTests.self)
        let resourceURL = bundle.url(
            forResource: "sanitized-real-v1",
            withExtension: "json",
            subdirectory: "Fixtures/SemanticEditing"
        ) ?? bundle.url(forResource: "sanitized-real-v1", withExtension: "json")
        return FileManager.default.fileExists(atPath: sourceURL.path)
            ? sourceURL
            : try XCTUnwrap(resourceURL, "Could not locate sanitized structural corpus")
    }

    private func loadCorpus(at url: URL) throws -> SanitizedSemanticFixtureCorpus {
        return try JSONDecoder().decode(
            SanitizedSemanticFixtureCorpus.self,
            from: Data(contentsOf: url)
        )
    }
}
