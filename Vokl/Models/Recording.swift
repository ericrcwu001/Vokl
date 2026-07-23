import Foundation
import GRDB

enum RecordingStatus: String, Codable, Sendable {
    case pending
    case converting
    case transcribing
    case completed
    case failed
    case canceled

    /// Legal sources for ordinary compare-and-set transitions. Cancellation
    /// is intentionally absent so it remains absorbing until regeneration.
    static func allowedSources(for destination: RecordingStatus) -> Set<RecordingStatus> {
        switch destination {
        case .pending:
            return [.pending]
        case .converting, .transcribing, .completed, .failed, .canceled:
            return [.pending, .converting, .transcribing]
        }
    }
}

enum RecordingTransitionError: Error, Equatable {
    case notFound(UUID)
    case sourceStatusMismatch(expected: Set<RecordingStatus>, actual: RecordingStatus)
    case canceledIsAbsorbing(UUID)
    case compareAndSetFailed(UUID)
}

enum DurableRecordingCancellationResult: Equatable {
    case committed(Recording)
    case absent
    case alreadyTerminal(RecordingStatus)
}

enum RegenerationSettingsPolicy: Sendable, Equatable {
    case original
    case current
}

@MainActor
protocol RecordingRegenerationPersisting: AnyObject {
    @discardableResult
    func prepareRecordingForRegeneration(
        _ id: UUID,
        expectedRevision: Int64,
        settingsSnapshot: TranscriptionSettingsSnapshot,
        sourceURL: String?
    ) async throws -> Recording
}

/// App and operating-system identity captured when a transcription run is
/// committed. Missing bundle metadata stays nil instead of being inferred from
/// unrelated version strings.
struct TranscriptionRunIdentity: Sendable, Equatable {
    let appIdentifier: String?
    let appVersion: String?
    let appBuild: String?
    let operatingSystemVersion: String

