import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import QQInvoiceDownloaderCore

// Cmd+W 只关窗口不退出 app；点 Dock 图标把窗口重新调出来。
private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            // 优先找主窗口，避免命中隐藏面板/菜单/弹窗窗口。
            let target = sender.windows.first(where: { $0.canBecomeMain }) ?? sender.windows.first
            target?.makeKeyAndOrderFront(nil)
        }
        return true
    }
}

@main
struct QQInvoiceDownloaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        Window("QQ发票下载器", id: "main") {
            ContentView()
                .environmentObject(viewModel)
                .environment(\.locale, Locale(identifier: "zh_CN"))
                .environment(\.timeZone, MailDateRange.chinaTimeZone)
                .frame(minWidth: 980, minHeight: 640)
        }
        .defaultSize(width: 1180, height: 750)
        .commands {
            CommandGroup(after: .newItem) {
                Button("扫描发票") {
                    viewModel.scan()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!viewModel.isLoggedIn || viewModel.isDownloading || viewModel.isScanning)

                Button("下载选中") {
                    viewModel.downloadSelected()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(
                    !viewModel.isLoggedIn
                        || viewModel.selectedVisibleCount == 0
                        || viewModel.isScanning
                        || viewModel.isDownloading
                )

                Button("导出当前清单 CSV") {
                    viewModel.exportCSV()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!viewModel.isLoggedIn || viewModel.filteredResources.isEmpty)
            }
        }
    }
}

// MARK: - 动效设计

private enum Motion {
    /// 列表增删、筛选切换：轻快顺滑
    static let list = Animation.easeOut(duration: 0.22)
    /// 鼠标悬停高亮
    static let hover = Animation.easeOut(duration: 0.12)
    /// 展开与收起
    static let reveal = Animation.spring(response: 0.34, dampingFraction: 0.82)
    /// 状态变化轻微回弹
    static let pop = Animation.spring(response: 0.3, dampingFraction: 0.62)
}

private extension View {
    /// 数字变化逐位滚动动画（macOS 14+）
    @ViewBuilder
    func numericTransition() -> some View {
        if #available(macOS 14.0, *) {
            contentTransition(.numericText())
        } else {
            self
        }
    }
}

// MARK: - 配色与视觉标签

private enum Palette {
    /// 八套商家专属色系，按名字哈希稳定取色
    static let tints: [Color] = [.blue, .purple, .orange, .green, .teal, .indigo, .pink, .brown]

    static func tint(for name: String) -> Color {
        let index = abs(name.unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) }) % tints.count
        return tints[index]
    }

    static func statusColor(_ label: String) -> Color {
        switch label {
        case "已下载": return .green
        case "失败": return .red
        case "下载中": return .orange
        case "文件已删除": return .secondary
        case "需打开", "需微信打开", "在微信中打开": return .teal
        default: return .accentColor
        }
    }

    static func kindColor(_ kind: InvoiceResourceKind) -> Color {
        switch kind {
        case .pdfAttachment, .fileAttachment: return .blue
        case .invoiceLink: return .indigo
        case .archiveLink: return .orange
        case .webEntry: return .teal
        }
    }

    static func kindIcon(_ kind: InvoiceResourceKind, filename: String = "") -> String {
        switch kind {
        case .pdfAttachment: return "doc.text.fill"
        case .fileAttachment: return filename.lowercased().hasSuffix(".zip") ? "doc.zipper" : "doc.text.fill"
        case .invoiceLink: return "arrow.down.doc.fill"
        case .archiveLink: return "doc.zipper"
        case .webEntry: return "safari.fill"
        }
    }
}

private struct MonoBadge: View {
    let text: String
    let tint: Color
    var size: CGFloat = 28
    var dimmed = false

