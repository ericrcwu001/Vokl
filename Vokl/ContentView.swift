//
//  ContentView.swift
//  Vokl
//
//  Created by user on 05.02.2025.
//

import AVFoundation
import Combine
import KeyboardShortcuts
import SwiftUI
import UniformTypeIdentifiers

/// Combines database pages with already-observed committed rows. A delayed
/// fetch can add older rows, but it can never replace a larger revision for the
/// same recording.
struct RecordingHistoryRevisionMerger {
    static func newest(
        existing: Recording?,
        candidate: Recording
    ) -> Recording {
        guard let existing else { return candidate }
        return candidate.revision > existing.revision ? candidate : existing
    }

    static func merge(
        current: [Recording],
        fetched: [Recording]
    ) -> [Recording] {
        var rowsByID: [UUID: Recording] = [:]
        for row in current + fetched {
            rowsByID[row.id] = newest(
                existing: rowsByID[row.id],
                candidate: row
            )
        }
        return rowsByID.values.sorted {
            if $0.timestamp == $1.timestamp {
                return $0.id.uuidString < $1.id.uuidString
            }
            return $0.timestamp > $1.timestamp
        }
    }
}

struct SemanticEditingBadgePresentation: Equatable {
    let label: String
    let isWarning: Bool
}

enum SemanticEditingHistoryPresentation {
    static func diagnostics(from data: Data?) -> SemanticEditingDiagnostics? {
        guard let data,
              let diagnostics = try? JSONDecoder().decode(
                  SemanticEditingDiagnostics.self,
                  from: data
              ), (1...5).contains(diagnostics.schemaVersion) else {
            return nil
        }
        if let snapshot = diagnostics.requestSnapshot,
           !snapshot.isReplayComplete {
            return nil
        }
        return diagnostics
    }

    static func badge(
        outcome: String?,
        diagnosticsDecodeFailed: Bool = false
    ) -> SemanticEditingBadgePresentation? {
        if diagnosticsDecodeFailed {
            return SemanticEditingBadgePresentation(
                label: "Diagnostics unavailable",
                isWarning: true
            )
        }
        guard let outcome else { return nil }
        switch outcome {
        case "disabled":
            return nil
        case "edited":
            return SemanticEditingBadgePresentation(label: "Edited", isWarning: false)
        case "unchangedClean":
            return SemanticEditingBadgePresentation(label: "Clean", isWarning: false)
        case "degraded.residualWork":
            return SemanticEditingBadgePresentation(label: "Residual work", isWarning: true)
        case "degraded.partialChunkFailure":
            return SemanticEditingBadgePresentation(label: "Partial fallback", isWarning: true)
        case "degraded.baselineOnly":
            return SemanticEditingBadgePresentation(label: "Baseline only", isWarning: true)
        case "fullyRestored", "partiallyRestored":
            return SemanticEditingBadgePresentation(label: "Sanitized", isWarning: false)
        case "unchanged":
            return SemanticEditingBadgePresentation(label: "Legacy unchanged", isWarning: false)
        default:
            if outcome.hasPrefix("fallback.") || outcome.hasPrefix("notEligible.") {
                return SemanticEditingBadgePresentation(label: "Baseline", isWarning: true)
            }
            return SemanticEditingBadgePresentation(label: "Unknown outcome", isWarning: true)
        }
    }

    static func rejectionLines(
        diagnostics: SemanticEditingDiagnostics
    ) -> [String] {
        var lines: [String] = []
        var seen = Set<String>()
        func appendUnique(_ line: String) {
            guard seen.insert(line).inserted else { return }
            lines.append(line)
        }

        for record in diagnostics.rejectedOperationRecords {
            appendUnique(
                "Operation \(record.operationID) · \(record.rejectionCode ?? "ops.rejected")"
            )
        }
        for proposal in diagnostics.asrProposalRecords where !proposal.accepted {
            let atomIDs = proposal.sourceAtomIDs.map(String.init).joined(separator: ",")
            appendUnique("ASR atoms [\(atomIDs)] · \(proposal.decisionCode)")
        }
        for detail in diagnostics.rejected {
            if let operationID = detail.operationID {
                appendUnique("Operation \(operationID) · \(detail.code)")
            } else if detail.code.hasPrefix("asr.") {
                appendUnique("ASR · \(detail.code)")
            } else if detail.code.hasPrefix("format.") {
                let numericGap = detail.detail.flatMap { value in
                    value.allSatisfy(\.isNumber) ? value : nil
                }
                appendUnique(
                    "Formatting\(numericGap.map { " gap \($0)" } ?? "") · \(detail.code)"
                )
            } else {
                let chunk = detail.chunkIndex.map { " chunk \($0)" } ?? ""
                appendUnique("Diagnostic\(chunk) · \(detail.code)")
            }
        }
        return lines
    }
}

