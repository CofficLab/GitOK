import CoreGraphics
import Foundation
import KitGit

/// 单个仓库的远程操作状态。
///
/// 状态按仓库隔离保存：切换项目只是切换读取的 key，不会把 A 的 loading /
/// 进度 / 成功反馈带给 B，也不会在 A 切到后台时丢失它自己的真实进度。
struct WorktreeRemoteActionState: Equatable {
    enum Operation: Equatable {
        case synchronize
        case publish
    }

    var operation: Operation?
    var progress: GitSyncProgress?
    var showsSuccess = false
    var reservedWidth: CGFloat?

    var isBusy: Bool { operation != nil }
}

/// 一次远程操作完成的通知（成功或失败）。
struct WorktreeRemoteActionCompletion: Equatable {
    let id: UUID
    let repository: URL
    let succeeded: Bool
}

/// 远程操作进行中时按钮显示的活动文案与进度文案。
enum WorktreeRemoteActionStatusFormatter {
    static func activityText(
        for state: WorktreeRemoteActionState,
        localize: (String) -> String
    ) -> String? {
        guard let operation = state.operation else { return nil }
        if let progress = state.progress {
            return activityLabel(for: progress, localize: localize)
        }
        switch operation {
        case .synchronize:
            return localize("Synchronizing")
        case .publish:
            return localize("Pushing")
        }
    }

    static func progressText(for state: WorktreeRemoteActionState) -> String? {
        guard let fraction = state.progress?.fractionCompleted else { return nil }
        return percentText(fraction)
    }

    static func activityLabel(
        for progress: GitSyncProgress,
        localize: (String) -> String
    ) -> String {
        let base: String
        switch progress.stage {
        case .fetching:
            base = localize("Downloading")
        case .integrating:
            base = localize("Applying updates")
        case .pushing:
            base = localize("Uploading")
        }
        var parts = [base]
        if let fraction = progress.fractionCompleted {
            parts.append(percentText(fraction))
        }
        if let rate = progress.bytesPerSecond {
            parts.append(byteRateText(rate))
        }
        return parts.joined(separator: " · ")
    }

    private static func percentText(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    private static func byteRateText(_ bytesPerSecond: Double) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return "\(formatter.string(fromByteCount: Int64(bytesPerSecond)))/s"
    }
}

/// 同步按钮当前渲染的内容状态。
enum WorktreeActionButtonContentState: Equatable {
    case loading
    case success
    case badge(String)
    case action(WorktreeStatusActionMode)
}

/// 把当前项目的加载状态与远程操作状态解析为按钮表现。
enum WorktreeActionButtonStateResolver {
    static func resolve(
        isLoading: Bool,
        isRemoteBusy: Bool,
        showsSuccess: Bool,
        badge: String?,
        mode: WorktreeStatusActionMode
    ) -> WorktreeActionButtonContentState {
        if showsSuccess {
            return .success
        }
        if isLoading || isRemoteBusy {
            return .loading
        }
        if let badge {
            return .badge(badge)
        }
        return .action(mode)
    }

    static func isDisabled(
        isLoading: Bool,
        isRemoteBusy: Bool,
        showsSuccess: Bool
    ) -> Bool {
        isRemoteBusy || isLoading || showsSuccess
    }
}
