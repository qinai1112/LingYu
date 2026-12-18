//
//  NotchInteractionCoordinator.swift
//  boringNotch
//
//  LingYu 5.2.0: Unified hover-intent recognition, 200ms leave tolerance,
//  nested interaction lock tokens, IME/Esc arbitration, and scroll retention.
//

import AppKit
import Combine
import Foundation

enum NotchInteractionLock: String, Hashable, CaseIterable {
    case musicSliderDrag
    case volumeDrag
    case fileDrag
    case textEditing
    case imeComposition
    case textSelection
    case scrolling
    case contextMenu
    case popover
    case manualPin
    case homeWidgetEdit
}

enum NotchHoverIntentDecision: Equatable {
    case readyToOpen
    case deferForStability(delayMs: Int)
}

@MainActor
final class NotchInteractionCoordinator: ObservableObject {
    static let shared = NotchInteractionCoordinator()

    /// Unified auto-close grace period (replaces previous inconsistent 120/140/150/180ms timers).
    static let unifiedLeaveToleranceMs: Int = 200

    @Published private(set) var activeLocks: Set<NotchInteractionLock> = []
    @Published var isManualPinned: Bool = false
    @Published var isHomeEditMode: Bool = false
    @Published var floatingHintText: String? = nil
    private var floatingHintTask: Task<Void, Never>?
    private var lockCounts: [NotchInteractionLock: Int] = [:]

    /// Incremented every time the notch transitions to `.open` so stale timers can never close a new session.
    private(set) var openSessionGeneration: UInt64 = 0

    /// Fired when the last active interaction lock releases.
    var onAllLocksReleased: (() -> Void)?

    // MARK: - Candidate Hover Motion Sampler (Active ONLY during collapsed hover candidate window)

    private struct PointerSample {
        let time: TimeInterval // systemUptime
        let point: NSPoint
    }

    private var candidateSamples: [PointerSample] = []
    nonisolated(unsafe) private var candidateGlobalMonitor: Any?
    nonisolated(unsafe) private var candidateLocalMonitor: Any?
    private var scrollReleaseTask: Task<Void, Never>?

    // MARK: - Scroll Position Memory (Page -> Last Focused / Interacted Item ID)

    private var rememberedItemIdByPage: [String: String] = [:]

    private init() {}

    deinit {
        if let m = candidateGlobalMonitor { NSEvent.removeMonitor(m) }
        if let m = candidateLocalMonitor { NSEvent.removeMonitor(m) }
    }

    // MARK: - Session Lifecycle

    func markNotchOpened() {
        openSessionGeneration &+= 1
        stopHoverCandidateSampling()
    }

    weak var undoPanel: NSWindow?

    func requestUndoFocus(_ window: NSWindow?) {
        guard let window, window is BoringNotchWindow || window is BoringNotchSkyLightWindow,
              window.isVisible, !(window.firstResponder is NSText) else { return }
        undoPanel = window
        window.makeKey()
    }

    func markNotchClosed() {
        if let panel = undoPanel {
            undoPanel = nil
            if panel.isKeyWindow && !panel.canBecomeKey { panel.resignKey() }
        }
        stopHoverCandidateSampling()
        scrollReleaseTask?.cancel()
        scrollReleaseTask = nil
        // Release transient open-only locks on explicit close
        let transient: [NotchInteractionLock] = [
            .musicSliderDrag, .volumeDrag, .textSelection, .scrolling, .contextMenu, .manualPin, .homeWidgetEdit
        ]
        for lock in transient {
            lockCounts.removeValue(forKey: lock)
        }
        if isManualPinned { isManualPinned = false }
        if isHomeEditMode { isHomeEditMode = false }
        dismissFloatingHint()
        rebuildActiveLocks(notifyIfEmpty: false)
    }

    func toggleManualPin() {
        setManualPinned(!isManualPinned)
    }

    func setManualPinned(_ pinned: Bool) {
        guard isManualPinned != pinned else { return }
        isManualPinned = pinned
        setLock(.manualPin, active: pinned)
        if pinned {
            showFloatingHint("已固定当前展开姿态 · 按 Esc 可随时解除", duration: 3.0)
        } else {
            showFloatingHint("已解除固定 · 鼠标移出后自动收起", duration: 1.8)
        }
    }

    func setHomeEditMode(_ editing: Bool) {
        guard isHomeEditMode != editing else { return }
        isHomeEditMode = editing
        setLock(.homeWidgetEdit, active: editing)
        if editing {
            showFloatingHint("岛内编辑模式 · 点卡片下方 ‹ › 换序或 − 移除，按 Esc 完成", duration: 3.2)
        } else {
            dismissFloatingHint()
        }
    }

