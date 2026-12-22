import LumiUI
import SwiftUI

/// 分支选择弹层首屏加载骨架：模拟本地和远程分支行，
/// 让搜索弹层在读取分支期间保持稳定的列表结构。
///
/// 行结构与 `BranchPickerPopoverView.branchRow` 对齐（主行 + 状态行，
/// `AppListRow` 的内边距，行间 `AppDivider`），避免加载结束后列表高度跳变。
struct BranchPickerSkeletonView: View {
    private let localRowCount: Int
    private let remoteRowCount: Int

    @LumiTheme private var theme
    @LumiMotionPreferenceReader private var motionPreference
    @State private var isBreathing = false

    init(localRowCount: Int = 3, remoteRowCount: Int = 2) {
        self.localRowCount = localRowCount
        self.remoteRowCount = remoteRowCount
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<localRowCount, id: \.self) { index in
                BranchPickerSkeletonRow(index: index, isRemote: false)
                AppDivider()
            }

            AppSectionLabel(pluginLocalization.string("Remote Branches"))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, AppUI.Spacing.md)
                .padding(.top, 8)
                .padding(.bottom, 4)

            ForEach(0..<remoteRowCount, id: \.self) { index in
                BranchPickerSkeletonRow(index: index, isRemote: true)
                if index < remoteRowCount - 1 {
                    AppDivider()
                }
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(
            motionPreference.allowsMotion
                ? (isBreathing ? 0.58 : 0.86)
                : 0.72
        )
        .animation(
            motionPreference.allowsMotion
                ? .easeInOut(duration: 1.15).repeatForever(autoreverses: true)
                : nil,
            value: isBreathing
        )
        .onAppear {
            isBreathing = motionPreference.allowsMotion
        }
        .onChange(of: motionPreference.allowsMotion) { _, allowsMotion in
            isBreathing = allowsMotion
        }
        .accessibilityHidden(true)
    }
}

private struct BranchPickerSkeletonRow: View {
    @LumiTheme private var theme

    let index: Int
    let isRemote: Bool

    private var nameWidth: CGFloat {
        switch index % 3 {
        case 0: 124
        case 1: 178
        default: 148
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                skeletonBlock(width: nameWidth, height: 10)

                Spacer(minLength: 8)

                if isRemote {
                    skeletonBlock(width: 14, height: 14)
                }
            }

            HStack(spacing: 6) {
                skeletonBlock(width: 10, height: 10)
                skeletonBlock(width: 62, height: 8)
                Spacer(minLength: 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, AppUI.Spacing.md)
        .padding(.vertical, AppUI.Spacing.sm + 5)
    }

    private func skeletonBlock(width: CGFloat?, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(theme.textSecondary.opacity(0.13))
            .frame(width: width, height: height)
    }
}
