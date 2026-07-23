import Cocoa
import Combine
import SwiftUI

@MainActor
protocol IndicatorViewDelegate: AnyObject {
    
    func didFinishDecoding()
}

@MainActor
class IndicatorViewModel: ObservableObject {
    @Published var state: RecordingState = .idle
    @Published var isBlinking = false
    @Published var isVisible = false
    @Published var partialTranscript = ""
    @Published var recordingDuration: TimeInterval = 0
    @Published var terminalMessage: String?
    @Published var semanticEditingMode: SemanticEditingMode?
    
    var delegate: IndicatorViewDelegate?
    private var hideTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private let coordinator: RecordingCoordinator
    private var observedTerminalEventID: UUID?
    private var copiedBecauseTargetChanged = false

    convenience init() {
        self.init(coordinator: .shared)
    }

    init(coordinator: RecordingCoordinator) {
        self.coordinator = coordinator
        self.state = coordinator.state
        self.isBlinking = coordinator.isBlinking
        self.partialTranscript = coordinator.partialTranscript
        self.recordingDuration = coordinator.recordingDuration
        self.semanticEditingMode = coordinator.activeSemanticEditingMode
        self.observedTerminalEventID = coordinator.terminalEvent?.id

        coordinator.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.state = state
            }
            .store(in: &cancellables)

        coordinator.$isBlinking
            .receive(on: RunLoop.main)
            .sink { [weak self] isBlinking in
                self?.isBlinking = isBlinking
            }
            .store(in: &cancellables)

        coordinator.$terminalEvent
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] event in
                guard let self, event.id != self.observedTerminalEventID else { return }
                self.observedTerminalEventID = event.id
                switch event.kind {
                case .completed(let editingResult):
                    if self.copiedBecauseTargetChanged {
                        self.copiedBecauseTargetChanged = false
                        self.terminalMessage = "Transcript copied — original app is no longer focused"
                        self.scheduleHide(after: 2.2)
                        return
                    }
                    switch editingResult {
                    case .none:
                        self.scheduleHide(after: 0.15)
                    case .partiallyRestored(let count):
                        let noun = count == 1 ? "change" : "changes"
                        self.terminalMessage = "Editing applied — \(count) unsafe \(noun) restored"
                        self.scheduleHide(after: 1.6)
                    case .fullyRestored(let count):
                        let noun = count == 1 ? "change" : "changes"
                        self.terminalMessage = "Editing unchanged — all \(count) suggested \(noun) restored"
                        self.scheduleHide(after: 1.8)
                    case .skipped(let reason):
                        self.terminalMessage = "Editing skipped — \(reason)"
                        self.scheduleHide(after: 1.4)
                    }
                case .noSpeech:
                    self.terminalMessage = "No speech detected"
                    self.scheduleHide(after: 1.2)
                case .failed:
                    self.terminalMessage = "Transcription failed — audio saved"
                    self.scheduleHide(after: 1.5)
                case .cancelled:
                    self.scheduleHide(after: 0)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(
            for: TranscriptDeliveryService.targetChangedNotification
        )
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.copiedBecauseTargetChanged = true
            }
            .store(in: &cancellables)

        coordinator.$activeSemanticEditingMode
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                self?.semanticEditingMode = mode
            }
            .store(in: &cancellables)

        coordinator.$partialTranscript
            .receive(on: RunLoop.main)
            .sink { [weak self] partial in
                self?.partialTranscript = partial
            }
            .store(in: &cancellables)

        coordinator.$recordingDuration
            .receive(on: RunLoop.main)
            .sink { [weak self] duration in
                self?.recordingDuration = duration
            }
            .store(in: &cancellables)
    }
    
    var isTranscriptionBusy: Bool {
        coordinator.isTranscriptionBusy
    }
    
    func showBusyMessage() {
        state = .busy
        
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.delegate?.didFinishDecoding()
            }
        }
    }
    
    func startRecording(
        semanticEditingOverride: SemanticEditingSessionOverride? = nil
    ) {
        terminalMessage = nil
        copiedBecauseTargetChanged = false
        if !coordinator.start(
            origin: .shortcut,
            semanticEditingOverride: semanticEditingOverride
        ) {
            showBusyMessage()
        }
    }
    
    func startDecoding() {
        coordinator.stop()
    }
    
    func insertText(_ text: String) {
        TranscriptDeliveryService().deliver(text)
    }
    
    static func applyPostProcessing(_ text: String) -> String {
        TranscriptDeliveryService.applyPostProcessing(text)
    }

    func cleanup() {
        hideTimer?.invalidate()
        hideTimer = nil
        cancellables.removeAll()
    }

    func cancelRecording() {
        hideTimer?.invalidate()
        hideTimer = nil
        coordinator.cancel()
    }

    private func scheduleHide(after delay: TimeInterval) {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.delegate?.didFinishDecoding()
            }
        }
    }

    @MainActor
    func hideWithAnimation() async {
        await withCheckedContinuation { continuation in
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                self.isVisible = false
            } completion: {
                continuation.resume()
            }
        }
    }
}