    static var current: Self {
        from(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            infoDictionary: Bundle.main.infoDictionary,
            operatingSystemVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
    }

    static func from(
        bundleIdentifier: String?,
        infoDictionary: [String: Any]?,
        operatingSystemVersion: String
    ) -> Self {
        Self(
            appIdentifier: nonEmpty(bundleIdentifier),
            appVersion: nonEmpty(
                infoDictionary?["CFBundleShortVersionString"] as? String
            ),
            appBuild: nonEmpty(infoDictionary?["CFBundleVersion"] as? String),
            operatingSystemVersion: operatingSystemVersion.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
        )
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}

struct TranscriptionSettingsSnapshot: Codable, Sendable, Equatable {
    let selectedLanguage: String
    let translateToEnglish: Bool
    let suppressBlankAudio: Bool
    let showTimestamps: Bool
    let temperature: Double
    let noSpeechThreshold: Double
    let initialPrompt: String
    let useBeamSearch: Bool
    let beamSize: Int
    let useAsianAutocorrect: Bool
    let removeFillerWords: Bool
    let semanticEditingEnabled: Bool
    let semanticEditingMode: String
    let semanticEditingGlossary: [String]
    let semanticEditingPipelineVersion: String?
    let selectedEngine: String
    let fluidAudioModelVersion: String
    let whisperModelPath: String?

    init(settings: Settings) {
        selectedLanguage = settings.selectedLanguage
        translateToEnglish = settings.translateToEnglish
        suppressBlankAudio = settings.suppressBlankAudio
        showTimestamps = settings.showTimestamps
        temperature = settings.temperature
        noSpeechThreshold = settings.noSpeechThreshold
        initialPrompt = settings.initialPrompt
        useBeamSearch = settings.useBeamSearch
        beamSize = settings.beamSize
        useAsianAutocorrect = settings.useAsianAutocorrect
        removeFillerWords = settings.removeFillerWords
        semanticEditingEnabled = settings.semanticEditingEnabled
        semanticEditingMode = settings.semanticEditingMode.rawValue
        semanticEditingGlossary = settings.semanticEditingGlossary
        semanticEditingPipelineVersion = settings.semanticEditingPipelineVersion.rawValue
        selectedEngine = settings.selectedEngine
        fluidAudioModelVersion = settings.fluidAudioModelVersion
        whisperModelPath = settings.whisperModelPath
    }

    func restoringSettings(current: Settings = Settings()) -> Settings {
        var restored = current
        restored.selectedLanguage = selectedLanguage
        restored.translateToEnglish = translateToEnglish
        restored.suppressBlankAudio = suppressBlankAudio
        restored.showTimestamps = showTimestamps
        restored.temperature = temperature
        restored.noSpeechThreshold = noSpeechThreshold
        restored.initialPrompt = initialPrompt
        restored.useBeamSearch = useBeamSearch
        restored.beamSize = beamSize
        restored.useAsianAutocorrect = useAsianAutocorrect
        restored.removeFillerWords = removeFillerWords
        restored.semanticEditingEnabled = semanticEditingEnabled
        restored.semanticEditingMode = SemanticEditingMode.storedValue(semanticEditingMode)
        restored.semanticEditingGlossary = semanticEditingGlossary
        restored.semanticEditingPipelineVersion = SemanticEditingPipelineSelection.storedValue(
            semanticEditingPipelineVersion
        )
        restored.selectedEngine = selectedEngine
        restored.fluidAudioModelVersion = fluidAudioModelVersion
        restored.whisperModelPath = whisperModelPath ?? current.whisperModelPath
        return restored
    }
}

extension TranscriptionPurpose {
    var persistedValue: String {
        switch self {
        case .dictation: return "dictation"
        case .fileImport: return "fileImport"
        }
    }

    init(persistedValue: String?) {
        self = persistedValue == "dictation" ? .dictation : .fileImport
    }
}

struct Recording: Identifiable, Codable, FetchableRecord, PersistableRecord, Equatable {
    let id: UUID
    let timestamp: Date
    let fileName: String
    var transcription: String
    let duration: TimeInterval
    var status: RecordingStatus
    var progress: Float
    var sourceFileURL: String?
    var engineTranscription: String? = nil
    var deterministicTranscription: String? = nil
    var semanticCandidate: String? = nil
    var semanticEditingMode: String? = nil
    var semanticPromptVersion: String? = nil
    var semanticEditingOutcome: String? = nil
    var semanticEditingReasonCodes: String? = nil
    var engineConfidence: Float? = nil
    var semanticRequestSnapshot: String? = nil
    var semanticDiagnostics: Data? = nil
    var semanticEngineIdentifier: String? = nil
    var semanticModelIdentifier: String? = nil
    var semanticPipelineVersion: String? = nil
    var runAppIdentifier: String? = nil
    var runAppVersion: String? = nil
    var runAppBuild: String? = nil
    var runOperatingSystemVersion: String? = nil
    var transcriptionPurpose: String? = nil
    var settingsSnapshot: Data? = nil
    var revision: Int64 = 0
    var isRegeneration: Bool = false
    
    enum CodingKeys: String, CodingKey {
        case id, timestamp, fileName, transcription, duration, status, progress, sourceFileURL
        case engineTranscription, deterministicTranscription, semanticCandidate
        case semanticEditingMode, semanticPromptVersion, semanticEditingOutcome
        case semanticEditingReasonCodes, engineConfidence
        case semanticRequestSnapshot, semanticDiagnostics, semanticEngineIdentifier
        case semanticModelIdentifier, semanticPipelineVersion
        case runAppIdentifier, runAppVersion, runAppBuild, runOperatingSystemVersion
        case transcriptionPurpose, settingsSnapshot, revision, isRegeneration
    }

    static func == (lhs: Recording, rhs: Recording) -> Bool {
        return lhs.id == rhs.id &&
               lhs.status == rhs.status &&
               lhs.progress == rhs.progress &&
               lhs.transcription == rhs.transcription &&
               lhs.revision == rhs.revision &&
               lhs.isRegeneration == rhs.isRegeneration
    }

    static var recordingsDirectory: URL {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        let appDirectory = applicationSupport.appendingPathComponent(Bundle.main.bundleIdentifier!)
        return appDirectory.appendingPathComponent("recordings")
    }

    static func fileName(for id: UUID) -> String {
        "\(id.uuidString.lowercased()).wav"
    }

    var url: URL {
        Self.recordingsDirectory.appendingPathComponent(fileName)
    }
    
    var isPending: Bool {
        status == .pending || status == .converting || status == .transcribing
    }
    
    var sourceFileName: String? {
        guard let sourceFileURL = sourceFileURL else { return nil }
        return URL(fileURLWithPath: sourceFileURL).lastPathComponent
    }

    static let databaseTableName = "recordings"

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let timestamp = Column(CodingKeys.timestamp)
        static let fileName = Column(CodingKeys.fileName)
        static let transcription = Column(CodingKeys.transcription)
        static let duration = Column(CodingKeys.duration)
        static let status = Column(CodingKeys.status)
        static let progress = Column(CodingKeys.progress)
        static let sourceFileURL = Column(CodingKeys.sourceFileURL)
        static let engineTranscription = Column(CodingKeys.engineTranscription)
        static let deterministicTranscription = Column(CodingKeys.deterministicTranscription)
        static let semanticCandidate = Column(CodingKeys.semanticCandidate)
        static let semanticEditingMode = Column(CodingKeys.semanticEditingMode)
        static let semanticPromptVersion = Column(CodingKeys.semanticPromptVersion)
        static let semanticEditingOutcome = Column(CodingKeys.semanticEditingOutcome)
        static let semanticEditingReasonCodes = Column(CodingKeys.semanticEditingReasonCodes)
        static let engineConfidence = Column(CodingKeys.engineConfidence)
        static let semanticRequestSnapshot = Column(CodingKeys.semanticRequestSnapshot)
        static let semanticDiagnostics = Column(CodingKeys.semanticDiagnostics)
        static let semanticEngineIdentifier = Column(CodingKeys.semanticEngineIdentifier)
        static let semanticModelIdentifier = Column(CodingKeys.semanticModelIdentifier)
        static let semanticPipelineVersion = Column(CodingKeys.semanticPipelineVersion)
        static let runAppIdentifier = Column(CodingKeys.runAppIdentifier)
        static let runAppVersion = Column(CodingKeys.runAppVersion)
        static let runAppBuild = Column(CodingKeys.runAppBuild)
        static let runOperatingSystemVersion = Column(
            CodingKeys.runOperatingSystemVersion
        )
        static let transcriptionPurpose = Column(CodingKeys.transcriptionPurpose)
        static let settingsSnapshot = Column(CodingKeys.settingsSnapshot)
        static let revision = Column(CodingKeys.revision)
        static let isRegeneration = Column(CodingKeys.isRegeneration)
    }

    var originalPurpose: TranscriptionPurpose {
        TranscriptionPurpose(persistedValue: transcriptionPurpose)
    }

    var originalSettingsSnapshot: TranscriptionSettingsSnapshot? {
        guard let settingsSnapshot else { return nil }
        return try? JSONDecoder().decode(
            TranscriptionSettingsSnapshot.self,
            from: settingsSnapshot
        )
    }

    /// Resolves the user's regeneration choice immediately, before the row is
    /// placed back on the queue. Persisting this value makes `.current`
    /// durable across preference changes and app restarts.
    func settingsSnapshotForRegeneration(
        policy: RegenerationSettingsPolicy,
        currentSettings: Settings
    ) -> TranscriptionSettingsSnapshot {
        switch policy {
        case .original:
            return originalSettingsSnapshot
                ?? TranscriptionSettingsSnapshot(settings: currentSettings)
        case .current:
            return TranscriptionSettingsSnapshot(settings: currentSettings)
        }
    }

    /// Returns the settings attributed to this queued recording. A legacy row
    /// without a snapshot continues to fall back to the current settings.
    func settingsForTranscription(currentSettings: Settings) -> Settings {
        originalSettingsSnapshot?.restoringSettings(current: currentSettings)
            ?? currentSettings
    }
}

/// Full committed row notification consumed by history UI.
struct RecordingChange: Equatable {
    let recording: Recording

