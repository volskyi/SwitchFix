import Foundation

/// Detects macOS undoing a layout switch a few milliseconds after it happened.
///
/// On macOS 26 a switch made with the Globe key commits when the first key is
/// pressed, and in a fraction of cases the system flips back to the previous
/// source 10-70 ms later: the first letter comes out in the new layout and the
/// rest in the old one. The same bounce follows SwitchFix's own per-app restore
/// when it races an app's activation. No human double-switch is that fast, so a
/// change back to the previous source inside `window`, in the same app, is
/// treated as a system revert and re-applied once.
public struct LayoutRevertGuard {
    public struct Intent: Equatable {
        public let fromSourceID: String
        public let layout: Layout
        public let bundleID: String?
        public let at: UInt64
        public var reasserted: Bool
    }

    public enum Decision: Equatable {
        /// Re-select `layout`; the change that triggered this was a system revert.
        case reassert(Layout)
        case accept
    }

    public let window: UInt64
    /// After a reassertion, further bounces inside this span are not treated as
    /// new intents, so SwitchFix and the system cannot ping-pong.
    public let settleSpan: UInt64
    public private(set) var intent: Intent?

    public init(window: UInt64 = 150_000_000, settleSpan: UInt64 = 1_000_000_000) {
        self.window = window
        self.settleSpan = settleSpan
    }

    /// Feed every actual source change. `ownReassert` is true for the change
    /// produced by SwitchFix acting on a previous `.reassert` decision.
    public mutating func observe(
        fromSourceID: String,
        toSourceID: String,
        toLayout: Layout,
        bundleID: String?,
        now: UInt64,
        ownReassert: Bool,
        secureInput: Bool
    ) -> Decision {
        if let current = intent, current.reasserted {
            if ownReassert || now &- current.at < settleSpan {
                return .accept
            }
        }

        if let current = intent,
           !current.reasserted,
           !ownReassert,
           !secureInput,
           now &- current.at < window,
           current.bundleID == bundleID,
           toSourceID == current.fromSourceID,
           toLayout != current.layout {
            intent?.reasserted = true
            return .reassert(current.layout)
        }

        intent = Intent(
            fromSourceID: fromSourceID,
            layout: toLayout,
            bundleID: bundleID,
            at: now,
            reasserted: false
        )
        return .accept
    }

    /// Forget the pending intent, e.g. when the frontmost app changes.
    public mutating func reset() {
        intent = nil
    }
}