@MainActor
class ContentViewModel: ObservableObject {
    @Published var transcriptionService = TranscriptionService.shared
    @Published var transcriptionQueue = TranscriptionQueue.shared
    @Published var recordingStore = RecordingStore.shared
    @Published var recordings: [Recording] = []
    @Published var isLoadingMore = false
    @Published var canLoadMore = true
    @Published var microphoneService = MicrophoneService.shared
    @Published var shouldClearSearch = false
    
    private var currentPage = 0
    private let pageSize = 100
    private var currentSearchQuery = ""
    private var loadGeneration: UInt64 = 0
    private var latestCommittedRows: [UUID: Recording] = [:]
    private let recordingCoordinator = RecordingCoordinator.shared
    private var cancellables = Set<AnyCancellable>()
    
    init() {
        recordingCoordinator.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    var state: RecordingState { recordingCoordinator.state }
    var isBlinking: Bool { recordingCoordinator.isBlinking }
    var recordingDuration: TimeInterval { recordingCoordinator.recordingDuration }
    
    func loadInitialData() {
        loadGeneration &+= 1
        currentSearchQuery = ""
        currentPage = 0
        canLoadMore = true
        isLoadingMore = false
        recordings = []
        loadMore()
    }

    func loadMore() {
        guard !isLoadingMore && canLoadMore else { return }
        isLoadingMore = true
        
        // Capture current state for async task
        let page = currentPage
        let limit = pageSize
        let query = currentSearchQuery
        let offset = page * limit
        let generation = loadGeneration
        
        
        Task {
            let newRecordings: [Recording]
            if query.isEmpty {
                newRecordings = try await recordingStore.fetchRecordings(limit: limit, offset: offset)
            } else {
                newRecordings = await recordingStore.searchRecordingsAsync(query: query, limit: limit, offset: offset)
            }
            
            
            guard self.loadGeneration == generation,
                  self.currentSearchQuery == query else { return }
            defer { self.isLoadingMore = false }

            let revisionSafeRows = newRecordings.compactMap { fetched -> Recording? in
                let candidate = RecordingHistoryRevisionMerger.newest(
                    existing: self.latestCommittedRows[fetched.id],
                    candidate: fetched
                )
                self.latestCommittedRows[fetched.id] = candidate
                return self.matchesCurrentSearch(candidate) ? candidate : nil
            }
            self.recordings = RecordingHistoryRevisionMerger.merge(
                current: self.recordings,
                fetched: revisionSafeRows
            )

            if newRecordings.count < limit {
                self.canLoadMore = false
            } else {
                self.currentPage += 1
            }
        }
    }
    
    func search(query: String) {
        loadGeneration &+= 1
        currentSearchQuery = query
        currentPage = 0
        canLoadMore = true
        isLoadingMore = false
        recordings = []
        loadMore()
    }
    
    func handleRecordingChange(_ change: RecordingChange) {
        let id = change.recording.id
        guard change.revision > latestCommittedRows[id]?.revision ?? -1 else {
            return
        }
        latestCommittedRows[id] = change.recording

        guard matchesCurrentSearch(change.recording) else {
            recordings.removeAll { $0.id == id }
            return
        }
        recordings = RecordingHistoryRevisionMerger.merge(
            current: recordings,
            fetched: [change.recording]
        )
    }

    private func matchesCurrentSearch(_ recording: Recording) -> Bool {
        currentSearchQuery.isEmpty || recording.transcription.range(
            of: currentSearchQuery,
            options: [.caseInsensitive, .diacriticInsensitive]
        ) != nil
    }
    
    func deleteRecording(_ recording: Recording) {
        Task {
            do {
                try await transcriptionQueue.cancelAndDeleteRecording(recording)
                recordings.removeAll { $0.id == recording.id }
            } catch {
                print("Failed to delete recording: \(error)")
            }
        }
    }
    
    func deleteAllRecordings() {
        Task {
            do {
                try await transcriptionQueue.cancelAndDeleteAllRecordings()
                recordings.removeAll()
            } catch {
                print("Failed to delete all recordings: \(error)")
            }
        }
    }

    var isRecording: Bool {
        recordingCoordinator.isRecording
    }
    
    func startRecording() {
        recordingCoordinator.start(origin: .mainWindow)
    }

    func startDecoding() {
        recordingCoordinator.stop()
    }
}

struct ContentView: View {
    @StateObject private var viewModel = ContentViewModel()
    @StateObject private var permissionsManager = PermissionsManager()
    @Environment(\.colorScheme) private var colorScheme
    @State private var isSettingsPresented = false
    @State private var searchText = ""
    @State private var debouncedSearchText = ""
    @State private var showDeleteConfirmation = false
    @State private var searchTask: Task<Void, Never>? = nil
    @State private var regenerationError: RecordingRegenerationError?

