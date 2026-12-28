import AppKit
import SwiftUI
import UniformTypeIdentifiers

@available(macOS 11.0, *)
private var backupContentType: UTType {
    UTType(exportedAs: "cc.wonaren.copyattach.cabackup", conformingTo: .data)
}

extension InlineSettingsView {
    enum UndoBudgetChoice: CaseIterable, Identifiable {
        case single, small, medium, large, unlimited

        var id: Self { self }

        var limit: Int64 {
            switch self {
            case .single: return -1
            case .small: return 16 * 1024 * 1024
            case .medium: return 64 * 1024 * 1024
            case .large: return 256 * 1024 * 1024
            case .unlimited: return 0
            }
        }

        var title: String {
            switch self {
            case .single: return "1 条"
            case .small: return "16 MB"
            case .medium: return "64 MB"
            case .large: return "256 MB"
            case .unlimited: return "不限制"
            }
        }

        static func nearest(to limit: Int64) -> UndoBudgetChoice {
            if limit < 0 { return .single }
            if limit == 0 { return .unlimited }
            let byteChoices = allCases.filter { $0.limit > 0 }
            return byteChoices.min(by: { abs($0.limit - limit) < abs($1.limit - limit) }) ?? .small
        }
    }

    var undoBudgetChoice: UndoBudgetChoice {
        get { undoBudgetChoiceCache }
        nonmutating set {
            guard backend.setUndoLimit(newValue.limit) else {
                errorLog("undoLimit: backend rejected \(newValue.limit) — re-reading the stored limit")
                undoBudgetChoiceCache = UndoBudgetChoice.nearest(to: backend.undoLimit())
                return
            }
            undoBudgetChoiceCache = newValue
        }
    }

    private var textPct: CGFloat {
        let threshold = CGFloat(max(Int(cleanupThreshold), 1))
        return CGFloat(textCount) / threshold
    }
    private var imagePct: CGFloat {
        let threshold = CGFloat(max(Int(cleanupThreshold), 1))
        return CGFloat(imageCount) / threshold
    }

    var storageTab: some View {
        ScrollView {
            VStack(spacing: 16) {
                storageStatsCard
                backupRestoreCard
                cleanupCard
                undoCard
            }
            .padding(20)
        }
        .task(id: backend.itemsGeneration) {
            storageBreakdown = backend.getStorageBreakdown()
        }
    }

