import SwiftUI

/// 执行日志窗口：按类型筛选登录 / 签到 / 刷新 / 切换 / 账号操作记录。
struct ExecutionLogSheet: View {
    @ObservedObject var store: CheckinStore
    @Environment(\.dismiss) private var dismiss

    @State private var filter: ExecutionLogKind?
    @State private var confirmClear = false

    private var entries: [ExecutionLogEntry] {
        guard let filter else { return store.logEntries }
        return store.logEntries.filter { $0.kind == filter }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("执行日志").font(.headline)
                Spacer()
                Button("清空") { confirmClear = true }
                    .disabled(store.logEntries.isEmpty)
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            Picker("", selection: $filter) {
                Text("全部").tag(ExecutionLogKind?.none)
                ForEach(ExecutionLogKind.allCases) { kind in
                    Text(kind.label).tag(ExecutionLogKind?.some(kind))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if entries.isEmpty {
                Text(store.logEntries.isEmpty ? "还没有执行日志。" : "该分类下没有记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(entries) { entry in
                            entryRow(entry)
                        }
                    }
                    .padding(.trailing, 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Text("最多保留最近 \(ExecutionLogFileStore.maxEntries) 条；日志只保存在本机，不包含令牌或 Cookie。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 520, height: 460)
        .alert("清空全部执行日志？", isPresented: $confirmClear) {
            Button("清空", role: .destructive) { store.clearLogs() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作不可撤销。")
        }
    }

    private func rowIcon(_ entry: ExecutionLogEntry) -> String {
        if entry.skipped == true { return "minus.circle.fill" }
        return entry.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private func rowColor(_ entry: ExecutionLogEntry) -> Color {
        if entry.skipped == true { return .secondary }
        return entry.success ? .green : .red
    }

    private func entryRow(_ entry: ExecutionLogEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: rowIcon(entry))
                .foregroundStyle(rowColor(entry))
                .font(.caption)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label(entry.kind.label, systemImage: entry.kind.systemImage)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                    if !entry.accountName.isEmpty {
                        Text(entry.accountName)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    if let provider = entry.providerLabel {
                        Text(provider)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Text(entry.date.formatted(date: .numeric, time: .standard))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(entry.message)
                    .font(.caption)
                    .foregroundStyle(entry.skipped == true
                                     ? Color.secondary
                                     : (entry.success ? Color.primary.opacity(0.8) : Color.red))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }
}