    private var currentShortcutDescription: String {
        let modifierKey = ModifierKey(rawValue: AppPreferences.shared.modifierOnlyHotkey) ?? .none
        if modifierKey != .none {
            return modifierKey.shortSymbol
        } else if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecord) {
            return shortcut.description
        }
        return ""
    }
    
    private func performSearch(_ query: String) {
        searchTask?.cancel()
        
        if query.isEmpty {
            debouncedSearchText = ""
            viewModel.search(query: "")
            return
        }
        
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000) // 200ms debounce
            
            guard !Task.isCancelled else { return }
            
            await MainActor.run {
                self.debouncedSearchText = query
                viewModel.search(query: query)
            }
        }
    }

    var body: some View {
        VStack {
            if !permissionsManager.isMicrophonePermissionGranted
                || !permissionsManager.isAccessibilityPermissionGranted
            {
                PermissionsView(permissionsManager: permissionsManager)
            } else {
                VStack(spacing: 0) {
                    // Search bar
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)

                        TextField("Search in transcriptions", text: $searchText)
                            .textFieldStyle(PlainTextFieldStyle())
                            .onChange(of: searchText) { _, newValue in
                                performSearch(newValue)
                            }

                        if !searchText.isEmpty {
                            Button(action: {
                                searchText = ""
                                debouncedSearchText = ""
                                searchTask?.cancel()
                                viewModel.search(query: "")
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                                    .imageScale(.medium)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(ThemePalette.panelSurface(colorScheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20)
                            .stroke(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
                    )
                    .cornerRadius(20)
                    .padding([.horizontal, .top])

                    ScrollView(showsIndicators: false) {
                        if viewModel.recordings.isEmpty {
                            VStack(spacing: 16) {
                                if !debouncedSearchText.isEmpty {
                                    // Show "no results" for search
                                    Image(systemName: "magnifyingglass")
                                        .font(.system(size: 40))
                                        .foregroundColor(.secondary)
                                        .padding(.top, 40)

                                    Text("No results found")
                                        .font(.headline)
                                        .foregroundColor(.secondary)

                                    Text("Try different search terms")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal)
                                } else {
                                    // Show "start recording" tip
                                    Image(systemName: "arrow.down.circle")
                                        .font(.system(size: 40))
                                        .foregroundColor(.secondary)
                                        .padding(.top, 40)

                                    Text("No recordings yet")
                                        .font(.headline)
                                        .foregroundColor(.secondary)

                                    Text("Tap the record button below to get started")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal)

                                    if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecord) {
                                        VStack(spacing: 8) {
                                            Text("Pro Tip:")
                                                .font(.subheadline)
                                                .foregroundColor(.secondary)

                                            HStack(spacing: 4) {
                                                Text("Press")
                                                    .font(.subheadline)
                                                    .foregroundColor(.secondary)
                                                Text(shortcut.description)
                                                    .font(.system(size: 16, weight: .medium))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 3)
                                                    .background(Color.secondary.opacity(0.2))
                                                    .cornerRadius(6)
                                                Text("anywhere")
                                                    .font(.subheadline)
                                                    .foregroundColor(.secondary)
                                            }

                                            Text("to quickly record and paste text")
                                                .font(.subheadline)
                                                .foregroundColor(.secondary)
                                        }
                                        .padding(.top, 16)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            LazyVStack(spacing: 8) {
                                ForEach(viewModel.recordings) { recording in
                                    RecordingRow(
                                        recording: recording,
                                        searchQuery: debouncedSearchText,
                                        onDelete: {
                                            viewModel.deleteRecording(recording)
                                        },
                                        onRegenerate: { settingsPolicy in
                                            Task {
                                                do {
                                                    try await TranscriptionQueue.shared.requeueRecording(
                                                        recording,
                                                        settingsPolicy: settingsPolicy
                                                    )
                                                } catch let error as RecordingRegenerationError {
                                                    regenerationError = error
                                                } catch {
                                                    regenerationError = .preparationFailed(
                                                        recordingID: recording.id
                                                    )
                                                }
                                            }
                                        }
                                    )
                                    .id(recording.id)
                                    .onAppear {
                                        if recording.id == viewModel.recordings.last?.id {
                                            viewModel.loadMore()
                                        }
                                    }
                                }
                                
                                if viewModel.isLoadingMore {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding()
                                }
                            }
                            .padding(.horizontal)
                            .padding(.top, 16)
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: viewModel.recordings.count)
                    .animation(.easeInOut(duration: 0.2), value: debouncedSearchText.isEmpty)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    gradient: Gradient(colors: [
                                        ThemePalette.windowBackground(colorScheme).opacity(1),
                                        ThemePalette.windowBackground(colorScheme).opacity(0)
                                    ]),
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(height: 20)
                    }

                    VStack(spacing: 16) {
                        Button(action: {
                            if viewModel.isRecording {
                                viewModel.startDecoding()
                            } else {
                                viewModel.startRecording()
                            }
                        }) {
                            if viewModel.state == .decoding || viewModel.state == .editing || viewModel.state == .connecting {
                                ProgressView()
                                    .scaleEffect(1.0)
                                    .frame(width: 48, height: 48)
                                    .contentTransition(.symbolEffect(.replace))
                            } else {
                                MainRecordButton(isRecording: viewModel.isRecording)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(
                            (viewModel.transcriptionService.isLoading
                                && viewModel.state != .recording
                                && viewModel.state != .connecting)
                                || viewModel.transcriptionService.isTranscribing
                                || viewModel.transcriptionQueue.isProcessing
                                || viewModel.state == .decoding
                                || viewModel.state == .editing
                        )
                        .padding(.top, 24)
                        .padding(.bottom, 16)
                        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: viewModel.isRecording)
                        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: viewModel.state)

                        // Нижняя панель с подсказкой и кнопками управления
                        HStack(alignment: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                // Подсказка о шорткате
                                HStack(spacing: 6) {
                                    Text(currentShortcutDescription)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Text("to show mini recorder")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.leading, 4)

                                // Подсказка о drag-n-drop
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.doc.fill")
                                        .foregroundColor(.secondary)
                                        .imageScale(.medium)
                                    Text("Drop audio file here to transcribe")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.leading, 4)
                            }

                            Spacer()

                            HStack(spacing: 12) {
                                MicrophonePickerIconView(microphoneService: viewModel.microphoneService)
                                
                                if !viewModel.recordings.isEmpty {
                                    Button(action: {
                                        showDeleteConfirmation = true
                                    }) {
                                        Image(systemName: "trash")
                                            .font(.title3)
                                            .foregroundColor(.secondary)
                                            .frame(width: 32, height: 32)
                                            .background(ThemePalette.panelSurface(colorScheme))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8)
                                                    .stroke(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
                                            )
                                            .cornerRadius(8)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Delete all recordings")
                                    .confirmationDialog(
                                        "Delete All Recordings",
                                        isPresented: $showDeleteConfirmation,
                                        titleVisibility: .visible
                                    ) {
                                        Button("Delete All", role: .destructive) {
                                            viewModel.deleteAllRecordings()
                                        }
                                        Button("Cancel", role: .cancel) {}
                                    } message: {
                                        Text("Are you sure you want to delete all recordings? This action cannot be undone.")
                                    }
                                    .interactiveDismissDisabled()
                                }
                                
                                Button(action: {
                                    isSettingsPresented.toggle()
                                }) {
                                    Image(systemName: "gear")
                                        .font(.title3)
                                        .foregroundColor(.secondary)
                                        .frame(width: 32, height: 32)
                                        .background(ThemePalette.panelSurface(colorScheme))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .stroke(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
                                        )
                                        .cornerRadius(8)
                                }
                                .buttonStyle(.plain)
                                .help("Settings")
                            }
                        }
                    }
                    .padding()
                }
            }
        }
        .frame(minWidth: 400, idealWidth: 400)
        .background(ThemePalette.windowBackground(colorScheme))
        .onAppear {
            viewModel.loadInitialData()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingDidChangeNotification)) { notification in
            guard let change = notification.object as? RecordingChange else { return }
            viewModel.handleRecordingChange(change)
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            viewModel.loadInitialData()
        }
        .overlay {
            let isPermissionsGranted = permissionsManager.isMicrophonePermissionGranted
                && permissionsManager.isAccessibilityPermissionGranted

            if viewModel.transcriptionService.isLoading
                && isPermissionsGranted
                && viewModel.state != .recording
                && viewModel.state != .connecting {
                ZStack {
                    Color.black.opacity(0.3)
                    VStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.5)
                        Text("Preparing transcription model...")
                            .foregroundColor(.white)
                            .font(.headline)
                    }
                }
                .ignoresSafeArea()
            }
        }
        .fileDropHandler()
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView()
        }
        .alert(
            "Couldn’t regenerate recording",
            isPresented: Binding(
                get: { regenerationError != nil },
                set: { isPresented in
                    if !isPresented { regenerationError = nil }
                }
            )
        ) {
            Button("OK") { regenerationError = nil }
        } message: {
            Text(regenerationError?.errorDescription ?? "Regeneration failed.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { _ in
            isSettingsPresented = true
        }
        .onChange(of: viewModel.shouldClearSearch) { _, shouldClear in
            if shouldClear {
                searchText = ""
                debouncedSearchText = ""
                searchTask?.cancel()
                viewModel.shouldClearSearch = false
            }
        }
    }
}