    func showFloatingHint(_ text: String, duration: TimeInterval = 3.0) {
        floatingHintTask?.cancel()
        floatingHintText = text
        floatingHintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.floatingHintText = nil
        }
    }

    func dismissFloatingHint() {
        floatingHintTask?.cancel()
        floatingHintTask = nil
        if floatingHintText != nil {
            floatingHintText = nil
        }
    }

    // MARK: - Nested Interaction Locks

    var hasAnyLock: Bool {
        !activeLocks.isEmpty || hasActiveImeComposition()
    }

    func acquireLock(_ lock: NotchInteractionLock) {
        let next = (lockCounts[lock] ?? 0) + 1
        lockCounts[lock] = next
        rebuildActiveLocks(notifyIfEmpty: false)
    }

    func releaseLock(_ lock: NotchInteractionLock) {
        guard let current = lockCounts[lock], current > 0 else { return }
        if current <= 1 {
            lockCounts.removeValue(forKey: lock)
        } else {
            lockCounts[lock] = current - 1
        }
        rebuildActiveLocks(notifyIfEmpty: true)
    }

    func setLock(_ lock: NotchInteractionLock, active: Bool) {
        if active {
            if (lockCounts[lock] ?? 0) == 0 {
                lockCounts[lock] = 1
                rebuildActiveLocks(notifyIfEmpty: false)
            }
        } else if lockCounts[lock] != nil {
            lockCounts.removeValue(forKey: lock)
            rebuildActiveLocks(notifyIfEmpty: true)
        }
    }

    private func rebuildActiveLocks(notifyIfEmpty: Bool) {
        let wasLocked = !activeLocks.isEmpty
        let next = Set(lockCounts.keys)
        if next != activeLocks {
            activeLocks = next
        }
        if notifyIfEmpty && wasLocked && next.isEmpty && !hasActiveImeComposition() {
            onAllLocksReleased?()
        }
    }

    // MARK: - Scroll Event Guard (Trackpad Inertia + 180ms Standard Wheel Tail)

    func handleScrollEvent(_ event: NSEvent) {
        let phase = event.phase
        let momentum = event.momentumPhase

        // Trackpad momentum explicitly ended
        if momentum == .ended || momentum == .cancelled {
            scrollReleaseTask?.cancel()
            scrollReleaseTask = nil
            setLock(.scrolling, active: false)
            return
        }

        // Standard mouse wheel has both phase == [] and momentumPhase == []
        let hasActivePhase = (phase == .began || phase == .changed || phase == .mayBegin)
            || (momentum == .began || momentum == .changed)
            || (phase.isEmpty && momentum.isEmpty)

        if hasActivePhase {
            setLock(.scrolling, active: true)
            scrollReleaseTask?.cancel()
            scrollReleaseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, let self else { return }
                self.scrollReleaseTask = nil
                self.setLock(.scrolling, active: false)
            }
        } else if phase == .ended || phase == .cancelled {
            // Brief tail in case momentum phase immediately follows
            scrollReleaseTask?.cancel()
            scrollReleaseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, let self else { return }
                self.scrollReleaseTask = nil
                self.setLock(.scrolling, active: false)
            }
        }
    }

    // MARK: - Chinese IME Composition Detection

    func hasActiveImeComposition() -> Bool {
        if let responder = NSApp.keyWindow?.firstResponder as? NSTextInputClient, responder.hasMarkedText() {
            return true
        }
        for win in NSApp.windows where win.isVisible {
            if let responder = win.firstResponder as? NSTextInputClient, responder.hasMarkedText() {
                return true
            }
        }
        return false
    }

    // MARK: - Candidate Hover Sampling & Intent Evaluation

    func beginHoverCandidateSampling() {
        stopHoverCandidateSampling()
        let now = ProcessInfo.processInfo.systemUptime
        candidateSamples = [PointerSample(time: now, point: NSEvent.mouseLocation)]

        candidateGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recordCandidateSample(NSEvent.mouseLocation)
            }
        }
        candidateLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.recordCandidateSample(NSEvent.mouseLocation)
            return event
        }
    }

    func stopHoverCandidateSampling() {
        if let m = candidateGlobalMonitor {
            NSEvent.removeMonitor(m)
            candidateGlobalMonitor = nil
        }
        if let m = candidateLocalMonitor {
            NSEvent.removeMonitor(m)
            candidateLocalMonitor = nil
        }
        candidateSamples.removeAll(keepingCapacity: true)
    }

    private func recordCandidateSample(_ point: NSPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        candidateSamples.append(PointerSample(time: now, point: point))
        let cutoff = now - 0.16
        if candidateSamples.count > 24 {
            candidateSamples.removeAll { $0.time < cutoff }
        }
    }

    /// Evaluates whether the pointer is intentionally dwelling on the closed notch
    /// vs sweeping horizontally across the top edge (e.g., heading to browser tabs).
    func evaluateHoverIntent() -> NotchHoverIntentDecision {
        let now = ProcessInfo.processInfo.systemUptime
        let currentPt = NSEvent.mouseLocation
        recordCandidateSample(currentPt)

        // If no movement in the last 75ms, pointer is steady -> open immediately without extra wait.
        let recent80 = candidateSamples.filter { now - $0.time <= 0.085 }
        if let first80 = recent80.first {
            let d80 = hypot(currentPt.x - first80.point.x, currentPt.y - first80.point.y)
            if d80 < 6.0 {
                return .readyToOpen
            }
        } else {
            return .readyToOpen
        }

        // Check ~100ms displacement window for fast horizontal sweep across top bar
        let recent100 = candidateSamples.filter { now - $0.time <= 0.11 }
        if let first100 = recent100.first {
            let dx = abs(currentPt.x - first100.point.x)
            let dy = abs(currentPt.y - first100.point.y)
            let total = hypot(dx, dy)
            if total > 16.0 && dx > max(14.0, dy * 1.35) {
                return .deferForStability(delayMs: 85)
            }
        }

        return .readyToOpen
    }

    // MARK: - Scroll Position Retention

    func rememberScrollItem(_ itemId: String, forPage page: String) {
        rememberedItemIdByPage[page] = itemId
    }

    func rememberedScrollItem(forPage page: String) -> String? {
        rememberedItemIdByPage[page]
    }
}
