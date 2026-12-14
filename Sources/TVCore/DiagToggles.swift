import Foundation

/// Build 101 A/B对照版: every addition of ours gets a switch in the
/// diagnostics settings, default ON (= current behaviour). Sam plays a
/// segment all-on, then one switch off per segment, and compares
/// mainCpuMs/dropped across exports. Each gate stops the actual work,
/// not just its UI. The sampler is separate: default OFF, session-only
/// (build 100 crash suspect). iCloud uses CloudSync's own enabledKey.
public enum DiagToggles {
    public static let syncKey = "diag.toggle.webhtvSync"
    public static let danmakuKey = "diag.toggle.danmakuSurface"
    public static let diagnosticsKey = "diag.toggle.diagnostics"
    public static let prefetchKey = "diag.toggle.prefetch"
    public static let livePanelKey = "diag.toggle.livePanel"
    public static let historyKey = "diag.toggle.historyPeriodic"

    private static func on(_ key: String) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }
    public static var sync: Bool { on(syncKey) }
    public static var danmakuSurface: Bool { on(danmakuKey) }
    public static var diagnostics: Bool { on(diagnosticsKey) }
    public static var prefetch: Bool { on(prefetchKey) }
    public static var livePanel: Bool { on(livePanelKey) }
    public static var historyPeriodic: Bool { on(historyKey) }
    public static var cloudSync: Bool {
        UserDefaults.standard.object(forKey: CloudSync.enabledKey) as? Bool ?? true
    }

    /// "diagToggles=sync:1,danmaku:1,diag:1,prefetch:1,livePanel:1,history:1,cloud:1,sampler:0"
    public static func stateString() -> String {
        func bit(_ value: Bool) -> Int { value ? 1 : 0 }
        return "diagToggles=sync:\(bit(sync)),danmaku:\(bit(danmakuSurface)),diag:\(bit(diagnostics)),prefetch:\(bit(prefetch)),livePanel:\(bit(livePanel)),history:\(bit(historyPeriodic)),cloud:\(bit(cloudSync)),sampler:\(bit(MainThreadSampler.isSessionEnabled))"
    }
}
