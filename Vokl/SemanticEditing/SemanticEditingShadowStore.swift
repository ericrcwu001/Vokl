import CryptoKit
import Foundation

struct SemanticEditingShadowRecord: Codable, Sendable, Equatable {
    static let schemaVersion = 2

    let schemaVersion: Int
    let runID: UUID
    let startedAt: Date
    let elapsedMilliseconds: Int
    let sourceSHA256: String
    let deliveredSHA256: String?
    let shadowSHA256: String?
    let deliveredPipelineVersion: String?
    let shadowPipelineVersion: String?
    let shadowPromptRevision: String?
    let exactOutputMatch: Bool?
    let shadowOutcome: String?
    let errorCode: String?
    let appliedOperationCount: Int
    let rejectedDecisionCount: Int
    let residualRequiredOperationCount: Int
    let retryCount: Int
    let baselineChunkCount: Int
    let appVersion: String?
    let appBuild: String?
    let operatingSystemVersion: String

    init(
        sourceText: String,
        delivered: TranscriptionOutcome,
        shadow: TranscriptionOutcome?,
        errorCode: String?,
        startedAt: Date,
        elapsedMilliseconds: Int,
        attemptedShadowPipelineVersion: String? = nil,
        attemptedShadowPromptRevision: String? = nil,
        runID: UUID = UUID(),
        bundle: Bundle = .main,
        processInfo: ProcessInfo = .processInfo
    ) {
        let deliveredResult = delivered.transcript
        let shadowResult = shadow?.transcript
        let diagnostics = shadowResult?.semanticEditingDiagnostics
        self.schemaVersion = Self.schemaVersion
        self.runID = runID
        self.startedAt = startedAt
        self.elapsedMilliseconds = elapsedMilliseconds
        self.sourceSHA256 = Self.sha256(sourceText)
        self.deliveredSHA256 = deliveredResult.map { Self.sha256($0.finalText) }
        self.shadowSHA256 = shadowResult.map { Self.sha256($0.finalText) }
        self.deliveredPipelineVersion = deliveredResult?.pipelineVersion
        self.shadowPipelineVersion = shadowResult?.pipelineVersion
            ?? attemptedShadowPipelineVersion
        self.shadowPromptRevision = attemptedShadowPromptRevision ?? (
            self.shadowPipelineVersion == SemanticEditingPipelineVersion.v5
                ? SemanticEditingPromptRevision.v5OperationSelector
                : nil
        )
        self.exactOutputMatch = deliveredResult.flatMap { deliveredResult in
            shadowResult.map { deliveredResult.finalText == $0.finalText }
        }
        self.shadowOutcome = shadowResult?.semanticEditingOutcome.diagnosticCode
        self.errorCode = errorCode
        self.appliedOperationCount = diagnostics?.appliedOperationIDs.count ?? 0
        self.rejectedDecisionCount = diagnostics?.rejected.count ?? 0
        self.residualRequiredOperationCount = diagnostics?
            .residualRequiredOperationIDs.count ?? 0
        self.retryCount = diagnostics?.retryCount ?? 0
        self.baselineChunkCount = diagnostics?.chunkOutcomes.filter(\.usedBaseline).count ?? 0
        self.appVersion = bundle.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String
        self.appBuild = bundle.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String
        self.operatingSystemVersion = processInfo.operatingSystemVersionString
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

protocol SemanticEditingShadowRecording: Sendable {
    func append(_ record: SemanticEditingShadowRecord) async throws
}

actor SemanticEditingShadowStore: SemanticEditingShadowRecording {
    static let shared = SemanticEditingShadowStore()

    private let fileManager: FileManager
    private let fileURL: URL
    private let maximumRecordCount: Int

    init(
        fileManager: FileManager = .default,
        fileURL: URL? = nil,
        maximumRecordCount: Int = 256
    ) {
        self.fileManager = fileManager
        self.maximumRecordCount = max(1, maximumRecordCount)
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? fileManager.temporaryDirectory
            self.fileURL = base
                .appendingPathComponent("Vokl", isDirectory: true)
                .appendingPathComponent("semantic-shadow-runs-v1.json")
        }
    }

    func append(_ record: SemanticEditingShadowRecord) async throws {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )

        var records: [SemanticEditingShadowRecord] = []
        if fileManager.fileExists(atPath: fileURL.path) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            records = try decoder.decode(
                [SemanticEditingShadowRecord].self,
                from: Data(contentsOf: fileURL)
            )
        }
        records.append(record)
        if records.count > maximumRecordCount {
            records.removeFirst(records.count - maximumRecordCount)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(records).write(to: fileURL, options: .atomic)
        try fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }
}