    var body: some View {
        Text(text)
            .font(.system(size: size * 0.44, weight: .bold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(
                tint.opacity(dimmed ? 0.08 : 0.16),
                in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .strokeBorder(tint.opacity(dimmed ? 0.12 : 0.25), lineWidth: 0.5)
            )
            .opacity(dimmed ? 0.5 : 1)
    }
}

private struct KindBadge: View {
    let kind: InvoiceResourceKind
    var filename: String = ""

    var body: some View {
        let color = Palette.kindColor(kind)
        HStack(spacing: 3.5) {
            Image(systemName: Palette.kindIcon(kind, filename: filename))
                .font(.system(size: 8.5, weight: .medium))
            Text(kind.rawValue)
                .font(.system(size: 9.5, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 5.5)
        .padding(.vertical, 2)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

private struct StatusPill: View {
    let label: String

    var body: some View {
        let color = Palette.statusColor(label)
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5.5, height: 5.5)
            Text(label)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
        .fixedSize()
        .id(label)
        .transition(.scale(scale: 0.8).combined(with: .opacity))
    }
}

// MARK: - 主容器

private struct ContentView: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        Group {
            if viewModel.isLoggedIn {
                MainWindow()
                    .transition(.opacity)
            } else {
                LoginView()
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(.easeInOut(duration: 0.28), value: viewModel.isLoggedIn)
        .onAppear {
            viewModel.startInitialScanIfNeeded()
        }
        .onChange(of: viewModel.isLoggedIn) { loggedIn in
            if loggedIn {
                viewModel.startInitialScanIfNeeded()
            }
        }
    }
}

private struct MainWindow: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 228, max: 280)
        } detail: {
            DetailView()
        }
        .animation(Motion.list, value: viewModel.resources)
        .animation(Motion.list, value: viewModel.statusFilter)
        .animation(Motion.list, value: viewModel.merchantFilter)
        .animation(Motion.list, value: viewModel.dateRangeMode)
        .animation(Motion.list, value: viewModel.filterText)
        .animation(Motion.reveal, value: viewModel.expandedMailUIDs)
        .animation(Motion.hover, value: viewModel.selectedIDs)
        .navigationTitle(viewModel.listTitle)
        .navigationSubtitle(viewModel.listSubtitle)
        .searchable(
            text: $viewModel.filterText,
            placement: .toolbar,
            prompt: "搜索商家、主题、文件名或金额"
        )
        .toolbar {
            ToolbarItemGroup {
                Group {
                    ScanButton()
                    DownloadSelectedButton()
                    MoreMenu()
                }
                .labelStyle(.titleAndIcon)
            }
        }
    }
}

private struct DownloadSelectedButton: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        let count = viewModel.selectedVisibleCount
        let blocked = count == 0 || viewModel.isScanning || viewModel.isDownloading
        Button {
            viewModel.downloadSelected()
        } label: {
            Label(count == 0 ? "下载选中" : "下载选中 (\(count))", systemImage: "arrow.down.circle.fill")
        }
        .buttonStyle(blocked ? AnyPrimaryStyle(.bordered) : AnyPrimaryStyle(.prominent))
        .disabled(blocked)
        .help("批量下载当前列表勾选的发票（⌘⇧D）")
    }
}

private struct MoreMenu: View {
    @EnvironmentObject private var viewModel: AppViewModel
    private var busy: Bool { viewModel.isScanning || viewModel.isDownloading }

    var body: some View {
        Menu {
            Button("下载全部待处理（\(viewModel.pendingDownloadCount)）") {
                viewModel.downloadPending()
            }
            .disabled(viewModel.pendingDownloadCount == 0 || busy)

            Button("选择保存位置…") {
                viewModel.chooseDestinationFolder()
            }
            .disabled(busy)

            Button("导出当前清单 CSV") {
                viewModel.exportCSV()
            }
            .disabled(viewModel.filteredResources.isEmpty)

            Divider()

            Button("切换账号…") {
                viewModel.switchAccount()
            }
            .disabled(busy)
        } label: {
            Label("更多操作", systemImage: "ellipsis.circle")
        }
        .help("保存目录设置、导出 CSV 清单、切换登录账号")
    }
}

private struct ScanButton: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        Button {
            viewModel.isScanning ? viewModel.cancelScan() : viewModel.scan()
        } label: {
            Label {
                Text(viewModel.isScanning ? "停止扫描" : "扫描发票")
            } icon: {
                Image(systemName: viewModel.isScanning ? "stop.circle.fill" : "arrow.clockwise")
                    .foregroundStyle(viewModel.isScanning ? Color.red : Color.primary)
            }
        }
        .disabled(viewModel.isDownloading)
        .help(viewModel.isScanning ? "停止当前扫描" : "重新扫描邮箱发票（⌘R）")
    }
}