struct RecordingIndicator: View {
    let isBlinking: Bool
    
    var body: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        Color.red.opacity(0.8),
                        Color.red
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: 8, height: 8)
            .shadow(color: .red.opacity(0.5), radius: 4)
            .opacity(isBlinking ? 0.3 : 1.0)
            .animation(.easeInOut(duration: 0.4), value: isBlinking)
    }
}

struct IndicatorWindow: View {
    @ObservedObject var viewModel: IndicatorViewModel
    @Environment(\.colorScheme) private var colorScheme
    
    private var backgroundColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.24)
            : Color.white.opacity(0.24)
    }
    
    var body: some View {

        let rect = RoundedRectangle(cornerRadius: 24)
        
        VStack(spacing: 12) {
            switch viewModel.state {
            case .connecting:
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 24)
                    
                    Text("Connecting...")
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                
            case .recording:
                HStack(spacing: 8) {
                    RecordingIndicator(isBlinking: viewModel.isBlinking)
                        .frame(width: 24)
                    
                    if viewModel.partialTranscript.isEmpty {
                        Text("Recording...")
                            .font(.system(size: 13, weight: .semibold))
                    } else {
                        Text("Live preview")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(Capsule())

                        Text(viewModel.partialTranscript)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }

                    if let mode = viewModel.semanticEditingMode {
                        profileBadge(mode)
                    }

                    Spacer(minLength: 8)

                    Text(Self.durationText(viewModel.recordingDuration))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                
            case .decoding:
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 24)
                    
                    Text("Transcribing...")
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity, alignment: .leading)

            case .editing:
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 24)

                    Text("Editing...")
                        .font(.system(size: 13, weight: .semibold))

                    if let mode = viewModel.semanticEditingMode {
                        profileBadge(mode)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                
            case .busy:
                HStack(spacing: 8) {
                    Image(systemName: "hourglass")
                        .foregroundColor(.orange)
                        .frame(width: 24)
                    
                    Text("Processing...")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.orange)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                
            case .idle:
                if let terminalMessage = viewModel.terminalMessage {
                    Text(terminalMessage)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    EmptyView()
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 36)
        .background {
            rect
                .fill(backgroundColor)
                .background {
                    rect
                        .fill(Material.thinMaterial)
                }
                .shadow(color: .black.opacity(0.15), radius: 10, x: 0, y: 4)
        }
        .clipShape(rect)
        .frame(width: 420)
        .scaleEffect(viewModel.isVisible ? 1 : 0.5)
        .offset(y: viewModel.isVisible ? 0 : 20)
        .opacity(viewModel.isVisible ? 1 : 0)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: viewModel.isVisible)
        .onAppear {
            viewModel.isVisible = true
        }
    }

    private static func durationText(_ duration: TimeInterval) -> String {
        let totalSeconds = max(0, Int(duration))
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    private func profileBadge(_ mode: SemanticEditingMode) -> some View {
        Text(mode.shortDisplayName)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.12))
            .clipShape(Capsule())
    }
}

struct IndicatorWindowPreview: View {
    @StateObject private var recordingVM = {
        let vm = IndicatorViewModel()
//        vm.startRecording()
        return vm
    }()
    
    @StateObject private var decodingVM = {
        let vm = IndicatorViewModel()
        vm.startDecoding()
        return vm
    }()
    
    var body: some View {
        VStack(spacing: 20) {
            IndicatorWindow(viewModel: recordingVM)
            IndicatorWindow(viewModel: decodingVM)
        }
        .padding()
        .frame(height: 200)
        .background(Color(.windowBackgroundColor))
    }
}

#Preview {
    IndicatorWindowPreview()
}
