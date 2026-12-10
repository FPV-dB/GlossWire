import Foundation
import SwiftUI

/// Drives live attack detection: starts the PF log reader, feeds the detector, and
/// hands new detections to the dashboard (which blocks them on request or automatically).
@MainActor
public final class AttackDetectionViewModel: ObservableObject {
    @Published public private(set) var isRunning = false
    @Published public private(set) var isStarting = false
    @Published public private(set) var detections: [AttackDetection] = []
    @Published public private(set) var recentAttempts: [InboundAttempt] = []
    @Published public private(set) var attemptsLastMinute = 0
    @Published public private(set) var totalAttempts = 0
    @Published public private(set) var listeningPortCount: Int?
    @Published public private(set) var statusMessage = "Not running"
    @Published public var errorMessage: String?
    @Published public var thresholds = AttackDetectionThresholds() {
        didSet { detector.thresholds = thresholds }
    }

    /// Called with detections that are new or that got worse. Set by the dashboard view model.
    public var onDetections: (@MainActor ([AttackDetection]) -> Void)?

    private let service: PFLogMonitorService
    private var detector = AttackDetector()
    private var portState = LocalPortState()
    private var pollTask: Task<Void, Never>?
    private var lastPortRefresh = Date.distantPast
    private var minuteTimestamps: [Date] = []
    private var dismissed = Set<String>()

    public init(service: PFLogMonitorService = PFLogMonitorService()) {
        self.service = service
        Task { await resumeIfAlreadyRunning() }
    }

    /// Picks a reader back up if one from an earlier launch is still running.
    private func resumeIfAlreadyRunning() async {
        if await service.runningPID() != nil {
            isRunning = true
            statusMessage = "Reading PF log"
            startPolling()
        }
    }

    public func start() async {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        statusMessage = "Starting PF log reader (administrator permission needed)…"
        defer { isStarting = false }
        do {
            let pid = try await service.start()
            isRunning = true
            statusMessage = "Reading PF log (tcpdump pid \(pid))"
            errorMessage = nil
            startPolling()
        } catch {
            isRunning = false
            statusMessage = "Not running"
            errorMessage = error.localizedDescription
        }
    }

    public func stop() async {
        pollTask?.cancel()
        pollTask = nil
        await service.stop()
        isRunning = false
        statusMessage = "Stopped"
    }

    public func dismiss(_ detection: AttackDetection) {
        dismissed.insert(detection.id)
        detections.removeAll { $0.id == detection.id }
    }

    public func clearAll() {
        detector.clear()
        dismissed.removeAll()
        detections = []
        recentAttempts = []
    }

    /// Forgets a source after it is blocked, so it can re-trigger if PF still sees it.
    public func forget(source: String) {
        detector.clear(source: source)
        detections.removeAll { $0.source == source }
    }

    /// For tests and the "simulate" path: push attempts through the detector directly.
    public func ingest(_ attempts: [InboundAttempt], now: Date = Date()) {
        guard !attempts.isEmpty else { return }
        totalAttempts += attempts.count
        recentAttempts = Array((attempts.reversed() + recentAttempts).prefix(200))
        minuteTimestamps.append(contentsOf: attempts.map(\.timestamp))
        let cutoff = now.addingTimeInterval(-60)
        minuteTimestamps.removeAll { $0 < cutoff }
        attemptsLastMinute = minuteTimestamps.count

        let changed = detector.ingest(attempts, ports: portState, now: now)
        // Re-surfacing a dismissed detection is only worth it when it escalates.
        let surfaced = changed.filter { !dismissed.contains($0.id) || $0.severity >= .high }
        for detection in surfaced { dismissed.remove(detection.id) }
        detections = detector.detections.values
            .filter { !dismissed.contains($0.id) }
            .sorted { ($0.severity, $0.lastSeen) > ($1.severity, $1.lastSeen) }
        if !surfaced.isEmpty { onDetections?(surfaced) }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func pollOnce() async {
        if Date().timeIntervalSince(lastPortRefresh) > 15 {
            lastPortRefresh = Date()
            portState = await service.localPortState()
            listeningPortCount = portState.isKnown ? portState.tcpListening.count + portState.udpBound.count : nil
        }
        let attempts = await service.readNewAttempts()
        ingest(attempts)
        if attempts.isEmpty, Int(Date().timeIntervalSince1970) % 10 == 0, await service.runningPID() == nil {
            isRunning = false
            pollTask?.cancel()
            let lines = await service.recentNonPacketLines()
            statusMessage = "PF log reader stopped"
            if !lines.isEmpty { errorMessage = lines.joined(separator: "\n") }
        }
    }
}
