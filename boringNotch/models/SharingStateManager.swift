//
//  SharingStateManager.swift
//  boringNotch
//
//  Created by Alexander on 2025-10-10.
//

import AppKit
import Combine
import Foundation

extension Notification.Name {
	static let sharingDidFinish = Notification.Name("com.boringNotch.sharingDidFinish")
}

@MainActor
final class SharingStateManager: ObservableObject {
	static let shared = SharingStateManager()

	/// Nonisolated fast flags checked synchronously by SwiftUI `DropDelegate`s so cross-tab
	/// drags (e.g. 截录 -> 快传/转换/暂存架, 暂存架 -> 快传/转换/隔空投送) work smoothly while
	/// preventing self-drops back onto the source tab or hijacking outgoing drags to other apps.
	nonisolated(unsafe) static var isInternalFileDragActive: Bool = false
	nonisolated(unsafe) static var internalFileDragSource: NotchViews? = nil
	nonisolated(unsafe) static var internalDropConsumedInternally: Bool = false
	nonisolated(unsafe) static var activeNotchView: NotchViews = .home

	nonisolated static func shouldAcceptDrop(forTarget target: NotchViews) -> Bool {
		guard isInternalFileDragActive else { return true }
		guard let source = internalFileDragSource else { return true }
		return source != target
	}

	private var internalDragDepth: Int = 0

	private var activeSessions: Int = 0 {
		didSet {
			let newValue = activeSessions > 0
			if newValue != preventNotchClose {
				preventNotchClose = newValue
				if !newValue {
					NotificationCenter.default.post(name: .sharingDidFinish, object: nil)
				}
			}
		}
	}

	@Published var preventNotchClose: Bool = false

	private var activeDelegates: [UUID: SharingLifecycleDelegate] = [:]

	private init() {}
	
	func requestCloseIfReady() {
		if !preventNotchClose {
			NotificationCenter.default.post(name: .sharingDidFinish, object: nil)
		}
	}

	func beginInteraction() {
		activeSessions += 1
	}

	func endInteraction() {
		if activeSessions > 0 { activeSessions -= 1 }
	}

	func beginInternalFileDrag(from source: NotchViews? = nil) {
		internalDragDepth += 1
		Self.isInternalFileDragActive = true
		Self.internalFileDragSource = source
		Self.internalDropConsumedInternally = false
		beginInteraction()
	}

	func endInternalFileDrag() {
		if internalDragDepth > 0 { internalDragDepth -= 1 }
		if internalDragDepth == 0 {
			Self.isInternalFileDragActive = false
			Self.internalFileDragSource = nil
		}
		endInteraction()
	}

	/// Self-heals a stuck internal drag flag if AppKit ended or cancelled an outgoing
	/// NSDraggingSession without invoking `draggingSession(_:endedAt:operation:)`.
	func forceResetInternalFileDragIfStuck() {
		guard Self.isInternalFileDragActive || internalDragDepth > 0 else { return }
		guard (NSEvent.pressedMouseButtons & 1) == 0 else { return }
		let leakedDepth = internalDragDepth
		internalDragDepth = 0
		Self.isInternalFileDragActive = false
		Self.internalFileDragSource = nil
		Self.internalDropConsumedInternally = false
		if leakedDepth > 0 {
			activeSessions = max(0, activeSessions - leakedDepth)
		}
	}

	func makeDelegate(onEnd: (() -> Void)? = nil) -> SharingLifecycleDelegate {
		let id = UUID()
		let delegate = SharingLifecycleDelegate(id: id, onEnd: { [weak self] in
			onEnd?()
			self?.unregisterDelegate(id: id)
		}, onBegin: { [weak self] in
			self?.beginInteraction()
		}, onFinish: { [weak self] in
			self?.endInteraction()
		})
		activeDelegates[id] = delegate
		return delegate
	}

	private func unregisterDelegate(id: UUID) {
		activeDelegates.removeValue(forKey: id)
	}
}

final class SharingLifecycleDelegate: NSObject, NSSharingServiceDelegate, NSSharingServicePickerDelegate {
	let id: UUID
	private let onEnd: () -> Void
	private let onBegin: () -> Void
	private let onFinish: () -> Void

	private var pickerActive = false
	private var serviceInProgress = false
	private var finished = false
	private var timeoutTask: Task<Void, Never>?

	init(id: UUID, onEnd: @escaping () -> Void, onBegin: @escaping () -> Void, onFinish: @escaping () -> Void) {
		self.id = id
		self.onEnd = onEnd
		self.onBegin = onBegin
		self.onFinish = onFinish
	}
	
	deinit {
		timeoutTask?.cancel()
	}

	func markPickerBegan() {
		guard !pickerActive else { return }
		pickerActive = true
		onBegin()
	}

	func markServiceBegan() {
		guard !serviceInProgress else { return }
		serviceInProgress = true
		onBegin()
		startTimeoutFallback()
	}
	
	private func startTimeoutFallback() {
		timeoutTask?.cancel()
		timeoutTask = Task { @MainActor [weak self] in
			try? await Task.sleep(for: .seconds(2))
			guard let self = self, !Task.isCancelled else { return }
			if !self.finished {
				self.finishIfNeeded()
			}
		}
	}

	private func finishIfNeeded() {
		guard !finished else { return }
		finished = true
		timeoutTask?.cancel()
		onFinish()
		onEnd()
	}

	// MARK: - NSSharingServicePickerDelegate

	func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
		if service == nil {
			if pickerActive && !serviceInProgress {
				finishIfNeeded()
			}
			return
		}

		service?.delegate = self
		serviceInProgress = true
		startTimeoutFallback()
	}

	// MARK: - NSSharingServiceDelegate

	func sharingService(_ sharingService: NSSharingService, willShareItems items: [Any]) {
		if !pickerActive && !serviceInProgress {
			onBegin()
		}
		serviceInProgress = true
	}

	func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
		finishIfNeeded()
	}

	func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
		finishIfNeeded()
	}
}

