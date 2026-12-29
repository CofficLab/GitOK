import LumiUI
import SwiftUI

/// 大补丁轻量渲染：后台无正则解析 + 渐进窗口 LazyVStack。
///
/// `MagicDiffView(diffOutput:)` 会在主线程同步执行逐 hunk 正则初始化与全文拼接，
/// 超大补丁（数十万行）会直接卡住主线程；此处只对超出阈值的补丁启用：
/// 小补丁仍走 `MagicDiffView` 保留字符级高亮等完整体验。
struct LargePatchDiffView: View {
    let diffText: String

    @LumiTheme private var theme
    @State private var lines: [LargePatchLine] = []
    @State private var visibleCount = LargePatchRenderPolicy.initialVisibleLines
    @State private var isParsing = true

    private var renderedCount: Int {
        min(visibleCount, lines.count)
    }

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            AppDivider()
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<renderedCount, id: \.self) { index in
                        row(lines[index])
                    }
                    if renderedCount < lines.count {
                        showMoreFooter
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface)
        .task(id: diffText) {
            await parseDiff()
        }
    }

    private var statusBar: some View {
        HStack(spacing: 6) {
            if isParsing {
                ProgressView()
                    .controlSize(.small)
                Text(GitDiffLocalization.string("Parsing diff…", bundle: .module))
                    .font(.system(size: 10))
                    .foregroundStyle(theme.textSecondary)
            } else {
                Text(verbatim: String(
                    format: GitDiffLocalization.string("Showing %lld of %lld lines", bundle: .module),
                    Int64(renderedCount),
                    Int64(lines.count)
                ))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
            }
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private var showMoreFooter: some View {
        HStack {
            Spacer()
            Button(action: showNextBatch) {
                Text(GitDiffLocalization.string("Show More", bundle: .module))
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .accessibilityIdentifier("gitok.git.diff.large.showMore")
            Spacer()
        }
        .frame(minWidth: 240)
        .background(theme.textSecondary.opacity(0.06))
        .onAppear(perform: showNextBatch)
    }

    private func row(_ line: LargePatchLine) -> some View {
        HStack(spacing: 0) {
            if line.kind == .hunkHeader {
                Text(line.text)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
            } else {
                Text(verbatim: line.oldLineNumber.map(String.init) ?? "")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
                    .frame(width: 44, alignment: .trailing)
                    .padding(.trailing, 4)
                Text(verbatim: line.newLineNumber.map(String.init) ?? "")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
                    .frame(width: 44, alignment: .trailing)
                    .padding(.trailing, 8)
                Text(line.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .padding(.trailing, 12)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 320, alignment: .leading)
        .background(rowBackground(for: line.kind))
    }

    private func rowBackground(for kind: LargePatchLineKind) -> Color {
        switch kind {
        case .addition:
            return Color(red: 0.204, green: 0.780, blue: 0.349).opacity(0.13)
        case .deletion:
            return Color(red: 1.000, green: 0.275, blue: 0.227).opacity(0.13)
        case .hunkHeader:
            return theme.textSecondary.opacity(0.10)
        case .context, .meta:
            return Color.clear
        }
    }

    @MainActor
    private func parseDiff() async {
        isParsing = true
        visibleCount = LargePatchRenderPolicy.initialVisibleLines
        lines = []
        let text = diffText
        let parsed = await Task.detached(priority: .userInitiated) {
            LargePatchModel.parseLines(text)
        }.value
        guard !Task.isCancelled else { return }
        lines = parsed
        isParsing = false
    }

    private func showNextBatch() {
        visibleCount = LargePatchRenderPolicy.nextVisibleCount(current: renderedCount, total: lines.count)
    }
}
