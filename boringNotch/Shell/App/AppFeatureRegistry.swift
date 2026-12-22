import Foundation

/// Lightweight Shell-level facade exposing LingYu's core feature managers through
/// one entry point so new Shell views don't scatter direct references to 10+ singletons.
/// Keeps all existing `.shared` accessors 100% backward compatible.
@MainActor
final class AppFeatureRegistry {
    static let shared = AppFeatureRegistry()

    var music: MusicManager { MusicManager.shared }
    var aiQuota: AiQuotaManager { AiQuotaManager.shared }
    var kvm: KvmManager { KvmManager.shared }
    var quickTransfer: QuickTransferManager { QuickTransferManager.shared }
    var mediaDeck: MediaDeckManager { MediaDeckManager.shared }
    var screenRecorder: ScreenRecorderManager { ScreenRecorderManager.shared }
    var scrollingCapture: ScrollingCaptureManager { ScrollingCaptureManager.shared }
    var calculator: CalculatorManager { CalculatorManager.shared }
    var timer: TimerManager { TimerManager.shared }
    var quickNotes: QuickNotesManager { QuickNotesManager.shared }
    var clipboard: ClipboardManager { ClipboardManager.shared }
    var translation: TranslationManager { TranslationManager.shared }
    var fileConverter: FileConverterManager { FileConverterManager.shared }
    var actionFeedback: ActionFeedbackCenter { ActionFeedbackCenter.shared }
    var liveActivity: LiveActivityHub { LiveActivityHub.shared }

    // Domain-scoped XPC bridges
    var aiQuotaXpc: any AiQuotaXpcBridge { XPCHelperClient.shared }
    var transferXpc: any TransferXpcBridge { XPCHelperClient.shared }
    var archiveXpc: any ArchiveXpcBridge { XPCHelperClient.shared }
    var mediaDeckXpc: any MediaDeckXpcBridge { XPCHelperClient.shared }
    var captureXpc: any CaptureAndInputXpcBridge { XPCHelperClient.shared }

    private init() {}
}