struct PermissionsView: View {
    @ObservedObject var permissionsManager: PermissionsManager

    var body: some View {
        VStack(spacing: 20) {
            Text("Required Permissions")
                .font(.title)
                .padding()

            PermissionRow(
                isGranted: permissionsManager.isMicrophonePermissionGranted,
                title: "Microphone Access",
                description: "Required for audio recording",
                action: {
                    permissionsManager.requestMicrophonePermissionOrOpenSystemPreferences()
                }
            )

            PermissionRow(
                isGranted: permissionsManager.isAccessibilityPermissionGranted,
                title: "Accessibility Access",
                description: "Required for global keyboard shortcuts",
                action: { permissionsManager.openSystemPreferences(for: .accessibility) }
            )

            Spacer()
        }
        .padding()
    }
}

struct PermissionRow: View {
    let isGranted: Bool
    let title: String
    let description: String
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: isGranted ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(isGranted ? .green : .red)

                Text(title)
                    .font(.headline)

                Spacer()

                if !isGranted {
                    Button("Grant Access") {
                        action()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Text(description)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding()
        .background(ThemePalette.panelSurface(colorScheme))
        .cornerRadius(10)
    }
}

struct RecordingRow: View {
    let recording: Recording
    let searchQuery: String
    let onDelete: () -> Void
    let onRegenerate: (RegenerationSettingsPolicy) -> Void
    @StateObject private var audioRecorder = AudioRecorder.shared
    @State private var showTranscription = false
    @State private var isHovered = false
    @State private var showSemanticDiagnostics = false
    @Environment(\.colorScheme) private var colorScheme

