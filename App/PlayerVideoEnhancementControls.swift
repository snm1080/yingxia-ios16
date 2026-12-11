#if os(iOS)
import SwiftUI
import Perception

/// Uses the active iOS renderer's status; an enabled preference is a request,
/// while the backend still decides whether this picture can be processed.
struct PlayerVideoEnhancementControls: View {
    let engine: KSPlaybackEngine
    @Binding var upscale: Bool
    @Binding var smooth: Bool

    var body: some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 12) {
                Text("画面增强").font(.subheadline.weight(.semibold))
                Toggle(VideoEnhancement.smoothTitle, isOn: $smooth)
                    .disabled(!VideoEnhancement.canSmooth)
                    .accessibilityIdentifier("player.enhancement.smooth")
                Text(VideoEnhancement.smoothNote).font(.caption).foregroundStyle(.secondary)
                Toggle(VideoEnhancement.upscaleTitle, isOn: $upscale)
                    .disabled(!VideoEnhancement.canUpscale)
                    .accessibilityIdentifier("player.enhancement.upscale")
                Text(VideoEnhancement.upscaleNote).font(.caption).foregroundStyle(.secondary)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    WithPerceptionTracking {
                        Text("当前状态：" + status)
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityIdentifier("player.enhancement.status")
                    }
                }
            }
        }
    }

    private var status: String {
        guard VideoEnhancement.canSmooth || VideoEnhancement.canUpscale else { return "此设备不支持画面增强" }
        guard upscale || smooth else { return "已关闭，播放原画" }
        if engine.pictureInPictureActive { return "画中画中，暂用原画" }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return "低电量模式，暂用原画" }
        if ProcessInfo.processInfo.thermalState != .nominal { return "设备温控暂停增强，暂用原画" }
        if engine.paused { return "已开启，继续播放后按片源条件处理" }
        guard let note = engine.videoEnhancementStatus?.note, note != "关闭" else { return "已开启，等待可处理画面" }
        switch note {
        case "运动补帧 + FSRCNN ×2": return "补帧和 2 倍超分处理中"
        case "FSRCNN ML 超分 ×2": return "2 倍超分处理中"
        case "运动补偿插值": return "补帧处理中"
        case "等待音频主时钟与解码前瞻": return "等待视频画面就绪"
        case "该尺寸处理超预算，暂用原画", "处理超预算，暂用原画": return "当前画面处理较慢，暂用原画"
        case "增强后端未产出画面，使用原画": return "当前视频无法增强，使用原画"
        case "ML 超分限 640×360 以内且需要放大的 SDR 片源": return "当前片源不满足超分条件，使用原画"
        default: return note
        }
    }
}
#endif