private struct AnyPrimaryStyle: PrimitiveButtonStyle {
    enum Kind { case bordered, prominent }
    let kind: Kind

    init(_ kind: Kind) { self.kind = kind }

    func makeBody(configuration: Configuration) -> some View {
        switch kind {
        case .bordered:
            Button(configuration)
                .buttonStyle(.bordered)
        case .prominent:
            Button(configuration)
                .buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - 登录界面

private struct LoginView: View {
    private enum Field { case email, authCode }

    @EnvironmentObject private var viewModel: AppViewModel
    @FocusState private var focusedField: Field?

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            card
        }
    }

    private var card: some View {
        VStack(spacing: 22) {
            VStack(spacing: 12) {
                ZStack {
                    LinearGradient(
                        colors: [Color(red: 0.22, green: 0.54, blue: 0.98), .accentColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: Color.accentColor.opacity(0.35), radius: 10, y: 4)

                    Image(systemName: "doc.text.badge.plus")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(spacing: 4) {
                    Text("QQ 发票下载器")
                        .font(.system(size: 20, weight: .bold))
                    Text("纯本地安全扫描，授权码仅加密存入钥匙串")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            if let error = viewModel.loginError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                    Text(error)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.red)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("QQ 邮箱地址", systemImage: "envelope.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("you@qq.com", text: $viewModel.email)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .focused($focusedField, equals: .email)
                        .onSubmit { focusedField = .authCode }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("IMAP 授权码", systemImage: "key.fill")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(viewModel.loginError == nil ? Color.secondary : .red)
                        Spacer()
                        Link("如何获取？", destination: URL(string: "https://service.mail.qq.com/detail/0/75")!)
                            .font(.system(size: 11))
                    }
                    SecureField("16 位授权码", text: $viewModel.authCode)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .focused($focusedField, equals: .authCode)
                        .onSubmit { viewModel.login() }
                }

                Toggle("记住授权码（存入钥匙串）", isOn: $viewModel.rememberPassword)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
            }

            VStack(spacing: 10) {
                Button {
                    viewModel.login()
                } label: {
                    Text(viewModel.loginError == nil ? "登录并开始扫描" : "重新登录")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)

                Button {
                    if viewModel.chooseCredentialsFile() {
                        viewModel.login()
                    }
                } label: {
                    Text("从文档导入授权码…")
                        .font(.system(size: 12))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            if !(viewModel.loginError != nil && viewModel.status == viewModel.loginError) {
                Text(viewModel.status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(32)
        .frame(width: 400)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 30, y: 10)
        .animation(Motion.reveal, value: viewModel.loginError)
    }
}

// MARK: - 侧边栏

private struct SidebarView: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        VStack(spacing: 0) {
            List {
                Section("时间范围") {
                    ForEach(AppViewModel.DateRangeMode.allCases) { mode in
                        SidebarRow(
                            isSelected: viewModel.dateRangeMode == mode,
                            action: { viewModel.setDateRangeMode(mode) }
                        ) {
                            Label(mode.rawValue, systemImage: dateModeIcon(mode))
                        }
                    }
                    if viewModel.dateRangeMode == .custom {
                        customRange
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }

                Section("状态筛选") {
                    ForEach(AppViewModel.StatusFilter.allCases) { filter in
                        SidebarRow(
                            isSelected: viewModel.statusFilter == filter,
                            action: { viewModel.statusFilter = filter }
                        ) {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(filter == .all ? Color.secondary.opacity(0.45) : Palette.statusColor(filter.label))
                                    .frame(width: 7, height: 7)
                                Text(filter.label)
                                Spacer(minLength: 4)
                                Text("\(viewModel.count(for: filter))")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .numericTransition()
                            }
                        }
                    }
                }

                if !viewModel.merchantSummaries.isEmpty {
                    Section("主要商家") {
                        ForEach(viewModel.merchantSummaries) { merchant in
                            SidebarRow(
                                isSelected: viewModel.merchantFilter == merchant.name,
                                action: {
                                    viewModel.merchantFilter =
                                        viewModel.merchantFilter == merchant.name ? nil : merchant.name
                                }
                            ) {
                                HStack(spacing: 8) {
                                    MonoBadge(text: merchant.initial, tint: Palette.tint(for: merchant.name), size: 18)
                                    Text(merchant.name)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    Text("\(merchant.count)")
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .top, spacing: 0) { accountHeader }

            Divider()
            downloadFolderFooter
        }
    }

    private var accountHeader: some View {
        HStack(spacing: 10) {
            ZStack {
                LinearGradient(
                    colors: [Color.accentColor, Color.accentColor.opacity(0.8)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Text("Q")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.maskedEmail)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(viewModel.pendingDownloadCount) 项待下载")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .numericTransition()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var customRange: some View {
        VStack(alignment: .leading, spacing: 6) {
            DatePicker(
                "从",
                selection: Binding(get: { viewModel.startDate }, set: { viewModel.userSetStartDate($0) }),
                displayedComponents: .date
            )
            DatePicker(
                "到",
                selection: Binding(get: { viewModel.endDate }, set: { viewModel.userSetEndDate($0) }),
                displayedComponents: .date
            )
        }
        .font(.system(size: 11))
        .controlSize(.small)
        .padding(.vertical, 2)
        .disabled(viewModel.isScanning || viewModel.isDownloading)
    }

    private var downloadFolderFooter: some View {
        HStack(spacing: 6) {
            Button {
                viewModel.openDownloadFolder()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("下载保存目录")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                        Text(viewModel.destinationFolder.lastPathComponent)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("在访达中打开：\(viewModel.destinationFolder.path)")

            Button("更改") {
                viewModel.chooseDestinationFolder()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(viewModel.isScanning || viewModel.isDownloading)
            .help("更改下载保存目录")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func dateModeIcon(_ mode: AppViewModel.DateRangeMode) -> String {
        switch mode {
        case .lastThreeDays: return "calendar.badge.clock"
        case .lastMonth: return "calendar"
        case .lastThreeMonths: return "calendar.badge.plus"
        case .custom: return "calendar.day.timeline.left"
        case .all: return "clock.arrow.circlepath"
        }
    }
}

private struct SidebarRow<Content: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            content
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 4.5)
                .background(background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(Motion.hover, value: isHovering)
        .animation(Motion.hover, value: isSelected)
        .listRowInsets(EdgeInsets(top: 1, leading: 4, bottom: 1, trailing: 4))
    }

    private var background: Color {
        if isSelected { return .accentColor.opacity(0.14) }
        return isHovering ? .primary.opacity(0.06) : .clear
    }
}

// MARK: - 统计概览卡片区

private struct OverviewHeaderView: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        HStack(spacing: 12) {
            StatCard(
                title: "待下载发票",
                value: "\(viewModel.filteredPendingCount)",
                unit: "张",
                amount: AppViewModel.money(viewModel.pendingDownloadAmount),
                tint: .blue,
                icon: "arrow.down.circle.fill"
            )

            StatCard(
                title: "已完成下载",
                value: "\(viewModel.savedCount)",
                unit: "张",
                amount: AppViewModel.money(viewModel.savedAmount),
                tint: .green,
                icon: "checkmark.circle.fill"
            )

            StatCard(
                title: "当前发票总额",
                value: "\(viewModel.filteredResources.count)",
                unit: "张",
                amount: AppViewModel.money(viewModel.totalRecognizedAmount),
                tint: .purple,
                icon: "chart.bar.doc.horizontal.fill"
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

private struct StatCard: View {
    let title: String
    let value: String
    let unit: String
    let amount: String
    let tint: Color
    let icon: String

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.12))
                    .frame(width: 36, height: 36)

                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(value)
                        .font(.system(size: 15, weight: .bold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .numericTransition()
                    Text(unit)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)

                    Spacer(minLength: 4)

                    Text(amount)
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(tint)
                        .numericTransition()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }
}

// MARK: - 主列表区

private struct DetailView: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        VStack(spacing: 0) {
            if !viewModel.resources.isEmpty {
                OverviewHeaderView()
                Divider()
            }

            if viewModel.dateRangeChangedSinceLastScan && !viewModel.isScanning && !viewModel.isDownloading {
                DateRangeChangedBanner()
                Divider()
            }

            if viewModel.isScanning || viewModel.isDownloading {
                VStack(spacing: 0) {
                    ProgressBarView()
                    Divider()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            ZStack {
                List {
                    ForEach(viewModel.dayGroups) { group in
                        Section {
                            ForEach(group.rows) { row in
                                ResourceRow(row: row)
                                    .listRowInsets(
                                        EdgeInsets(top: 0, leading: row.isChild ? 36 : 10, bottom: 0, trailing: 10)
                                    )
                                    .transition(
                                        .asymmetric(
                                            insertion: .move(edge: .leading).combined(with: .opacity),
                                            removal: .opacity
                                        )
                                    )
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Image(systemName: "calendar")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                Text(group.label)
                                    .font(.system(size: 11.5, weight: .semibold))

                                Spacer()

                                Text(group.meta)
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .numericTransition()
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .listStyle(.inset)

                if viewModel.dayGroups.isEmpty {
                    EmptyStateView()
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }
            }

            Divider()
            FooterView()
        }
        .animation(Motion.reveal, value: viewModel.isScanning)
        .animation(Motion.reveal, value: viewModel.isDownloading)
        .animation(Motion.reveal, value: viewModel.dateRangeChangedSinceLastScan)
        .sheet(item: $viewModel.weChatPickupResource) { resource in
            WeChatPickupSheet(resource: resource)
        }
    }
}

private struct DateRangeChangedBanner: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "calendar.badge.exclamationmark")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
            Text("时间范围已切换，当前仍显示上次结果")
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Button("重新扫描") {
                viewModel.scan()
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
        .background(Color.orange.opacity(0.08))
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

private struct WeChatPickupSheet: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let resource: InvoiceResource
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Label("需微信打开取票", systemImage: "qrcode")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button {
                    viewModel.weChatPickupResource = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(resource.merchant)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let amount = resource.amount, let value = Double(amount) {
                        Text(AppViewModel.money(value))
                            .font(.system(size: 14, weight: .bold).monospacedDigit())
                    }
                }
                Text(resource.subject)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            if let urlString = resource.url?.absoluteString,
               let qrImage = Self.makeQRCodeImage(from: urlString) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 180, height: 180)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                    )
            }

            Text("请用手机微信扫一扫，或复制链接发给微信「文件传输助手」打开取票。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                if viewModel.weChatMiniProgramURL(for: resource) != nil {
                    Button {
                        viewModel.openInWeChat(resource)
                    } label: {
                        Label("在微信中打开", systemImage: "message.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }

                HStack(spacing: 10) {
                    Button {
                        viewModel.copyURL(resource)
                        copied = true
                        copyResetTask?.cancel()
                        copyResetTask = Task {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            guard !Task.isCancelled else { return }
                            copied = false
                        }
                    } label: {
                        Label(copied ? "已复制链接" : "复制链接", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(resource.url == nil)

                    Button("在浏览器打开") {
                        viewModel.openWeChatURLInBrowser(resource)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(resource.url == nil)
                }
            }

            Button("关闭") {
                viewModel.weChatPickupResource = nil
            }
            .keyboardShortcut(.cancelAction)
            .controlSize(.regular)
        }
        .padding(22)
        .frame(width: 360)
        .onDisappear {
            copyResetTask?.cancel()
        }
    }

    private static let ciContext = CIContext()

    private static func makeQRCodeImage(from string: String) -> NSImage? {
        guard let data = string.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage,
              let cgImage = ciContext.createCGImage(outputImage, from: outputImage.extent) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

private struct ProgressBarView: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        HStack(spacing: 12) {
            ProgressView(value: progressValue)
                .progressViewStyle(.linear)
                .frame(width: 150)

            HStack(spacing: 6) {
                if viewModel.isScanning {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                } else if viewModel.isDownloading {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                }
                Text(viewModel.status)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button("停止") {
                if viewModel.isScanning {
                    viewModel.cancelScan()
                } else if viewModel.isDownloading {
                    viewModel.cancelDownload()
                }
            }
            .controlSize(.small)
            .disabled(!viewModel.isScanning && !viewModel.isDownloading)
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85))
    }

    private var progressValue: Double? {
        if viewModel.isScanning, viewModel.progress.total > 0 {
            return min(1, Double(viewModel.progress.scanned) / Double(viewModel.progress.total))
        }
        if viewModel.isDownloading, viewModel.downloadTotal > 0 {
            return min(1, Double(viewModel.downloadCompleted) / Double(viewModel.downloadTotal))
        }
        return nil
    }
}

private struct EmptyStateView: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        VStack(spacing: 16) {
            if viewModel.isScanning {
                ProgressView()
                    .controlSize(.large)

                VStack(spacing: 4) {
                    Text("正在扫描 QQ 邮箱发票…")
                        .font(.system(size: 14.5, weight: .semibold))
                    Text(viewModel.status)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            } else {
                Image(systemName: viewModel.hasActiveFilter ? "line.3.horizontal.decrease.circle" : "doc.text.magnifyingglass")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(Color.accentColor.opacity(0.65))

                VStack(spacing: 4) {
                    Text(viewModel.hasActiveFilter ? "未找到符合条件的发票" : "当前时间段内暂无发票邮件")
                        .font(.system(size: 14.5, weight: .semibold))
                    Text(viewModel.hasActiveFilter ? "尝试切换左侧筛选条件或调整搜索关键词" : "点击工具栏“扫描发票”开始从 QQ 邮箱抓取")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                if viewModel.hasActiveFilter {
                    Button("重置所有筛选") { viewModel.clearFilters() }
                        .buttonStyle(.bordered)
                } else {
                    Button("扫描发票") { viewModel.scan() }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isScanning || viewModel.isDownloading)
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

private struct ResourceRow: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let row: AppViewModel.InvoiceRow
    @State private var isHovering = false
    @State private var showErrorPopover = false

    private var resource: InvoiceResource { row.resource }
    private var isDownloadable: Bool { AppViewModel.isDownloadable(resource) }
    private var opensInWeChat: Bool {
        viewModel.weChatMiniProgramURL(for: resource) != nil || resource.requiresWeChat
    }
    private var canSelect: Bool { isDownloadable && row.isSelectable }
    private var statusText: String { viewModel.statusLabel(for: resource) }
    private var failedMessage: String? {
        if case .failed(let message) = resource.status { return message }
        return nil
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.toggleExpanded(resource.uid)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(viewModel.expandedMailUIDs.contains(resource.uid) ? 90 : 0))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(row.canExpand ? 1 : 0)
            .disabled(!row.canExpand)

            Toggle("", isOn: Binding(
                get: { viewModel.isRowSelected(row) },
                set: { viewModel.setRowSelected(row, $0) }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!canSelect)

            MonoBadge(
                text: resource.merchantInitial,
                tint: Palette.tint(for: resource.merchant),
                size: row.isChild ? 24 : 30,
                dimmed: row.isChild
            )

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text(resource.merchant)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)

                    if row.isChild {
                        Text(row.alternateOf != nil ? "其它格式" : "同封另一张票")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                }

                Text(resource.subject)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            VStack(alignment: .trailing, spacing: 3) {
                Text(fileLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                KindBadge(kind: resource.kind, filename: resource.name)
            }
            .frame(minWidth: 80, idealWidth: 135, maxWidth: 155, alignment: .trailing)

            Text(AppViewModel.clockLabel(for: resource))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 40, alignment: .trailing)

            Text(amountText)
                .font(.system(size: 14.5, weight: .bold).monospacedDigit())
                .foregroundStyle(resource.amount == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .numericTransition()
                .frame(width: 92, alignment: .trailing)

            statusCell
                .frame(minWidth: 84, alignment: .trailing)

            Button(viewModel.downloadActionTitle(for: resource)) {
                triggerPrimaryAction()
            }
            .controlSize(.small)
            .disabled(!opensInWeChat && (viewModel.isDownloading || viewModel.isScanning))
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 76, alignment: .trailing)
            .opacity(isHovering || statusText == "失败" || opensInWeChat ? 1 : 0.6)
        }
        .padding(.horizontal, 10)
        .frame(height: row.isChild ? 46 : 54)
        .background(rowBackground)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(Motion.hover, value: isHovering)
        .animation(Motion.pop, value: statusText)
        .onChange(of: failedMessage == nil) { cleared in
            if cleared { showErrorPopover = false }
        }
        .onTapGesture {
            if opensInWeChat {
                viewModel.openInWeChatOrShowPickup(resource)
            } else if canSelect {
                viewModel.toggleSelection(for: row)
            } else if row.alternateOf != nil {
                return
            } else if resource.kind == .webEntry {
                viewModel.openWebPage(resource)
            }
        }
        .contextMenu {
            if viewModel.savedFileURL(for: resource) != nil {
                Button("打开文件") {
                    viewModel.openFile(resource)
                }
                Button("在访达中显示") {
                    viewModel.revealInFinder(resource)
                }
            } else if opensInWeChat {
                if viewModel.weChatMiniProgramURL(for: resource) != nil {
                    Button("在微信中打开") {
                        viewModel.openInWeChatOrShowPickup(resource)
                    }
                }
                Button("微信扫码 / 复制链接") {
                    viewModel.showWeChatPickup(resource)
                }
            } else if isDownloadable {
                Button(viewModel.downloadActionTitle(for: resource)) {
                    triggerPrimaryAction()
                }
                .disabled(viewModel.isDownloading || viewModel.isScanning)
            }
            if opensInWeChat {
                if resource.url != nil {
                    Button("在浏览器中查看原网页") {
                        viewModel.openWeChatURLInBrowser(resource)
                    }
                    Button("复制链接") {
                        viewModel.copyURL(resource)
                    }
                }
            } else if resource.url != nil {
                Button("在浏览器中查看原网页") {
                    viewModel.openWebPage(resource)
                }
                Button("复制链接") {
                    viewModel.copyURL(resource)
                }
            }
        }
    }

    @ViewBuilder
    private var statusCell: some View {
        if let failedMessage {
            Button {
                showErrorPopover = true
            } label: {
                StatusPill(label: statusText)
            }
            .buttonStyle(.plain)
            .help(statusHelp)
            .popover(isPresented: $showErrorPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("下载失败", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(failedMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("重试") {
                            showErrorPopover = false
                            triggerPrimaryAction()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isDownloading || viewModel.isScanning)
                    }
                }
                .padding(14)
                .frame(width: 280)
            }
        } else {
            StatusPill(label: statusText)
                .help(statusHelp)
        }
    }

    private func triggerPrimaryAction() {
        if let parent = row.alternateOf {
            viewModel.downloadAlternate(resource, of: parent)
        } else {
            viewModel.performDownloadAction(resource)
        }
    }

    @ViewBuilder
    private var rowBackground: some View {
        if viewModel.isRowSelected(row) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
        } else if isHovering {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        }
    }

    private var fileLabel: String {
        let name = Self.tidy(resource.name)
        guard !row.isChild, row.siblingCount > 1,
              !viewModel.expandedMailUIDs.contains(resource.uid) else {
            return name
        }
        return "\(name)（共 \(row.siblingCount) 项）"
    }

    private static func tidy(_ name: String) -> String {
        guard name.contains("/") else { return name }
        let last = name.split(separator: "/").last.map(String.init) ?? name
        return last.isEmpty ? name : last
    }

    private var amountText: String {
        guard let amount = resource.amount, let value = Double(amount) else { return "—" }
        return AppViewModel.money(value)
    }

    private var statusHelp: String {
        if case .failed(let message) = resource.status { return message }
        return statusText
    }
}

private struct FooterView: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                Text(viewModel.status)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if viewModel.failedCount > 0 {
                Button("重试失败（\(viewModel.failedCount)）") {
                    viewModel.retryFailed()
                }
                .controlSize(.small)
                .disabled(viewModel.isDownloading || viewModel.isScanning)
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }

            Spacer(minLength: 8)

            Text(selectionSummary)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .numericTransition()

            HStack(spacing: 4) {
                Button("全选") { viewModel.selectAll() }
                    .buttonStyle(.link)
                    .disabled(!viewModel.filteredResources.contains(where: AppViewModel.isDownloadable))
                Text("·").foregroundStyle(.tertiary)
                Button("清空") { viewModel.clearVisibleSelection() }
                    .buttonStyle(.link)
                    .disabled(viewModel.selectedVisibleCount == 0)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: 32)
        .background(.bar)
    }

    private var selectionSummary: String {
        let base = "已选 \(viewModel.selectedVisibleCount) 项"
        let missing = viewModel.selectedAmountMissingCount
        guard let total = viewModel.selectedAmountDisplay else {
            return missing == 0 ? base : "\(base) · \(missing) 项金额待确认"
        }
        let recognized = "\(base) · 合计 \(total)"
        return missing == 0 ? recognized : "\(recognized) · \(missing) 项待确认"
    }
}