    private var storageStatsCard: some View {
        let storage = storageBreakdown
        let textBytes = storage?.text ?? 0
        let imageBytes = storage?.image ?? 0
        let undoBytes = storage?.undo ?? 0
        let totalBytes = textBytes + imageBytes + undoBytes
        let countShareBase = max(textPct + imagePct, 1)
        let shareBase = CGFloat(max(totalBytes, 1))
        let textShare = CGFloat(textBytes) / shareBase
        let imageShare = CGFloat(imageBytes) / shareBase
        let undoShare = CGFloat(undoBytes) / shareBase
        return settingsCard {
            HStack(spacing: 10) {
                Image(systemName: "chart.pie")
                    .font(.system(size: 16))
                    .foregroundColor(Color.accentColor)
                Text("存储统计")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.primaryText)
                Text("(\(backend.items.count) / \(Int(cleanupThreshold)))")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(theme.secondaryText)
                Spacer()
            }
            .padding(.bottom, 12)
            HStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        occupancyBar([
                            (Color.accentColor, textPct / countShareBase),
                            (Color(nsColor: .systemGreen), imagePct / countShareBase),
                        ])
                        HStack(spacing: 16) {
                            occupancyLegend(Color.accentColor, "文本项目 (\(textCount))")
                            occupancyLegend(Color(nsColor: .systemGreen), "图片项目 (\(imageCount))")
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        occupancyBar([
                            (Color.accentColor, textShare),
                            (Color(nsColor: .systemGreen), imageShare),
                            (Color(nsColor: .systemOrange), undoShare),
                        ])
                        HStack(spacing: 12) {
                            occupancyLegend(Color.accentColor, "文本 \(formatStorageSize(textBytes))")
                            occupancyLegend(Color(nsColor: .systemGreen), "图片 \(formatStorageSize(imageBytes))")
                            occupancyLegend(Color(nsColor: .systemOrange), "撤销栈 \(formatStorageSize(undoBytes))")
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("已使用存储空间")
                        .font(.system(size: 11))
                        .foregroundColor(theme.secondaryText)
                    Text(formatStorageSize(totalBytes))
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(theme.primaryText)
                }
                .frame(width: 140, alignment: .leading)
                .padding(.leading, 16)
                .overlay(
                    Rectangle()
                        .fill(theme.divider)
                        .frame(width: 1),
                    alignment: .leading
                )
            }
        }
    }

    private func occupancyBar(_ segments: [(Color, CGFloat)]) -> some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(theme.cardBorder)
                    .frame(height: 12)
                HStack(spacing: 0) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { item in
                        item.element.0
                            .frame(width: max(0, width * item.element.1))
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 12)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(height: 12)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(theme.cardBorder, lineWidth: 1)
        )
    }

    private func occupancyLegend(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(theme.secondaryText)
                .lineLimit(1)
        }
    }

    private var undoCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 10) {
                cardTitle(icon: "arrow.uturn.backward.circle", text: "撤销栈大小")
                HStack(spacing: 10) {
                    Picker("保留上限", selection: Binding(
                        get: { undoBudgetChoice },
                        set: { undoBudgetChoice = $0 }
                    )) {
                        ForEach(UndoBudgetChoice.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    Text("删除后保留 7 天，超限淘汰最早记录")
                        .font(.system(size: 11))
                        .foregroundColor(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text("淘汰弹窗提醒")
                        .font(.system(size: 11))
                        .foregroundColor(theme.secondaryText)
                    Toggle("淘汰弹窗提醒", isOn: Binding(
                        get: { !undoEvictionWarningDisabled },
                        set: { undoEvictionWarningDisabled = !$0 }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
            }
        }
    }

    private var cleanupCard: some View {
        settingsCard {
            cardTitle(icon: "trash", text: "清理与维护")
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("自动清理阈值")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(theme.primaryText)
                    Spacer()
                    Text("\(Int(cleanupThreshold)) 条")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(.accentColor)
                }
                Slider(value: $cleanupThreshold, in: 100...10000, step: 100) {
                    Text("")
                } onEditingChanged: { editing in
                    if editing {
                        thresholdBeforeEdit = cleanupThreshold
                    } else if Int(cleanupThreshold) < backend.items.count {
                        pendingThreshold = Int(cleanupThreshold)
                        cleanupThreshold = thresholdBeforeEdit
                    } else {
                        applyCleanupThreshold(Int(cleanupThreshold))
                    }
                }
                GeometryReader { geo in
                    let w = geo.size.width
                    let minV: Double = 100
                    let maxV: Double = 10000
                    let range = maxV - minV
                    let ticks: [(String, Double)] = [
                        ("100", 100), ("500", 500), ("1k", 1000), ("1.5k", 1500),
                        ("2k", 2000), ("3k", 3000), ("5k", 5000), ("10k", 10000)
                    ]
                    ZStack(alignment: .topLeading) {
                        ForEach(ticks, id: \.0) { label, value in
                            Text(label)
                                .font(.system(size: 9))
                                .foregroundColor(
                                    abs(cleanupThreshold - value) < 50
                                    ? Color.accentColor : theme.tertiaryText
                                )
                                .onTapGesture {
                                    let newVal = Int(value)
                                    if newVal < backend.items.count {
                                        thresholdBeforeEdit = cleanupThreshold
                                        pendingThreshold = newVal
                                    } else {
                                        applyCleanupThreshold(newVal)
                                    }
                                }
                                .position(x: w * (value - minV) / range, y: 4)
                        }
                    }
                }
                .frame(height: 14)
            }
            Text("总数超过阈值时，自动清理最早的普通条目。收藏和快捷槽位条目计入总数，并始终保留。")
                .font(.system(size: 11))
                .foregroundColor(theme.secondaryText)
                .padding(.top, 4)

            sectionDivider().padding(.vertical, 4)

            HStack(spacing: 12) {
                Button {
                    let total = backend.items.count
                    guard total > 0 else { return }
                    let cleanableCount = total - protectedHistoryCount
                    if cleanableCount == 0 {
                        let alert = NSAlert()
                        alert.messageText = "无需清理"
                        alert.informativeText = "当前条目均受收藏或快捷槽位保护。"
                        alert.alertStyle = .informational
                        alert.addButton(withTitle: "好")
                        alert.runModal()
                        return
                    }
                    let estimated = (cleanableCount * 40 + 99) / 100
                    let alert = NSAlert()
                    alert.messageText = "清理前 40% 的剪贴板历史?"
                    alert.informativeText = "将移除最旧的 \(estimated) 条普通记录。收藏和快捷槽位条目会保留。此操作无法撤销。"
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "确认清理")
                    alert.addButton(withTitle: "取消")
                    if alert.runModal() == .alertFirstButtonReturn {
                        let removed = backend.trimOldestPercent(40)
                        if removed > 0 { debugLog("Trimmed \(removed) oldest entries (40%)") }
                    }
                } label: {
                    Label("清理前 40% 历史", systemImage: "arrow.up.trash")
                        .font(.system(size: 12))
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.orange)

                Button(role: .destructive) {
                    let alert = NSAlert()
                    alert.messageText = "清除所有剪贴板历史?"
                    alert.informativeText = "此操作会删除所有已保存的剪贴板记录，且无法撤销。"
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "确认清除")
                    alert.addButton(withTitle: "取消")
                    if alert.runModal() == .alertFirstButtonReturn {
                        backend.clearHistory()
                    }
                } label: {
                    Label("清除所有历史", systemImage: "trash")
                        .font(.system(size: 12))
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .alert("确认调整清理阈值?", isPresented: Binding<Bool>(
            get: { pendingThreshold != nil },
            set: { if !$0 { pendingThreshold = nil } }
        )) {
            Button("确认调整") {
                if let val = pendingThreshold {
                    applyCleanupThreshold(val)
                }
                pendingThreshold = nil
            }
            Button("取消", role: .cancel) {
                pendingThreshold = nil
            }
        } message: {
            if let val = pendingThreshold {
                let total = backend.items.count
                let remaining = min(total, max(val, protectedHistoryCount))
                Text("将清理最早的 \(total - remaining) 条普通记录，清理后共 \(remaining) 条。收藏和快捷槽位条目会保留。是否继续？")
            }
        }
    }

    private var protectedHistoryCount: Int {
        backend.items.filter { backend.favoriteIds.contains($0.id) || backend.slotByEntryId[$0.id] != nil }.count
    }

    private func applyCleanupThreshold(_ value: Int) {
        if backend.setCleanupThreshold(value) {
            cleanupThreshold = Double(value)
            return
        }
        cleanupThreshold = Double(backend.getCleanupThreshold())
        let alert = NSAlert()
        alert.messageText = "无法调整清理阈值"
        alert.informativeText = "数据库清理失败。请稍后重试。"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private var backupRestoreCard: some View {
        settingsCard {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive")
                    .font(.system(size: 15))
                    .foregroundColor(Color.accentColor)
                Text("备份与恢复")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.primaryText)

                if let msg = backupStatusMessage {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(Color(nsColor: .systemGreen))
                        Text(msg)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(Color(nsColor: .systemGreen))
                    }
                    .transition(.opacity)
                }

                Spacer()
            }
            .padding(.bottom, 12)

            HStack(spacing: 12) {
                StorageActionTile(
                    icon: "arrow.up.doc",
                    iconColor: Color.accentColor,
                    title: "导出备份",
                    subtitle: "保存为独立文件",
                    action: handleExportBackup
                )
                .disabled(backupInProgress)

                StorageActionTile(
                    icon: "arrow.down.doc",
                    iconColor: Color(nsColor: .systemGreen),
                    title: "从备份恢复",
                    subtitle: "合并或替换记录",
                    action: handleImportBackup
                )
                .disabled(backupInProgress)
            }
        }
    }

    private func showBackupStatus(_ message: String) {
        withAnimation(ReduceMotion.animation(.easeInOut(duration: 0.2))) {
            backupStatusMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            withAnimation(ReduceMotion.animation(.easeInOut(duration: 0.3))) {
                if backupStatusMessage == message {
                    backupStatusMessage = nil
                }
            }
        }
    }

    private func handleExportBackup() {
        let savePanel = NSSavePanel()
        savePanel.title = "导出剪贴板备份"
        savePanel.prompt = "导出"

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dateStr = formatter.string(from: Date())
        savePanel.nameFieldStringValue = "CopyAttach_\(dateStr).cabackup"

        if #available(macOS 11.0, *) {
            savePanel.allowedContentTypes = [backupContentType, .database, .data]
        }

        savePanel.begin { [backend] response in
            guard response == .OK, let targetURL = savePanel.url else { return }
            backupInProgress = true
            Task { @MainActor in
                defer { backupInProgress = false }
                do {
                    let count = try await Task.detached(priority: .userInitiated) {
                        try backend.exportBackup(to: targetURL)
                    }.value
                    showBackupStatus("已成功备份 \(count) 条记录")
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "导出失败"
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .critical
                    alert.addButton(withTitle: "好")
                    alert.runModal()
                }
            }
        }
    }

    private func handleImportBackup() {
        let openPanel = NSOpenPanel()
        openPanel.title = "选择 CopyAttach 备份文件"
        openPanel.prompt = "选择"
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = false
        openPanel.canChooseFiles = true

        if #available(macOS 11.0, *) {
            openPanel.allowedContentTypes = [backupContentType, .database, .data]
        }

        openPanel.begin { response in
            guard response == .OK, let backupURL = openPanel.url else { return }

            do {
                let info = try backend.inspectBackup(at: backupURL)
                let timeStr = DateFormatter.localizedString(from: info.createdAt, dateStyle: .medium, timeStyle: .short)

                let alert = NSAlert()
                alert.messageText = "要如何恢复剪贴板历史？"
                alert.informativeText = "备份创建于 \(timeStr)，包含 \(info.totalItems) 条记录（\(info.favoriteItems) 条收藏）。\n\n合并或替换后，将按 \(backend.getCleanupThreshold()) 条阈值清理最旧的普通记录。收藏和快捷槽位条目会保留。"
                alert.alertStyle = .informational
                alert.addButton(withTitle: "合并")
                alert.addButton(withTitle: "取消")
                alert.addButton(withTitle: "替换...")

                let choice = alert.runModal()
                if choice == .alertFirstButtonReturn {
                    let count = try backend.restoreBackup(from: backupURL, mode: .merge)
                    showBackupStatus("已合并恢复（保留 \(count) 条新增记录）")
                } else if choice == .alertThirdButtonReturn {
                    let confirmAlert = NSAlert()
                    confirmAlert.messageText = "确定要替换所有剪贴板记录吗？"
                    confirmAlert.informativeText = "当前历史将被备份替换，并按当前阈值清理最旧的普通记录。此操作无法撤销。"
                    confirmAlert.alertStyle = .critical
                    confirmAlert.addButton(withTitle: "替换")
                    confirmAlert.addButton(withTitle: "取消")

                    if confirmAlert.runModal() == .alertFirstButtonReturn {
                        let count = try backend.restoreBackup(from: backupURL, mode: .overwrite)
                        showBackupStatus("已替换历史（共保留 \(count) 条记录）")
                    }
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "无法打开备份文件"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .critical
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
        }
    }
}

private struct StorageActionTile: View {
    let icon: String
    let iconColor: Color
    let title: String
    let subtitle: String
    let action: () -> Void

    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(iconColor.opacity(colorScheme == .dark ? 0.16 : 0.12))
                        .frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(iconColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(theme.primaryText)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(theme.secondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isHovered ? theme.secondaryText : theme.tertiaryText)
                    .offset(x: isHovered ? 1.5 : 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isHovered ? theme.popupRowHover : theme.buttonBackground.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(
                        isHovered ? iconColor.opacity(0.35) : theme.cardBorder,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(StorageTileButtonStyle())
        .onHover { hovering in
            withAnimation(ReduceMotion.animation(.easeInOut(duration: 0.15))) {
                isHovered = hovering
            }
        }
    }
}

private struct StorageTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? ReduceMotion.scale(0.985) : 1.0)
            .animation(ReduceMotion.animation(.easeOut(duration: 0.12)), value: configuration.isPressed)
    }
}