    private var isPlaying: Bool {
        audioRecorder.isPlaying && audioRecorder.currentlyPlayingURL == recording.url
    }
    
    private var isPending: Bool {
        recording.status == .pending || recording.status == .converting || recording.status == .transcribing
    }
    
    private var isRegenerating: Bool {
        recording.isRegeneration && isPending
    }
    
    private var statusText: String {
        switch recording.status {
        case .pending:
            return "In queue..."
        case .converting:
            return "Converting..."
        case .transcribing:
            return "Transcribing..."
        case .completed:
            return ""
        case .failed:
            return "Failed"
        case .canceled:
            return "Canceled"
        }
    }
    
    private var displayText: String {
        if recording.transcription.isEmpty || recording.transcription == "Starting transcription..." || recording.transcription == "In queue..." {
            return ""
        }
        return recording.transcription
    }

    private var semanticDiagnostics: SemanticEditingDiagnostics? {
        SemanticEditingHistoryPresentation.diagnostics(
            from: recording.semanticDiagnostics
        )
    }

    private var semanticDiagnosticsDecodeFailed: Bool {
        recording.semanticDiagnostics != nil && semanticDiagnostics == nil
    }

    private var semanticBadgePresentation: SemanticEditingBadgePresentation? {
        SemanticEditingHistoryPresentation.badge(
            outcome: recording.semanticEditingOutcome,
            diagnosticsDecodeFailed: semanticDiagnosticsDecodeFailed
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isPending && !isRegenerating {
                VStack(alignment: .leading, spacing: 4) {
                    if let sourceFileName = recording.sourceFileName {
                        Text(sourceFileName)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    
                    HStack(spacing: 6) {
                        if recording.status == .pending {
                            Image(systemName: "clock")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                           
                            ZStack {
                                Circle()
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 2)
                                
                                Circle()
                                    .trim(from: 0, to: CGFloat(recording.progress))
                                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(.linear(duration: 0.1), value: recording.progress)
                            }
                            .frame(width: 16, height: 16)

                            Text("\(Int(recording.progress * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                                .contentTransition(.numericText())
                                .animation(.linear(duration: 0.1), value: recording.progress)
                        }
                        
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Spacer()
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
            
            if recording.status == .failed {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(.red)
                        Text("Transcription failed")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    
                    if !recording.transcription.isEmpty {
                        Text(recording.transcription)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, isPending && !isRegenerating ? 4 : 8)
            } else if recording.status == .canceled {
                HStack(spacing: 6) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Transcription canceled — audio saved")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            } else if !displayText.isEmpty {
                ZStack(alignment: .topLeading) {
                    TranscriptionView(
                        transcribedText: displayText,
                        searchQuery: searchQuery,
                        isExpanded: $showTranscription
                    )
                    
                    if isRegenerating {
                        ShimmerOverlay()
                            .transition(.opacity.animation(.easeInOut(duration: 0.3)))
                    }
                }
                .padding(.horizontal, 4)
                .padding(.top, isPending && !isRegenerating ? 4 : 8)
            } else if !isPending {
                Text("No speech detected")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }

            Divider()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(recording.timestamp, style: .date)
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    HStack(spacing: 4) {
                        Text(recording.timestamp, style: .time)
                        Text("·")
                        Text(TextUtil.formatDuration(recording.duration))
                        Text("·")
                        Text("^[\(TextUtil.wordCount(recording.transcription)) word](inflect: true)")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
                
                if isRegenerating {
                    Spacer()
                        .frame(width: 2)
                    HStack(spacing: 6) {
                        if recording.status == .pending {
                            Image(systemName: "clock")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            ZStack {
                                Circle()
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 2)
                                
                                Circle()
                                    .trim(from: 0, to: CGFloat(recording.progress))
                                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(.linear(duration: 0.1), value: recording.progress)
                            }
                            .frame(width: 16, height: 16)

                            Text("\(Int(recording.progress * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                                .contentTransition(.numericText())
                                .animation(.linear(duration: 0.1), value: recording.progress)
                        }
                        
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .transition(.opacity)
                
                }

                if let semanticBadgePresentation {
                    Button {
                        showSemanticDiagnostics.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: semanticBadgePresentation.isWarning
                                ? "exclamationmark.shield"
                                : "checkmark.shield")
                            Text(semanticBadgePresentation.label)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Show local semantic-editing comparison")
                    .popover(isPresented: $showSemanticDiagnostics) {
                        SemanticEditingHistoryComparison(
                            recording: recording,
                            diagnostics: semanticDiagnostics
                        )
                    }
                }

                Spacer()

                HStack(spacing: 16) {
                    if !isPending && recording.status != .failed && (isHovered || isPlaying) {
                        Button(action: {
                            if isPlaying {
                                audioRecorder.stopPlaying()
                            } else {
                                audioRecorder.playRecording(url: recording.url)
                            }
                        }) {
                            Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                                .font(.system(size: 20))
                                .foregroundColor(isPlaying ? .red : ThemePalette.iconAccent(colorScheme))
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .buttonStyle(.plain)
                        .transition(.opacity)

                        Button(action: {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                recording.transcription, forType: .string
                            )
                        }) {
                            Image(systemName: "doc.on.doc.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Copy entire text")
                        .transition(.opacity)
                    }

                    if (recording.status == .completed
                        || recording.status == .failed
                        || recording.status == .canceled) && isHovered {
                        Button(action: {
                            onRegenerate(
                                recording.originalSettingsSnapshot == nil ? .current : .original
                            )
                        }) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 18))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Regenerate transcription")
                        .contextMenu {
                            Button("Regenerate with Original Settings") {
                                onRegenerate(.original)
                            }
                            .disabled(recording.originalSettingsSnapshot == nil)

                            Button("Regenerate with Current Settings") {
                                onRegenerate(.current)
                            }
                        }
                        .transition(.opacity)
                    }

                    if isHovered || isPlaying || (isPending && !isRegenerating) || recording.status == .failed {
                        Button(action: {
                            if isPlaying {
                                audioRecorder.stopPlaying()
                            }
                            onDelete()
                        }) {
                            Image(systemName: "trash.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: isHovered)
                .animation(.easeInOut(duration: 0.2), value: isPlaying)
                .animation(.easeInOut(duration: 0.2), value: isRegenerating)
            }
            .animation(.easeInOut(duration: 0.2), value: isRegenerating)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .background(ThemePalette.cardBackground(colorScheme))
        }
        .background(ThemePalette.cardBackground(colorScheme))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(ThemePalette.cardBorder(colorScheme), lineWidth: 1)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .padding(.vertical, 4)
    }
}

private struct SemanticEditingHistoryComparison: View {
    let recording: Recording
    let diagnostics: SemanticEditingDiagnostics?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Semantic editing")
                    .font(.headline)
                Text([
                    recording.semanticPipelineVersion,
                    recording.semanticEditingMode,
                    recording.semanticEditingOutcome
                ].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundColor(.secondary)

                runIdentitySection

                comparisonSection("Engine source", recording.semanticRequestSnapshot
                    ?? recording.engineTranscription)
                comparisonSection("Mandatory baseline", recording.deterministicTranscription)

                if let diagnostics {
                    let rejectionLines = SemanticEditingHistoryPresentation
                        .rejectionLines(diagnostics: diagnostics)
                    operationSection(
                        "Mandatory operations",
                        diagnostics.appliedOperationRecords.filter {
                            $0.disposition == "mandatory" && $0.activation != "withParent"
                        }.map(\.operationID)
                    )
                    operationSection(
                        "Model-selected operations",
                        diagnostics.selectedSemanticOperationIDs
                    )
                    operationSection(
                        "Verified ASR operations",
                        diagnostics.selectedASROperationIDs
                    )
                    operationSection(
                        "Derived operations",
                        diagnostics.appliedOperationRecords.filter {
                            $0.activation == "withParent"
                        }.map(\.operationID)
                    )
                    operationSection(
                        "Rejected proposals",
                        rejectionLines
                    )
                    Text("Applied \(diagnostics.appliedCount) · Rejected \(rejectionLines.count) · Retried \(diagnostics.retryCount) · \(diagnostics.elapsedMilliseconds) ms")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                comparisonSection("Final", recording.transcription)
            }
            .padding(16)
        }
        .frame(width: 520, height: 440)
    }

    @ViewBuilder
    private var runIdentitySection: some View {
        let appIdentity = [
            recording.runAppIdentifier,
            recording.runAppVersion.map { "version \($0)" },
            recording.runAppBuild.map { "build \($0)" }
        ].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 3) {
            Text("Run identity")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            if !appIdentity.isEmpty {
                Text("App: \(appIdentity)")
            }
            if let os = recording.runOperatingSystemVersion, !os.isEmpty {
                Text("OS: \(os)")
            }
            if let engine = recording.semanticEngineIdentifier, !engine.isEmpty {
                Text("Editor: \(engine)")
            }
            if let model = recording.semanticModelIdentifier, !model.isEmpty {
                Text("Model build: \(model)")
            } else if recording.semanticEngineIdentifier == "Apple Foundation Models" {
                Text("Model build: unavailable")
            }
        }
        .font(.caption2)
        .foregroundColor(.secondary)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func comparisonSection(_ title: String, _ text: String?) -> some View {
        if let text, !text.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Text(text)
                    .font(.callout)
                    .textSelection(.enabled)
            }
        }
    }

    private func operationSection(_ title: String, _ operationIDs: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            Text(operationIDs.isEmpty ? "None" : operationIDs.joined(separator: "\n"))
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
    }
}

struct ShimmerOverlay: View {
    @State private var phase: CGFloat = 0
    
    var body: some View {
        GeometryReader { geometry in
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(
                            LinearGradient(
                                gradient: Gradient(colors: [
                                    Color.clear,
                                    Color.white.opacity(0.4),
                                    Color.clear
                                ]),
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .offset(x: -geometry.size.width + (phase * geometry.size.width * 2))
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .onAppear {
            withAnimation(
                .linear(duration: 1.2)
                .repeatForever(autoreverses: false)
            ) {
                phase = 1
            }
        }
    }
}

struct TranscriptionView: View {
    let transcribedText: String
    let searchQuery: String
    @Binding var isExpanded: Bool
    @Environment(\.colorScheme) private var colorScheme
    
    @State private var highlightedAttributedString: AttributedString?
    @State private var computeTask: Task<Void, Never>?
    
    private var hasMoreLines: Bool {
        !transcribedText.isEmpty && transcribedText.count > 150
    }
    
    private var highlightedText: Text {
        guard !searchQuery.isEmpty else {
            return Text(transcribedText)
        }
        if let attributed = highlightedAttributedString {
            return Text(attributed)
        }
        return Text(transcribedText)
    }
    
    private func computeHighlighting() {
        computeTask?.cancel()
        
        guard !searchQuery.isEmpty else {
            highlightedAttributedString = nil
            return
        }
        
        let text = transcribedText
        let query = searchQuery
        
        computeTask = Task.detached(priority: .userInitiated) {
            var attributedString = AttributedString(text)
            let searchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            
            var searchStartIndex = text.startIndex
            while let range = text.range(of: query, options: searchOptions, range: searchStartIndex..<text.endIndex) {
                guard !Task.isCancelled else { return }
                if let attributedRange = Range(range, in: attributedString) {
                    attributedString[attributedRange].backgroundColor = .yellow
                    attributedString[attributedRange].foregroundColor = .black
                }
                searchStartIndex = range.upperBound
            }
            
            guard !Task.isCancelled else { return }
            
            await MainActor.run {
                self.highlightedAttributedString = attributedString
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if isExpanded {
                    ScrollView {
                        highlightedText
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 200)
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        TapGesture()
                            .onEnded {
                                if hasMoreLines {
                                    isExpanded.toggle()
                                }
                            }
                    )
                } else {
                    if hasMoreLines {
                        Button(action: { isExpanded.toggle() }) {
                            highlightedText
                                .font(.body)
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .foregroundColor(.primary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        highlightedText
                            .font(.body)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(8)

            if hasMoreLines {
                Button(action: { isExpanded.toggle() }) {
                    HStack(spacing: 4) {
                        Text(isExpanded ? "Show less" : "Show more")
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    }
                    .foregroundColor(ThemePalette.linkText(colorScheme))
                    .font(.footnote)
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
        .onAppear {
            computeHighlighting()
        }
        .onChange(of: searchQuery) { _, _ in
            computeHighlighting()
        }
        .onChange(of: transcribedText) { _, _ in
            computeHighlighting()
        }
        .onDisappear {
            computeTask?.cancel()
        }
    }
}

struct MicrophonePickerIconView: View {
    @ObservedObject var microphoneService: MicrophoneService
    @State private var showMenu = false
    @Environment(\.colorScheme) private var colorScheme
    
    private var builtInMicrophones: [MicrophoneService.AudioDevice] {
        microphoneService.availableMicrophones.filter { $0.isBuiltIn }
    }
    
    private var externalMicrophones: [MicrophoneService.AudioDevice] {
        microphoneService.availableMicrophones.filter { !$0.isBuiltIn }
    }
    
    var body: some View {
        Button(action: {
            showMenu.toggle()
        }) {
            Image(systemName: microphoneService.availableMicrophones.isEmpty ? "mic.slash" : "mic.fill")
                .font(.title3)
                .foregroundColor(.secondary)
                .frame(width: 32, height: 32)
                .background(ThemePalette.panelSurface(colorScheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
                )
                .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .help(microphoneService.currentMicrophone?.displayName ?? "Select microphone")
        .popover(isPresented: $showMenu, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 0) {
                if microphoneService.availableMicrophones.isEmpty {
                    Text("No microphones available")
                        .foregroundColor(.secondary)
                        .padding()
                } else {
                    ForEach(builtInMicrophones) { microphone in
                        Button(action: {
                            microphoneService.selectMicrophone(microphone)
                            showMenu = false
                        }) {
                            HStack {
                                Text(microphone.displayName)
                                Spacer()
                                if let current = microphoneService.currentMicrophone,
                                   current.id == microphone.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    
                    if !builtInMicrophones.isEmpty && !externalMicrophones.isEmpty {
                        Divider()
                            .padding(.vertical, 4)
                    }
                    
                    ForEach(externalMicrophones) { microphone in
                        Button(action: {
                            microphoneService.selectMicrophone(microphone)
                            showMenu = false
                        }) {
                            HStack {
                                Text(microphone.displayName)
                                Spacer()
                                if let current = microphoneService.currentMicrophone,
                                   current.id == microphone.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(minWidth: 200)
            .padding(.vertical, 8)
        }
    }
}

struct MainRecordButton: View {
    let isRecording: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var buttonColor: Color {
        ThemePalette.recordButtonBase(colorScheme)
    }

    var body: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        isRecording ? Color.red.opacity(0.8) : buttonColor.opacity(0.8),
                        isRecording ? Color.red : buttonColor.opacity(0.9)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: 48, height: 48)
            .shadow(
                color: isRecording ? .red.opacity(0.5) : buttonColor.opacity(0.3),
                radius: 12,
                x: 0,
                y: 0
            )
            .overlay {
                Circle()
                    .stroke(
                        LinearGradient(
                            colors: [
                                isRecording ? .red.opacity(0.6) : buttonColor.opacity(0.6),
                                isRecording ? .red.opacity(0.3) : buttonColor.opacity(0.3)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            }
            .scaleEffect(isRecording ? 0.9 : 1.0)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: isRecording)
    }
}

enum ThemePalette {
    static func windowBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(NSColor.underPageBackgroundColor)
            : .white
    }

    static func panelSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.gray.opacity(0.1)
            : Color(red: 0.95, green: 0.96, blue: 0.98)
    }

    static func panelBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.gray.opacity(0.2)
            : Color(red: 0.86, green: 0.88, blue: 0.92)
    }

    static func cardBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(NSColor.controlBackgroundColor)
            : Color.white
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(NSColor.separatorColor)
            : Color(red: 0.86, green: 0.88, blue: 0.92)
    }

    static func recordButtonBase(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? .white
            : Color(red: 0.35, green: 0.60, blue: 0.92)
    }

    static func iconAccent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .accentColor : .primary
    }

    static func linkText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .blue : .primary
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