    var revision: Int64 { recording.revision }
}

@MainActor
class RecordingStore: ObservableObject, RecordingRegenerationPersisting {
    static let shared = RecordingStore()

    @Published private(set) var recordings: [Recording] = []
    private let dbQueue: DatabaseQueue

    private init() {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        let appDirectory = applicationSupport.appendingPathComponent(Bundle.main.bundleIdentifier!)
        let dbPath = appDirectory.appendingPathComponent("recordings.sqlite")

        print("Database path: \(dbPath.path)")

        do {
            try FileManager.default.createDirectory(
                at: appDirectory, withIntermediateDirectories: true)
            dbQueue = try DatabaseQueue(path: dbPath.path)
            try setupDatabase()
        } catch {
            fatalError("Failed to setup database: \(error)")
        }
    }

    /// Injectable storage used by focused lifecycle tests. Production keeps
    /// using the application-support database owned by `shared`.
    init(databaseQueue: DatabaseQueue) throws {
        self.dbQueue = databaseQueue
        try setupDatabase()
    }

    private nonisolated func setupDatabase() throws {
        var migrator = DatabaseMigrator()
        
        migrator.registerMigration("v1") { db in
            try db.create(table: Recording.databaseTableName, ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("timestamp", .datetime).notNull().indexed()
                t.column("fileName", .text).notNull()
                t.column("transcription", .text).notNull().indexed().collate(.nocase)
                t.column("duration", .double).notNull()
            }
        }
        
        migrator.registerMigration("v2_add_status") { db in
            let columns = try db.columns(in: Recording.databaseTableName)
            let columnNames = columns.map { $0.name }
            
            if !columnNames.contains("status") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "status", .text).notNull().defaults(to: "completed")
                }
            }
            if !columnNames.contains("progress") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "progress", .double).notNull().defaults(to: 1.0)
                }
            }
            if !columnNames.contains("sourceFileURL") {
                try db.alter(table: Recording.databaseTableName) { t in
                    t.add(column: "sourceFileURL", .text)
                }
            }
        }

        migrator.registerMigration("v3_semantic_editing_diagnostics") { db in
            let columnNames = Set(try db.columns(in: Recording.databaseTableName).map(\.name))
            try db.alter(table: Recording.databaseTableName) { table in
                if !columnNames.contains("engineTranscription") {
                    table.add(column: "engineTranscription", .text)
                }
                if !columnNames.contains("deterministicTranscription") {
                    table.add(column: "deterministicTranscription", .text)
                }
                if !columnNames.contains("semanticCandidate") {
                    table.add(column: "semanticCandidate", .text)
                }
                if !columnNames.contains("semanticEditingMode") {
                    table.add(column: "semanticEditingMode", .text)
                }
                if !columnNames.contains("semanticPromptVersion") {
                    table.add(column: "semanticPromptVersion", .text)
                }
                if !columnNames.contains("semanticEditingOutcome") {
                    table.add(column: "semanticEditingOutcome", .text)
                }
                if !columnNames.contains("semanticEditingReasonCodes") {
                    table.add(column: "semanticEditingReasonCodes", .text)
                }
                if !columnNames.contains("engineConfidence") {
                    table.add(column: "engineConfidence", .double)
                }
            }
        }

        migrator.registerMigration("v4_recording_lifecycle") { db in
            let columnNames = Set(try db.columns(in: Recording.databaseTableName).map(\.name))
            try db.alter(table: Recording.databaseTableName) { table in
                if !columnNames.contains("transcriptionPurpose") {
                    table.add(column: "transcriptionPurpose", .text)
                }
                if !columnNames.contains("settingsSnapshot") {
                    table.add(column: "settingsSnapshot", .blob)
                }
            }

            // Older rows did not record their origin. Dictations use the
            // app-owned recording as their source; imported files retain their
            // external source path. Ambiguous rows safely retain file-import
            // behavior.
            let recordingsPath = Recording.recordingsDirectory.path + "/"
            try db.execute(
                sql: """
                    UPDATE recordings
                    SET transcriptionPurpose = CASE
                        WHEN sourceFileURL = (? || fileName) THEN 'dictation'
                        ELSE 'fileImport'
                    END
                    WHERE transcriptionPurpose IS NULL
                    """,
                arguments: [recordingsPath]
            )
        }

        migrator.registerMigration("v5_source_first_diagnostics") { db in
            let columnNames = Set(try db.columns(in: Recording.databaseTableName).map(\.name))
            try db.alter(table: Recording.databaseTableName) { table in
                if !columnNames.contains("semanticRequestSnapshot") {
                    table.add(column: "semanticRequestSnapshot", .text)
                }
                if !columnNames.contains("semanticDiagnostics") {
                    table.add(column: "semanticDiagnostics", .blob)
                }
                if !columnNames.contains("semanticEngineIdentifier") {
                    table.add(column: "semanticEngineIdentifier", .text)
                }
                if !columnNames.contains("semanticModelIdentifier") {
                    table.add(column: "semanticModelIdentifier", .text)
                }
                if !columnNames.contains("semanticPipelineVersion") {
                    table.add(column: "semanticPipelineVersion", .text)
                }
            }
        }

        migrator.registerMigration("v6_revisioned_recording_lifecycle") { db in
            let columnNames = Set(try db.columns(in: Recording.databaseTableName).map(\.name))
            try db.alter(table: Recording.databaseTableName) { table in
                if !columnNames.contains("revision") {
                    table.add(column: "revision", .integer).notNull().defaults(to: 0)
                }
                if !columnNames.contains("isRegeneration") {
                    table.add(column: "isRegeneration", .boolean).notNull().defaults(to: false)
                }
            }
        }

        migrator.registerMigration("v7_transcription_run_identity") { db in
            let columnNames = Set(
                try db.columns(in: Recording.databaseTableName).map(\.name)
            )
            try db.alter(table: Recording.databaseTableName) { table in
                if !columnNames.contains("runAppIdentifier") {
                    table.add(column: "runAppIdentifier", .text)
                }
                if !columnNames.contains("runAppVersion") {
                    table.add(column: "runAppVersion", .text)
                }
                if !columnNames.contains("runAppBuild") {
                    table.add(column: "runAppBuild", .text)
                }
                if !columnNames.contains("runOperatingSystemVersion") {
                    table.add(column: "runOperatingSystemVersion", .text)
                }
            }
            // Older builds encoded the OS version as if it were a Foundation
            // Models build identifier. That value was not model metadata.
            try db.execute(
                sql: """
                    UPDATE recordings
                    SET semanticModelIdentifier = NULL
                    WHERE semanticEngineIdentifier = 'Apple Foundation Models'
                      AND semanticModelIdentifier LIKE 'system-language-model/%'
                    """
            )
        }
        
        try migrator.migrate(dbQueue)
    }
    
    nonisolated func fetchAllRecordings() async throws -> [Recording] {
        try await dbQueue.read { db in
            try Recording
                .order(Recording.Columns.timestamp.desc)
                .fetchAll(db)
        }
    }
    
    nonisolated func fetchRecordings(limit: Int, offset: Int) async throws -> [Recording] {
        try await dbQueue.read { db in
            try Recording
                .order(Recording.Columns.timestamp.desc)
                .limit(limit, offset: offset)
                .fetchAll(db)
        }
    }

    func getPendingRecordings() -> [Recording] {
        do {
            return try dbQueue.read { db in
                try Recording
                    .filter([RecordingStatus.pending.rawValue, RecordingStatus.converting.rawValue, RecordingStatus.transcribing.rawValue].contains(Recording.Columns.status))
                    .order(Recording.Columns.timestamp.asc)
                    .fetchAll(db)
            }
        } catch {
            print("Failed to get pending recordings: \(error)")
            return []
        }
    }

    func getNextPendingRecording() -> Recording? {
        do {
            return try dbQueue.read { db in
                try Recording
                    .filter([RecordingStatus.pending.rawValue, RecordingStatus.converting.rawValue, RecordingStatus.transcribing.rawValue].contains(Recording.Columns.status))
                    .order(Recording.Columns.timestamp.asc)
                    .limit(1)
                    .fetchOne(db)
            }
        } catch {
            print("Failed to get next pending recording: \(error)")
            return nil
        }
    }

    static let recordingsDidUpdateNotification = Notification.Name("RecordingStore.recordingsDidUpdate")
    static let recordingDidChangeNotification = Notification.Name("RecordingStore.recordingDidChange")

    private func publishCommitted(_ recording: Recording) {
        if let index = recordings.firstIndex(where: { $0.id == recording.id }) {
            guard recording.revision >= recordings[index].revision else { return }
            recordings[index] = recording
        } else {
            recordings.append(recording)
            recordings.sort { $0.timestamp > $1.timestamp }
        }
        NotificationCenter.default.post(
            name: Self.recordingDidChangeNotification,
            object: RecordingChange(recording: recording)
        )
    }

    func addRecording(_ recording: Recording) {
        Task {
            do {
                try await insertRecording(recording)
                await MainActor.run {
                    self.publishCommitted(recording)
                    NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
                }
            } catch {
                print("Failed to add recording: \(error)")
            }
        }
    }
    
    func addRecordingSync(_ recording: Recording) async throws {
        try await insertRecording(recording)
        await MainActor.run {
            self.publishCommitted(recording)
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        }
    }
    
    private nonisolated func insertRecording(_ recording: Recording) async throws {
        try await dbQueue.write { db in
            try recording.insert(db)
        }
    }
    
    func updateRecording(_ recording: Recording) {
        Task {
            do {
                try await updateRecordingSync(recording)
            } catch {
                print("Failed to update recording: \(error)")
            }
        }
    }
    
    func updateRecordingSync(_ recording: Recording) async throws {
        let committed = try await replaceRecordingUsingCompareAndSet(recording)
        await MainActor.run {
            self.publishCommitted(committed)
            NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
        }
    }
    
    func updateRecordingProgressOnly(_ id: UUID, transcription: String, progress: Float, status: RecordingStatus) {
        Task {
            await updateRecordingProgressOnlySync(id, transcription: transcription, progress: progress, status: status)
        }
    }
    
    static let recordingProgressDidUpdateNotification = Notification.Name("RecordingStore.recordingProgressDidUpdate")

    /// Transactional recording transition. The SQL predicate includes both
    /// source status and revision, so the returned row is the exact committed
    /// state and a stale writer cannot overwrite a cancellation.
    @discardableResult
    func transitionRecording(
        _ id: UUID,
        expectedStatuses: Set<RecordingStatus>,
        status: RecordingStatus,
        progress: Float,
        transcription: String? = nil,
        isRegeneration: Bool? = nil,
        processedTranscription: ProcessedTranscription? = nil
    ) async throws -> Recording {
        var assignments: [ColumnAssignment] = [
            Recording.Columns.progress.set(to: progress),
            Recording.Columns.status.set(to: status.rawValue)
        ]
        if let transcription {
            assignments.append(Recording.Columns.transcription.set(to: transcription))
        }
        if let isRegeneration {
            assignments.append(Recording.Columns.isRegeneration.set(to: isRegeneration))
        }
        if let processedTranscription {
            let runIdentity = TranscriptionRunIdentity.current
            var persistedDiagnostics = processedTranscription.semanticEditingDiagnostics
            if persistedDiagnostics.requestSnapshot == nil,
               let requestSnapshot = processedTranscription.requestSnapshot {
                persistedDiagnostics.requestSnapshot = SemanticEditingSnapshotRecord(
                    snapshot: requestSnapshot
                )
            }
            let encodedDiagnostics = try SemanticEditingDiagnosticsPersistence.encode(
                persistedDiagnostics
            )
            assignments.append(contentsOf: [
                Recording.Columns.engineTranscription.set(to: processedTranscription.engineText),
                Recording.Columns.deterministicTranscription.set(
                    to: processedTranscription.deterministicText
                ),
                Recording.Columns.semanticCandidate.set(
                    to: processedTranscription.semanticCandidateText
                ),
                Recording.Columns.semanticEditingMode.set(
                    to: processedTranscription.semanticEditingMode?.rawValue
                ),
                Recording.Columns.semanticPromptVersion.set(
                    to: processedTranscription.semanticPromptVersion
                ),
                Recording.Columns.semanticEditingOutcome.set(
                    to: processedTranscription.semanticEditingOutcome.diagnosticCode
                ),
                Recording.Columns.semanticEditingReasonCodes.set(
                    to: processedTranscription.validationReasonCodes.joined(separator: ",")
                ),
                Recording.Columns.engineConfidence.set(to: processedTranscription.engineConfidence),
                Recording.Columns.semanticRequestSnapshot.set(
                    to: processedTranscription.requestSnapshot?.text
                ),
                Recording.Columns.semanticDiagnostics.set(
                    to: encodedDiagnostics
                ),
                Recording.Columns.semanticEngineIdentifier.set(
                    to: processedTranscription.semanticEngineIdentifier
                ),
                Recording.Columns.semanticModelIdentifier.set(
                    to: processedTranscription.semanticModelIdentifier
                ),
                Recording.Columns.semanticPipelineVersion.set(
                    to: processedTranscription.pipelineVersion
                ),
                Recording.Columns.runAppIdentifier.set(
                    to: runIdentity.appIdentifier
                ),
                Recording.Columns.runAppVersion.set(to: runIdentity.appVersion),
                Recording.Columns.runAppBuild.set(to: runIdentity.appBuild),
                Recording.Columns.runOperatingSystemVersion.set(
                    to: runIdentity.operatingSystemVersion
                )
            ])
        }

        let committed = try await commitTransition(
            id,
            expectedStatuses: expectedStatuses,
            destination: status,
            allowsCanceledSource: false,
            assignments: assignments
        )
        publishCommitted(committed)
        postLegacyProgressNotification(committed)
        return committed
    }

    @discardableResult
    func updateRecordingProgressOnlySync(
        _ id: UUID,
        transcription: String,
        progress: Float,
        status: RecordingStatus,
        isRegeneration: Bool? = nil,
        processedTranscription: ProcessedTranscription? = nil
    ) async -> Recording? {
        do {
            return try await transitionRecording(
                id,
                expectedStatuses: RecordingStatus.allowedSources(for: status),
                status: status,
                progress: progress,
                transcription: transcription,
                isRegeneration: isRegeneration,
                processedTranscription: processedTranscription
            )
        } catch RecordingTransitionError.canceledIsAbsorbing {
            return nil
        } catch RecordingTransitionError.sourceStatusMismatch {
            return nil
        } catch RecordingTransitionError.notFound {
            return nil
        } catch {
            print("Failed to update recording progress: \(error)")
            return nil
        }
    }

    @discardableResult
    func updateSourceFileURL(_ id: UUID, sourceURL: String) async throws -> Recording {
        let committed = try await commitTransition(
            id,
            expectedStatuses: [.pending],
            destination: .pending,
            allowsCanceledSource: false,
            assignments: [Recording.Columns.sourceFileURL.set(to: sourceURL)]
        )
        publishCommitted(committed)
        postLegacyProgressNotification(committed)
        return committed
    }

    @discardableResult
    func updateRecordingStatusOnly(
        _ id: UUID,
        progress: Float,
        status: RecordingStatus,
        isRegeneration: Bool? = nil
    ) async -> Recording? {
        do {
            return try await transitionRecording(
                id,
                expectedStatuses: RecordingStatus.allowedSources(for: status),
                status: status,
                progress: progress,
                isRegeneration: isRegeneration
            )
        } catch RecordingTransitionError.canceledIsAbsorbing {
            return nil
        } catch RecordingTransitionError.sourceStatusMismatch {
            return nil
        } catch RecordingTransitionError.notFound {
            return nil
        } catch {
            print("Failed to update recording status: \(error)")
            return nil
        }
    }

    /// A cancellation-specific persistence surface that never collapses a
    /// database failure into an ordinary transition rejection.
    @discardableResult
    func cancelRecordingDurably(
        _ id: UUID,
        progress: Float = 0
    ) async throws -> DurableRecordingCancellationResult {
        do {
            let committed = try await commitTransition(
                id,
                expectedStatuses: RecordingStatus.allowedSources(for: .canceled),
                destination: .canceled,
                allowsCanceledSource: false,
                assignments: [
                    Recording.Columns.progress.set(to: progress),
                    Recording.Columns.status.set(to: RecordingStatus.canceled.rawValue)
                ]
            )
            publishCommitted(committed)
            postLegacyProgressNotification(committed)
            return .committed(committed)
        } catch RecordingTransitionError.notFound {
            return .absent
        } catch RecordingTransitionError.sourceStatusMismatch(_, let actual) {
            return .alreadyTerminal(actual)
        }
    }

    private func postLegacyProgressNotification(_ recording: Recording) {
        NotificationCenter.default.post(
            name: Self.recordingProgressDidUpdateNotification,
            object: nil,
            userInfo: [
                "id": recording.id,
                "transcription": recording.transcription,
                "progress": recording.progress,
                "status": recording.status,
                "isRegeneration": recording.isRegeneration,
                "revision": recording.revision
            ]
        )
    }

    private nonisolated func commitTransition(
        _ id: UUID,
        expectedStatuses: Set<RecordingStatus>?,
        destination: RecordingStatus,
        expectedRevision: Int64? = nil,
        allowsCanceledSource: Bool,
        assignments: [ColumnAssignment]
    ) async throws -> Recording {
        try await dbQueue.write { db in
            guard let current = try Recording
                .filter(Recording.Columns.id == id)
                .fetchOne(db) else {
                throw RecordingTransitionError.notFound(id)
            }
            if let expectedRevision, current.revision != expectedRevision {
                throw RecordingTransitionError.compareAndSetFailed(id)
            }

            if current.status == .canceled && !allowsCanceledSource {
                if destination == .canceled { return current }
                throw RecordingTransitionError.canceledIsAbsorbing(id)
            }
            if let expectedStatuses, !expectedStatuses.contains(current.status) {
                throw RecordingTransitionError.sourceStatusMismatch(
                    expected: expectedStatuses,
                    actual: current.status
                )
            }

            var revisionedAssignments = assignments
            revisionedAssignments.append(
                Recording.Columns.revision.set(to: current.revision + 1)
            )
            let updatedCount = try Recording
                .filter(Recording.Columns.id == id)
                .filter(Recording.Columns.status == current.status.rawValue)
                .filter(Recording.Columns.revision == current.revision)
                .updateAll(db, revisionedAssignments)
            guard updatedCount == 1,
                  let committed = try Recording
                    .filter(Recording.Columns.id == id)
                    .fetchOne(db) else {
                throw RecordingTransitionError.compareAndSetFailed(id)
            }
            return committed
        }
    }

    /// Moves a recording back to the queue and clears all derived output in
    /// the same transaction. The visible transcription remains available while
    /// regeneration runs, but no stale diagnostics can be mistaken for the new
    /// attempt.
    @discardableResult
    func prepareRecordingForRegeneration(
        _ id: UUID,
        expectedRevision: Int64,
        settingsSnapshot: TranscriptionSettingsSnapshot,
        sourceURL: String? = nil
    ) async throws -> Recording {
        let encodedSettingsSnapshot = try JSONEncoder().encode(settingsSnapshot)
        var assignments: [ColumnAssignment] = [
            Recording.Columns.progress.set(to: 0.0),
            Recording.Columns.status.set(to: RecordingStatus.pending.rawValue),
            Recording.Columns.isRegeneration.set(to: true),
            Recording.Columns.settingsSnapshot.set(to: encodedSettingsSnapshot),
            Recording.Columns.engineTranscription.set(to: nil),
            Recording.Columns.deterministicTranscription.set(to: nil),
            Recording.Columns.semanticCandidate.set(to: nil),
            Recording.Columns.semanticEditingMode.set(to: nil),
            Recording.Columns.semanticPromptVersion.set(to: nil),
            Recording.Columns.semanticEditingOutcome.set(to: nil),
            Recording.Columns.semanticEditingReasonCodes.set(to: nil),
            Recording.Columns.engineConfidence.set(to: nil),
            Recording.Columns.semanticRequestSnapshot.set(to: nil),
            Recording.Columns.semanticDiagnostics.set(to: nil),
            Recording.Columns.semanticEngineIdentifier.set(to: nil),
            Recording.Columns.semanticModelIdentifier.set(to: nil),
            Recording.Columns.semanticPipelineVersion.set(to: nil),
            Recording.Columns.runAppIdentifier.set(to: nil),
            Recording.Columns.runAppVersion.set(to: nil),
            Recording.Columns.runAppBuild.set(to: nil),
            Recording.Columns.runOperatingSystemVersion.set(to: nil)
        ]
        if let sourceURL {
            assignments.append(Recording.Columns.sourceFileURL.set(to: sourceURL))
        }
        let committed = try await commitTransition(
            id,
            expectedStatuses: [.completed, .failed, .canceled],
            destination: .pending,
            expectedRevision: expectedRevision,
            allowsCanceledSource: true,
            assignments: assignments
        )
        publishCommitted(committed)
        postLegacyProgressNotification(committed)
        return committed
    }

    private nonisolated func replaceRecordingUsingCompareAndSet(
        _ recording: Recording
    ) async throws -> Recording {
        try await dbQueue.write { db in
            guard let current = try Recording
                .filter(Recording.Columns.id == recording.id)
                .fetchOne(db) else {
                throw RecordingTransitionError.notFound(recording.id)
            }
            if current.status == .canceled && recording.status != .canceled {
                throw RecordingTransitionError.canceledIsAbsorbing(recording.id)
            }
            guard current.revision == recording.revision else {
                throw RecordingTransitionError.compareAndSetFailed(recording.id)
            }
            var replacement = recording
            replacement.revision = current.revision + 1
            try replacement.update(db)
            return replacement
        }
    }

    /// Permanently deletes persisted data and audio only. Cancellation is an
    /// orchestration concern owned by TranscriptionQueue.
    func deleteRecordingPermanently(_ recording: Recording) async throws {
        try await deleteRecordingFromDB(recording)
        try? FileManager.default.removeItem(at: recording.url)
        recordings.removeAll { $0.id == recording.id }
        NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
    }
    
    private nonisolated func deleteRecordingFromDB(_ recording: Recording) async throws {
        try await dbQueue.write { db in
            _ = try recording.delete(db)
        }
    }

    /// Permanently removes rows and audio only. Queue cancellation is kept in
    /// TranscriptionQueue so persistence never calls orchestration.
    func deleteAllRecordingsPermanently() async throws {
        let allRecordings = try await fetchAllRecordings()
        for recording in allRecordings {
            try? FileManager.default.removeItem(at: recording.url)
        }
        try await deleteAllRecordingsFromDB()
        recordings.removeAll()
        NotificationCenter.default.post(name: Self.recordingsDidUpdateNotification, object: nil)
    }
    
    private nonisolated func deleteAllRecordingsFromDB() async throws {
        try await dbQueue.write { db in
            _ = try Recording.deleteAll(db)
        }
    }

    func searchRecordings(query: String) -> [Recording] {
        do {
            return try dbQueue.read { db in
                try Recording
                    .filter(Recording.Columns.transcription.like("%\(query)%").collating(.nocase))
                    .order(Recording.Columns.timestamp.desc)
                    .limit(100)
                    .fetchAll(db)
            }
        } catch {
            print("Failed to search recordings: \(error)")
            return []
        }
    }
    
    nonisolated func searchRecordingsAsync(query: String, limit: Int = 100, offset: Int = 0) async -> [Recording] {
        do {
            return try await dbQueue.read { db in
                try Recording
                    .filter(Recording.Columns.transcription.like("%\(query)%").collating(.nocase))
                    .order(Recording.Columns.timestamp.desc)
                    .limit(limit, offset: offset)
                    .fetchAll(db)
            }
        } catch {
            print("Failed to search recordings: \(error)")
            return []
        }
    }
}
