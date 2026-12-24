import AppKit
import Combine
import Foundation
import QQInvoiceDownloaderCore
import UniformTypeIdentifiers

@MainActor
final class AppViewModel: ObservableObject {
    private static let mailCalendar = MailDateRange.chinaCalendar
    static let savedDownloadsDefaultsKey = "savedDownloadsByResourceKey.v1"
    static let hasLoggedInDefaultsKey = "hasLoggedIn.v1"
    private static let destinationFolderDefaultsKey = "destinationFolder.v1"
    private static let dateRangeModeDefaultsKey = "dateRangeMode.v1"
    private static let customStartDateDefaultsKey = "customStartDate.v1"
    private static let customEndDateDefaultsKey = "customEndDate.v1"
    private static let cachedResultsDefaultsKeyPrefix = "cachedScanResults.v1."

    enum DateRangeMode: String, CaseIterable, Identifiable {
        case lastThreeDays = "最近3天"
        case lastMonth = "最近1个月"
        case lastThreeMonths = "最近3个月"
        case custom = "自定义"
        case all = "全部"

        var id: String { rawValue }
    }

    struct ResourceGroup: Identifiable {
        let id: Int
        let resources: [InvoiceResource]
    }

    /// 侧边栏「状态」筛选。和 statusLabel(for:) 的文案一一对应。
    enum StatusFilter: String, CaseIterable, Identifiable {
        case all, pending, saved, failed, web

        var id: String { rawValue }

        var label: String {
            switch self {
            case .all: return "全部"
            case .pending: return "待下载"
            case .saved: return "已下载"
            case .failed: return "失败"
            case .web: return "需打开"
            }
        }
    }

    /// 列表里的一行。isChild 是展开后同一封邮件里的其它文件。
    struct InvoiceRow: Identifiable {
        let resource: InvoiceResource
        let isChild: Bool
        /// 折叠时这封邮件一共有几项（含自己），1 表示没有可展开的内容。
        let siblingCount: Int
        /// 只有"同一张票的其它格式"才有值：它不在顶层 resources 里，
        /// 下载要走 downloadAlternate(_:of:)，也不能进多选（多选按顶层 id 取项）。
        let alternateOf: InvoiceResource?

        init(
            resource: InvoiceResource,
            isChild: Bool,
            siblingCount: Int,
            alternateOf: InvoiceResource? = nil
        ) {
            self.resource = resource
            self.isChild = isChild
            self.siblingCount = siblingCount
            self.alternateOf = alternateOf
        }

        var id: InvoiceResource.ID { resource.id }
        var canExpand: Bool { !isChild && siblingCount > 1 }
        var isSelectable: Bool { alternateOf == nil }
    }

    /// 按收件日期分的一段（今天 / 昨天 / 8月15日）。
    struct DayGroup: Identifiable {
        let id: String
        let label: String
        let meta: String
        let rows: [InvoiceRow]
    }

    struct MerchantSummary: Identifiable {
        let name: String
        let initial: String
        let count: Int

        var id: String { name }
    }

    @Published var email = ""
    @Published var authCode = ""
    @Published var rememberPassword = true
    @Published var isLoggedIn = false
    @Published var dateRangeMode: DateRangeMode = .lastThreeDays
    @Published var startDate = mailCalendar.date(byAdding: .day, value: -2, to: Date()) ?? Date()
    @Published var endDate = Date()
    @Published var resources: [InvoiceResource] = []
    @Published var selectedIDs = Set<InvoiceResource.ID>()
    @Published var progress = ScanProgress()
    @Published var status = "准备就绪"
    @Published var isScanning = false
    @Published var isDownloading = false
    @Published var downloadCompleted = 0
    @Published var downloadTotal = 0
    @Published var destinationFolder = InvoiceDownloader.defaultDownloadFolder()
    @Published var filterText = ""
    @Published var statusFilter: StatusFilter = .all
    @Published var merchantFilter: String?
    @Published var expandedMailUIDs = Set<Int>()
    @Published var loginError: String?
    @Published var weChatPickupResource: InvoiceResource?
    @Published var dateRangeChangedSinceLastScan = false

    private var scanTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var scanCancellation: ScanCancellationToken?
    private var activeScanID: UUID?
    private var lastScannedRange: (mode: DateRangeMode, start: Date, end: Date)?
    private var seenResourceIDs = Set<InvoiceResource.ID>()
    private var amountPrefetchTask: Task<Void, Never>?
    /// 已下载文件解析出的金额；值为 nil 表示"解析过但没识别出来"，避免反复重算。
    private var savedAmountCache: [String: String?] = [:]
    private var amountBackfillInFlight = Set<String>()
    private var hasStartedInitialScan = false
    private var hasStartedCredentialLoad = false
    private let userDefaults: UserDefaults
    private let credentialsStore: CredentialsStore
    private let shouldLoadDefaultCredentialsAtStartup: Bool
    private let openExternalURL: (URL) -> Bool

    init(
        userDefaults: UserDefaults = .standard,
        loadDefaultCredentials: Bool = true,
        credentialsStore: CredentialsStore = CredentialsStore(),
        openExternalURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        self.userDefaults = userDefaults
        self.credentialsStore = credentialsStore
        self.shouldLoadDefaultCredentialsAtStartup = loadDefaultCredentials
        self.openExternalURL = openExternalURL
        if let path = userDefaults.string(forKey: Self.destinationFolderDefaultsKey), !path.isEmpty {
            destinationFolder = URL(fileURLWithPath: path, isDirectory: true)
        }
        if let rawMode = userDefaults.string(forKey: Self.dateRangeModeDefaultsKey),
           let savedMode = DateRangeMode(rawValue: rawMode) {
            dateRangeMode = savedMode
        }
        if dateRangeMode == .custom {
            startDate = userDefaults.object(forKey: Self.customStartDateDefaultsKey) as? Date ?? startDate
            endDate = userDefaults.object(forKey: Self.customEndDateDefaultsKey) as? Date ?? endDate
        } else {
            applyDateRangePreset()
        }
    }

    @discardableResult
    func importCredentials(from url: URL, silent: Bool = false) -> Bool {
        do {
            let credentials = try CredentialsLoader.load(from: url.path)
            email = credentials.email
            authCode = credentials.authCode
            if !silent {
                status = "已导入授权码文件"
            }
            return true
        } catch {
            if !silent {
                status = error.localizedDescription
            }
            return false
        }
    }

    @discardableResult
    func chooseCredentialsFile() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText]
        panel.message = "选择保存 QQ 邮箱和 IMAP 授权码的文件"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return importCredentials(from: url)
    }

    @discardableResult
    func login() -> Bool {
        let credentials = currentCredentials()
        guard !credentials.email.isEmpty, !credentials.authCode.isEmpty else {
            status = "请先填邮箱和 IMAP 授权码"
            return false
        }
        isLoggedIn = true
        loginError = nil
        userDefaults.set(true, forKey: Self.hasLoggedInDefaultsKey)
        if shouldLoadDefaultCredentialsAtStartup {
            if rememberPassword {
                try? credentialsStore.save(credentials)
            } else {
                try? credentialsStore.delete()
            }
        }
        restoreCachedResults()
        status = "账号已保存，扫描时验证授权码"
        return true
    }

    /// IMAP 原始报文是英文的（`A0002 NO Login fail. ...`），直接甩给用户看不懂，翻成人话。
    static func friendlyScanErrorMessage(_ error: Error) -> String {
        guard let imapError = error as? IMAPError else { return error.localizedDescription }
        if imapError.isAuthenticationFailure {
            return "QQ 邮箱授权码不对或已失效，请重新获取授权码登录"
        }
        if case .connectionFailed(let detail) = imapError {
            return "连不上 QQ 邮箱，请检查网络后重试（\(detail)）"
        }
        return "扫描失败：\(imapError.localizedDescription)"
    }

    /// 授权码不对时退回登录页：保留邮箱、清掉授权码，避免用户卡在空列表面对一行看不懂的报错。
    private func requireReauthentication(message: String) {
        authCode = ""
        isLoggedIn = false
        hasStartedInitialScan = false
        userDefaults.set(false, forKey: Self.hasLoggedInDefaultsKey)
        if shouldLoadDefaultCredentialsAtStartup {
            try? credentialsStore.delete()
        }
        loginError = message
        status = message
    }

    func switchAccount() {
        cancelScan()
        cancelDownload()
        resources = []
        selectedIDs = []
        expandedMailUIDs = []
        loginError = nil
        weChatPickupResource = nil
        dateRangeChangedSinceLastScan = false
        lastScannedRange = nil
        clearFilters()
        progress = ScanProgress()
        hasStartedInitialScan = false
        if shouldLoadDefaultCredentialsAtStartup {
            try? credentialsStore.delete()
        }
        email = ""
        authCode = ""
        isLoggedIn = false
        userDefaults.set(false, forKey: Self.hasLoggedInDefaultsKey)
        status = "请登录 QQ 邮箱授权码"
    }

    var maskedEmail: String {
        let value = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: "@", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return value.isEmpty ? "未登录" : value }
        let name = parts[0]
        let prefix = String(name.prefix(min(3, name.count)))
        return "\(prefix)***@\(parts[1])"
    }

    func chooseDestinationFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = destinationFolder
        if panel.runModal() == .OK, let url = panel.url {
            setDestinationFolder(url)
        }
    }

    func setDestinationFolder(_ url: URL) {
        destinationFolder = url
        userDefaults.set(url.path, forKey: Self.destinationFolderDefaultsKey)
    }

    func openDownloadFolder() {
        try? FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(destinationFolder)
    }

    func scan() {
        guard !isDownloading else {
            status = "请等待下载完成后再扫描"
            return
        }
        guard isLoggedIn else {
            status = "请先登录 QQ 邮箱授权码"
            return
        }
        let credentials = currentCredentials()
        guard !credentials.email.isEmpty, !credentials.authCode.isEmpty else {
            status = "请先填邮箱和 IMAP 授权码"
            return
        }
        applyDateRangePreset()
        guard dateRangeMode == .all || startOfDay(startDate) <= startOfDay(endDate) else {
            status = "开始日期不能晚于结束日期"
            return
        }

        let dateRange = selectedDateRange()
        let scannedRange = currentDateRangeSnapshot()
        dateRangeChangedSinceLastScan = false

        scanCancellation?.cancel()
        scanTask?.cancel()
        amountPrefetchTask?.cancel()
        let scanID = UUID()
        let cancellation = ScanCancellationToken()
        activeScanID = scanID
        scanCancellation = cancellation
        selectedIDs = []
        seenResourceIDs = []
        progress = ScanProgress()
        isScanning = true
        status = "正在连接 QQ 邮箱"

        scanTask = Task {
            let progressPipe = AsyncStream<ScanProgress>.makeStream(of: ScanProgress.self)
            let progressUpdater = Task { @MainActor in
                for await progress in progressPipe.stream {
                    // Task.isCancelled：出错路径 cancel 后可能还有排队的旧快照，不再处理。
                    guard self.activeScanID == scanID, !Task.isCancelled else { continue }
                    self.progress = progress
                    let current = progress.currentSubject.isEmpty ? "" : "：\(progress.currentSubject)"
                    self.status = "已扫描 \(progress.scanned)/\(progress.total)，找到 \(progress.found) 个\(current)"
                    if let results = progress.results {
                        self.mergeScanResults(results, isFinal: false)
                    }
                }
            }
            let worker = Task.detached(priority: .userInitiated) {
                try await InvoiceScanService.scan(credentials: credentials, dateRange: dateRange, cancellation: cancellation) { progress in
                    progressPipe.continuation.yield(progress)
                }
            }

            do {
                let found = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    cancellation.cancel()
                    worker.cancel()
                    progressPipe.continuation.finish()
                }
                progressPipe.continuation.finish()
                // 等排队的快照处理完再放最终结果：既不会被旧快照覆盖，跳过/失败数也是最终值。
                await progressUpdater.value
                guard self.activeScanID == scanID else { return }
                mergeScanResults(found)
                lastScannedRange = scannedRange
                updateDateRangeChangedFlag()
                persistCurrentResults()
                var notes: [String] = []
                if progress.failed > 0 {
                    notes.append("有 \(progress.failed) 封邮件没读出来，可以再扫一次")
                }
                if progress.skipped > 0 {
                    notes.append("只扫了最近 \(progress.scanned) 封邮件，还有 \(progress.skipped) 封更早的没扫，请缩小时间范围分批扫")
                }
                status = "扫描完成，找到 \(resources.count) 个项目"
                    + (notes.isEmpty ? "" : "（\(notes.joined(separator: "；"))）")
                notifyCompletionIfBackground()
                prefetchInvoiceLinks()
            } catch is CancellationError {
                progressPipe.continuation.finish()
                progressUpdater.cancel()
                guard self.activeScanID == scanID else { return }
                status = "已取消扫描"
                updateDateRangeChangedFlag()
            } catch {
                progressPipe.continuation.finish()
                progressUpdater.cancel()
                guard self.activeScanID == scanID else { return }
                // 不看 cancellation.isCancelled：连接出错时扫描也会自己取消，那不是用户点的停止。
                if Task.isCancelled {
                    status = "已取消扫描"
                    isScanning = false
                    updateDateRangeChangedFlag()
                    return
                }
                let message = Self.friendlyScanErrorMessage(error)
                if (error as? IMAPError)?.isAuthenticationFailure == true {
                    requireReauthentication(message: message)
                } else {
                    status = message
                    updateDateRangeChangedFlag()
                }
            }
            if self.activeScanID == scanID {
                self.activeScanID = nil
                self.scanCancellation = nil
            }
            isScanning = false
        }
    }

    /// 边扫边合并结果快照：恢复历史下载状态、保留本次会话进行中的下载/失败状态，
    /// 新出现的可下载项自动勾选，但不覆盖用户在扫描过程中手动取消的勾选。
    /// isFinal=false 是扫描途中的中间快照，此时还没扫到的旧项目要留在列表里，
    /// 否则一开始扫描列表会先"清空"再慢慢长回来，看着像发票丢了。
    func mergeScanResults(_ found: [InvoiceResource], isFinal: Bool = true) {
        let previousByID = Dictionary(uniqueKeysWithValues: resources.map { ($0.id, $0) })
        var restored = found
        for index in restored.indices {
            guard let previous = previousByID[restored[index].id] else { continue }
            restored[index].status = previous.status
            restored[index].amount = restored[index].amount ?? previous.amount
            restored[index].attachmentData = restored[index].attachmentData ?? previous.attachmentData
        }
        if !isFinal {
            let foundKeys = Set(restored.map(\.persistentKey))
            restored = (restored + resources.filter { !foundKeys.contains($0.persistentKey) })
                .sortedByReceivedDate()
        }
        restored = applySavedDownloadHistory(to: restored)

        let currentIDs = Set(restored.map(\.id))
        let newAutoSelected = restored
            .filter { !seenResourceIDs.contains($0.id) && Self.isDownloadable($0) && !isPreviouslyDownloaded($0) }
            .map(\.id)
        seenResourceIDs.formUnion(currentIDs)
        selectedIDs = selectedIDs.intersection(currentIDs).union(newAutoSelected)
        resources = restored
    }

    /// 扫描完成后后台拉取链接 PDF，补金额并复用内容供后续下载。
    /// 只拉没识别出金额的：这些链接有的限次数、有风控，每次开 app 全量拉一遍没必要。
    private func prefetchInvoiceLinks() {
        amountPrefetchTask?.cancel()
        let candidates = resources.filter {
            $0.kind == .invoiceLink && $0.url != nil && $0.attachmentData == nil
                && $0.amount == nil && savedFileURL(for: $0) == nil
        }
        guard !candidates.isEmpty else { return }

        amountPrefetchTask = Task {
            for start in stride(from: 0, to: candidates.count, by: 4) {
                guard !Task.isCancelled else { return }
                let batch = Array(candidates[start..<min(start + 4, candidates.count)])
                await withTaskGroup(of: (InvoiceResource.ID, String?, Data?).self) { group in
                    for resource in batch {
                        group.addTask {
                            let preview = await InvoiceDownloader.preview(for: resource)
                            return (resource.id, preview?.amount, preview?.data)
                        }
                    }
                    for await (id, amount, data) in group {
                        guard !Task.isCancelled,
                              let index = self.resources.firstIndex(where: { $0.id == id }) else { continue }
                        if let amount { self.resources[index].amount = amount }
                        if let data { self.resources[index].attachmentData = data }
                    }
                }
            }
            persistCurrentResults()
        }
    }

    func startInitialScanIfNeeded() {
        if isLoggedIn {
            guard !hasStartedInitialScan else { return }
            hasStartedInitialScan = true
            scan()
            return
        }

        guard shouldLoadDefaultCredentialsAtStartup, !hasStartedCredentialLoad else { return }
        hasStartedCredentialLoad = true
        status = "正在恢复登录信息"
        let store = credentialsStore

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                do {
                    if let saved = try store.load() {
                        return CredentialsLoadResult.success(saved)
                    }
                    return CredentialsLoadResult.notFound
                } catch {
                    return CredentialsLoadResult.failure(error.localizedDescription)
                }
            }.value

            guard !isLoggedIn else { return }
            switch result {
            case .success(let credentials):
                email = credentials.email
                authCode = credentials.authCode
                if userDefaults.bool(forKey: Self.hasLoggedInDefaultsKey) {
                    try? store.save(credentials)
                    isLoggedIn = true
                    restoreCachedResults()
                    startInitialScanIfNeeded()
                } else {
                    status = "已恢复授权码，请登录"
                }
            case .notFound:
                status = "请导入授权码文件或填写授权码登录"
            case .failure(let message):
                status = "恢复登录失败：\(message)"
            }
        }
    }

    func userSetStartDate(_ date: Date) {
        startDate = date
        switchToCustomIfPreset()
        saveDateRangePreference()
        updateDateRangeChangedFlag()
    }

    func userSetEndDate(_ date: Date) {
        endDate = date
        switchToCustomIfPreset()
        saveDateRangePreference()
        updateDateRangeChangedFlag()
    }

    func setDateRangeMode(_ mode: DateRangeMode) {
        guard mode != dateRangeMode else { return }
        dateRangeMode = mode
        applyDateRangePreset()
        saveDateRangePreference()
        updateDateRangeChangedFlag()
    }

    private func currentDateRangeSnapshot() -> (mode: DateRangeMode, start: Date, end: Date) {
        (dateRangeMode, startDate, endDate)
    }

    private func updateDateRangeChangedFlag() {
        if let scanned = lastScannedRange {
            let changed: Bool
            if dateRangeMode != scanned.mode {
                changed = true
            } else if dateRangeMode == .custom {
                changed = startOfDay(startDate) != startOfDay(scanned.start)
                    || startOfDay(endDate) != startOfDay(scanned.end)
            } else {
                changed = false
            }
            dateRangeChangedSinceLastScan = changed
        } else if isLoggedIn && !resources.isEmpty {
            dateRangeChangedSinceLastScan = true
        }
    }

    private func switchToCustomIfPreset() {
        switch dateRangeMode {
        case .lastThreeDays, .lastMonth, .lastThreeMonths:
            dateRangeMode = .custom
        case .custom, .all:
            break
        }
    }

    private func saveDateRangePreference() {
        userDefaults.set(dateRangeMode.rawValue, forKey: Self.dateRangeModeDefaultsKey)
        if dateRangeMode == .custom {
            userDefaults.set(startDate, forKey: Self.customStartDateDefaultsKey)
            userDefaults.set(endDate, forKey: Self.customEndDateDefaultsKey)
        }
    }

    func applyDateRangePreset() {
        let now = Date()
        switch dateRangeMode {
        case .lastThreeDays:
            endDate = now
            startDate = Self.mailCalendar.date(byAdding: .day, value: -2, to: now) ?? now
        case .lastMonth:
            endDate = now
            startDate = Self.mailCalendar.date(byAdding: .month, value: -1, to: now) ?? now
        case .lastThreeMonths:
            endDate = now
            startDate = Self.mailCalendar.date(byAdding: .month, value: -3, to: now) ?? now
        case .custom, .all:
            break
        }
    }

    func cancelScan() {
        scanCancellation?.cancel()
        scanTask?.cancel()
        amountPrefetchTask?.cancel()
        scanTask = nil
        activeScanID = nil
        scanCancellation = nil
        isScanning = false
        status = "已取消扫描"
        updateDateRangeChangedFlag()
    }

    var filteredResources: [InvoiceResource] {
        let query = filterText.trimmingCharacters(in: .whitespaces)
        return resources.filter { resource in
            if statusFilter != .all, statusBucket(for: resource) != statusFilter { return false }
            if let merchantFilter, resource.merchant != merchantFilter { return false }
            guard !query.isEmpty else { return true }
            if resource.subject.localizedCaseInsensitiveContains(query)
                || resource.from.localizedCaseInsensitiveContains(query)
                || resource.name.localizedCaseInsensitiveContains(query) {
                return true
            }
            if let amount = resource.amount {
                if amount.localizedCaseInsensitiveContains(query) { return true }
                if let value = Double(amount),
                   Self.money(value).localizedCaseInsensitiveContains(query) {
                    return true
                }
            }
            return false
        }
    }

    var hasActiveFilter: Bool {
        statusFilter != .all || merchantFilter != nil
            || !filterText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    func clearFilters() {
        statusFilter = .all
        merchantFilter = nil
        filterText = ""
    }

    /// 一个项目归到哪个状态档，直接复用列表上显示的那句文案，避免两处判断走偏。
    func statusBucket(for resource: InvoiceResource) -> StatusFilter {
        switch statusLabel(for: resource) {
        case "需打开", "需微信打开", "在微信中打开": return .web
        case "已下载", "文件已删除": return .saved
        case "失败": return .failed
        default: return .pending
        }
    }

    func count(for filter: StatusFilter) -> Int {
        guard filter != .all else { return resources.count }
        return resources.filter { statusBucket(for: $0) == filter }.count
    }

    /// 侧边栏商家列表，按项目数从多到少，只留前 6 个。
    var merchantSummaries: [MerchantSummary] {
        Dictionary(grouping: resources, by: \.merchant)
            .map { MerchantSummary(name: $0.key, initial: $0.value[0].merchantInitial, count: $0.value.count) }
            .sorted { ($0.count, $1.name) > ($1.count, $0.name) }
            .prefix(6)
            .map { $0 }
    }

    /// 列表标题：优先显示当前商家，否则显示状态档名。
    var listTitle: String {
        merchantFilter ?? statusFilter.label
    }

    var listSubtitle: String {
        let rows = filteredResources
        let total = rows.compactMap { $0.amount.flatMap(Double.init) }.reduce(0, +)
        return "\(rows.count) 项 · 合计 \(Self.money(total))"
    }

    static func money(_ value: Double) -> String {
        let normalized = abs(value) < 0.005 ? 0 : value
        let formatted = Self.currencyFormatter.string(from: NSNumber(value: abs(normalized))) ?? "0.00"
        return normalized < 0 ? "-¥\(formatted)" : "¥\(formatted)"
    }

    private static let currencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    /// 列表主结构：先按收件日分段，段内按邮件聚合，展开后把同一封邮件的其它文件跟在后面。
    var dayGroups: [DayGroup] {
        var groups: [DayGroup] = []
        var order: [String] = []
        var labelByKey: [String: String] = [:]
        var rowsByKey: [String: [InvoiceRow]] = [:]
        var invoiceCountByKey: [String: Int] = [:]
        var totalByKey: [String: Double] = [:]

        for group in resourceGroups {
            guard let primary = group.resources.first else { continue }
            let key = Self.dayKey(for: primary)
            if rowsByKey[key] == nil {
                order.append(key)
                labelByKey[key] = Self.dayLabel(for: primary)
            }

            func alternateRows(of resource: InvoiceResource) -> [InvoiceRow] {
                resource.alternates.map {
                    InvoiceRow(resource: $0, isChild: true, siblingCount: 1, alternateOf: resource)
                }
            }
            let children = alternateRows(of: primary) + group.resources.dropFirst().flatMap {
                [InvoiceRow(resource: $0, isChild: true, siblingCount: 1)] + alternateRows(of: $0)
            }
            rowsByKey[key, default: []].append(
                InvoiceRow(resource: primary, isChild: false, siblingCount: children.count + 1)
            )
            if expandedMailUIDs.contains(primary.uid) {
                rowsByKey[key, default: []].append(contentsOf: children)
            }
            invoiceCountByKey[key, default: 0] += group.resources.count
            totalByKey[key, default: 0] += group.resources
                .compactMap { $0.amount.flatMap(Double.init) }
                .reduce(0, +)
        }

        for key in order {
            let rows = rowsByKey[key] ?? []
            let count = invoiceCountByKey[key] ?? 0
            groups.append(
                DayGroup(
                    id: key,
                    label: labelByKey[key] ?? "未知日期",
                    meta: "\(count) 项 · \(Self.money(totalByKey[key] ?? 0))",
                    rows: rows
                )
            )
        }
        return groups
    }

    func toggleExpanded(_ uid: Int) {
        if expandedMailUIDs.contains(uid) {
            expandedMailUIDs.remove(uid)
        } else {
            expandedMailUIDs.insert(uid)
        }
    }

    private static func dayKey(for resource: InvoiceResource) -> String {
        guard let date = resource.receivedAt else { return "unknown" }
        return dayKeyFormatter.string(from: date)
    }

    private static let dayKeyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = MailDateRange.chinaTimeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func dayLabel(for resource: InvoiceResource) -> String {
        guard let date = resource.receivedAt else { return "未知日期" }
        let calendar = mailCalendar
        if calendar.isDateInToday(date) { return "今天" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return "未知日期" }
        let currentYear = calendar.component(.year, from: Date())
        return year == currentYear ? "\(month)月\(day)日" : "\(year)年\(month)月\(day)日"
    }

    static func clockLabel(for resource: InvoiceResource) -> String {
        guard let date = resource.receivedAt else { return "" }
        return clockFormatter.string(from: date)
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = MailDateRange.chinaTimeZone
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var resourceGroups: [ResourceGroup] {
        var resourcesByUID = Dictionary(grouping: filteredResources, by: \.uid)
        return filteredResources.compactMap { resource in
            resourcesByUID.removeValue(forKey: resource.uid).map { resources in
                let files = resources.filter(Self.isFileDownload)
                let web = resources.filter { $0.kind == .webEntry && Self.isDownloadable($0) }
                let rest = resources.filter { !Self.isFileDownload($0) && !web.contains($0) }
                return ResourceGroup(id: resource.uid, resources: files + web + rest)
            }
        }
    }

    // 待下载/已下载一律按侧边栏的状态档算，各处数字才对得上（下载后又删掉文件的算已下载）。
    var pendingDownloadCount: Int {
        count(for: .pending)
    }

    var filteredPendingCount: Int {
        filteredResources.filter { statusBucket(for: $0) == .pending }.count
    }

    var totalRecognizedAmount: Double {
        filteredResources.compactMap { $0.amount.flatMap(Double.init) }.reduce(0, +)
    }

    var pendingDownloadAmount: Double {
        filteredResources
            .filter { statusBucket(for: $0) == .pending }
            .compactMap { $0.amount.flatMap(Double.init) }
            .reduce(0, +)
    }

    var savedAmount: Double {
        filteredResources
            .filter { statusBucket(for: $0) == .saved }
            .compactMap { $0.amount.flatMap(Double.init) }
            .reduce(0, +)
    }

    var savedCount: Int {
        filteredResources.filter { statusBucket(for: $0) == .saved }.count
    }

    private static let rangeSummaryFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = MailDateRange.chinaTimeZone
        formatter.dateFormat = "yyyy年M月d日"
        return formatter
    }()

    /// 预设时间档对应的实际起止日期，显示在时间选择器旁边；自定义有日期选择器、全部无范围，都不显示。
    var dateRangeSummary: String? {
        switch dateRangeMode {
        case .custom, .all:
            return nil
        case .lastThreeDays, .lastMonth, .lastThreeMonths:
            return "\(Self.rangeSummaryFormatter.string(from: startDate)) 至 \(Self.rangeSummaryFormatter.string(from: endDate))"
        }
    }

    var visibleSelectedResources: [InvoiceResource] {
        filteredResources.filter { Self.isDownloadable($0) && selectedIDs.contains($0.id) }
    }

    var selectedVisibleCount: Int {
        visibleSelectedResources.count
    }

    var selectedAmountTotal: String? {
        let values = visibleSelectedResources.compactMap { $0.amount.flatMap(Double.init) }
        guard !values.isEmpty else { return nil }
        let total = values.reduce(0, +)
        let normalized = abs(total) < 0.005 ? 0 : total
        return String(format: "%.2f", normalized)
    }

    var selectedAmountDisplay: String? {
        let values = visibleSelectedResources.compactMap { $0.amount.flatMap(Double.init) }
        guard !values.isEmpty else { return nil }
        return Self.money(values.reduce(0, +))
    }

    var selectedAmountMissingCount: Int {
        visibleSelectedResources.filter { $0.amount.flatMap(Double.init) == nil }.count
    }

    var failedCount: Int {
        resources.filter { statusLabel(for: $0) == "失败" }.count
    }

    func retryFailed() {
        let ids = resources.compactMap { resource -> InvoiceResource.ID? in
            statusLabel(for: resource) == "失败" ? resource.id : nil
        }
        guard !ids.isEmpty else { return }
        download(orderedIDs: ids)
    }

    func selectAll() {
        selectedIDs = Set(filteredResources.filter(Self.isDownloadable).map(\.id))
    }

    func clearSelection() {
        selectedIDs = []
    }

    func clearVisibleSelection() {
        if hasActiveFilter {
            let visibleIDs = Set(filteredResources.map(\.id))
            selectedIDs.subtract(visibleIDs)
        } else {
            selectedIDs = []
        }
    }

    func isSelected(_ resource: InvoiceResource) -> Bool {
        selectedIDs.contains(resource.id)
    }

    func setSelected(_ resource: InvoiceResource, _ isSelected: Bool) {
        guard Self.isDownloadable(resource) else { return }
        if isSelected {
            selectedIDs.insert(resource.id)
        } else {
            selectedIDs.remove(resource.id)
        }
    }

    func toggleSelection(_ resource: InvoiceResource) {
        setSelected(resource, !isSelected(resource))
    }

    private func selectionTargets(for row: InvoiceRow) -> [InvoiceResource] {
        guard row.isSelectable else { return [] }
        if row.canExpand && !expandedMailUIDs.contains(row.resource.uid) {
            return filteredResources.filter {
                $0.uid == row.resource.uid && Self.isDownloadable($0)
            }
        }
        return Self.isDownloadable(row.resource) ? [row.resource] : []
    }

    func isRowSelected(_ row: InvoiceRow) -> Bool {
        let targets = selectionTargets(for: row)
        guard !targets.isEmpty else { return false }
        return targets.contains { selectedIDs.contains($0.id) }
    }

    func setRowSelected(_ row: InvoiceRow, _ isSelected: Bool) {
        let targets = selectionTargets(for: row)
        guard !targets.isEmpty else { return }
        for item in targets {
            if isSelected {
                selectedIDs.insert(item.id)
            } else {
                selectedIDs.remove(item.id)
            }
        }
    }

    func toggleSelection(for row: InvoiceRow) {
        setRowSelected(row, !isRowSelected(row))
    }

    func weChatMiniProgramURL(for resource: InvoiceResource) -> URL? {
        guard resource.kind == .webEntry else { return nil }
        return InvoiceDownloader.weChatMiniProgramURL(for: resource.url)
    }

    /// 直接用 Mac 微信打开小程序；未安装微信或拉起失败时返回 false。
    @discardableResult
    func openInWeChat(_ resource: InvoiceResource) -> Bool {
        guard let url = weChatMiniProgramURL(for: resource) else { return false }
        return openExternalURL(url)
    }

    func showWeChatPickup(_ resource: InvoiceResource) {
        weChatPickupResource = resource
    }

    /// 优先拉起 Mac 微信打开小程序，打不开时自动弹二维码/复制链接弹窗兜底。
    @discardableResult
    func openInWeChatOrShowPickup(_ resource: InvoiceResource) -> Bool {
        if openInWeChat(resource) { return true }
        guard resource.requiresWeChat || weChatMiniProgramURL(for: resource) != nil else { return false }
        weChatPickupResource = resource
        return true
    }

    @discardableResult
    func openFile(_ resource: InvoiceResource) -> Bool {
        guard let fileURL = savedFileURL(for: resource) else { return false }
        return openExternalURL(fileURL)
    }

    func revealInFinder(_ resource: InvoiceResource) {
        if let fileURL = savedFileURL(for: resource) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        } else if case .saved(let path) = resource.status {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    func openWebPage(_ resource: InvoiceResource) {
        if resource.requiresWeChat || weChatMiniProgramURL(for: resource) != nil {
            weChatPickupResource = resource
            return
        }
        guard let url = resource.url else { return }
        _ = openExternalURL(url)
    }

    func openWeChatURLInBrowser(_ resource: InvoiceResource) {
        guard let url = resource.url else { return }
        _ = openExternalURL(url)
    }

    func copyURL(_ resource: InvoiceResource) {
        guard let url = resource.url else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.absoluteString, forType: .string)
        status = "已复制链接"
    }

    func open(_ resource: InvoiceResource) {
        if openFile(resource) { return }
        if openInWeChatOrShowPickup(resource) { return }
        openWebPage(resource)
    }

    func downloadActionTitle(for resource: InvoiceResource) -> String {
        if weChatMiniProgramURL(for: resource) != nil { return "在微信中打开" }
        if resource.requiresWeChat { return "取票说明" }
        if savedFileURL(for: resource) != nil { return "打开" }
        if case .saved = resource.status { return "重新下载" }
        if case .failed = resource.status { return "重试" }
        return "下载"
    }

    func performDownloadAction(_ resource: InvoiceResource) {
        if openFile(resource) { return }
        if openInWeChatOrShowPickup(resource) { return }
        downloadOne(resource)
    }

    func downloadSelected() {
        let targets = visibleSelectedResources.map(\.id)
        guard !targets.isEmpty else {
            status = "请先选择要下载的发票"
            return
        }
        download(orderedIDs: targets)
    }

    func downloadPending() {
        let ids = resources
            .filter { statusBucket(for: $0) == .pending }
            .map(\.id)
        download(orderedIDs: ids)
    }

    func exportCSV() {
        let rows = filteredResources
        guard !rows.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "发票清单.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        var lines = ["日期,发件人,主题,名称,类型,金额,状态,文件路径"]
        for resource in rows {
            var path = ""
            if case .saved(let saved) = resource.status { path = saved }
            let date = resource.receivedAt.map { Self.exportDateFormatter.string(from: $0) } ?? resource.date
            lines.append(
                [date, resource.from, resource.subject, resource.name,
                 resource.kind.rawValue, resource.amount ?? "",
                 statusLabel(for: resource), path]
                    .map(Self.csvField)
                    .joined(separator: ",")
            )
        }

        do {
            // BOM 让 Excel 直接按 UTF-8 打开，中文不乱码。
            try ("\u{FEFF}" + lines.joined(separator: "\n")).write(to: url, atomically: true, encoding: .utf8)
            status = "已导出 \(rows.count) 条：\(url.lastPathComponent)"
        } catch {
            status = "导出失败：\(error.localizedDescription)"
        }
    }

    private static let exportDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = MailDateRange.chinaTimeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func csvField(_ value: String) -> String {
        let first = value.drop(while: { $0.isWhitespace }).first
        // 红字发票的负数金额是正经数字，不用防公式，否则表格里没法求和。
        let safe = Double(value) == nil && first.map { "=+-@".contains($0) } == true ? "'\(value)" : value
        return "\"\(safe.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    /// 长扫描/批量下载完成时，如果 app 不在前台，用 Dock 弹跳 + 提示音提醒（无需通知权限）。
    private func notifyCompletionIfBackground() {
        guard let app = NSApp, !app.isActive else { return }
        app.requestUserAttention(.informationalRequest)
        NSSound(named: "Glass")?.play()
    }

    func downloadOne(_ resource: InvoiceResource) {
        if openFile(resource) { return }
        if openInWeChatOrShowPickup(resource) { return }
        guard Self.isDownloadable(resource) else {
            openWebPage(resource)
            return
        }
        download(orderedIDs: [resource.id])
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    /// 下载某一行里非默认的格式选项（如同一封邮件里的 OFD/XML，而不是默认的 PDF）。
    func downloadAlternate(_ option: InvoiceResource, of group: InvoiceResource) {
        if openFile(option) { return }
        if openInWeChatOrShowPickup(option) { return }
        guard !isScanning else {
            status = "请等待扫描完成后再下载"
            return
        }
        guard Self.isDownloadable(option) else {
            openWebPage(option)
            return
        }
        guard !isDownloading else {
            status = Self.busyDownloadingMessage
            return
        }
        guard let groupIndex = resources.firstIndex(where: { $0.id == group.id }),
              let optionIndex = resources[groupIndex].alternates.firstIndex(where: { $0.id == option.id }) else {
            return
        }

        let previousStatus = resources[groupIndex].alternates[optionIndex].status
        isDownloading = true
        downloadCompleted = 0
        downloadTotal = 1
        status = "正在下载 0/1"
        resources[groupIndex].alternates[optionIndex].status = .downloading

        downloadTask = Task {
            var saved = 0
            do {
                let file = try await InvoiceDownloader.save(option, to: destinationFolder)
                savedAmountCache.removeValue(forKey: file.path)
                let amount = await amountFromSavedFile(file)
                guard let currentGroupIndex = resources.firstIndex(where: { $0.id == group.id }),
                      let currentOptionIndex = resources[currentGroupIndex].alternates.firstIndex(where: { $0.id == option.id }) else {
                    downloadTask = nil
                    isDownloading = false
                    return
                }
                resources[currentGroupIndex].alternates[currentOptionIndex].amount = amount
                    ?? resources[currentGroupIndex].alternates[currentOptionIndex].amount
                resources[currentGroupIndex].alternates[currentOptionIndex].status = .saved(file.path)
                rememberDownloaded(option, file: file)
                persistCurrentResults()
                saved = 1
                downloadCompleted = 1
                status = Task.isCancelled ? "已停止下载（已完成 1/1）" : "下载完成：成功 1/1"
            } catch {
                if Task.isCancelled || error is CancellationError {
                    if let currentGroupIndex = resources.firstIndex(where: { $0.id == group.id }),
                       let currentOptionIndex = resources[currentGroupIndex].alternates.firstIndex(where: { $0.id == option.id }) {
                        resources[currentGroupIndex].alternates[currentOptionIndex].status = previousStatus
                    }
                    status = "已停止下载（已完成 \(saved)/1）"
                } else {
                    let outcome = Self.stateAfterDownloadFailure(error)
                    if let currentGroupIndex = resources.firstIndex(where: { $0.id == group.id }),
                       let currentOptionIndex = resources[currentGroupIndex].alternates.firstIndex(where: { $0.id == option.id }) {
                        resources[currentGroupIndex].alternates[currentOptionIndex].status = outcome
                    }
                    downloadCompleted = 1
                    let needsBrowser = outcome == .idle
                    status = Self.downloadCompletionStatus(
                        saved: 0,
                        total: 1,
                        failed: needsBrowser ? 0 : 1,
                        needsBrowser: needsBrowser ? 1 : 0,
                        lastError: error.localizedDescription
                    )
                }
            }
            downloadTask = nil
            isDownloading = false
        }
    }

    private static let busyDownloadingMessage = "正在下载，请等这一批完成"

    private func download(orderedIDs: [InvoiceResource.ID]) {
        guard !isScanning else {
            status = "请等待扫描完成后再下载"
            return
        }
        guard !isDownloading else {
            status = Self.busyDownloadingMessage
            return
        }
        var seen = Set<InvoiceResource.ID>()
        let targets = orderedIDs.filter { id in
            guard seen.insert(id).inserted else { return false }
            return resources.first(where: { $0.id == id }).map(Self.isDownloadable) ?? false
        }
        guard !targets.isEmpty else {
            status = "没有可直接下载的发票文件，网页入口请点打开"
            return
        }
        isDownloading = true
        downloadCompleted = 0
        downloadTotal = targets.count
        status = "正在下载 0/\(targets.count)"

        downloadTask = Task {
            var saved = 0
            var failed = 0
            var needsBrowser = 0
            var lastError = ""
            for id in targets {
                if Task.isCancelled { break }
                guard let index = resources.firstIndex(where: { $0.id == id }) else { continue }
                if savedFileURL(for: resources[index]) != nil {
                    selectedIDs.remove(id)
                    saved += 1
                    downloadCompleted = saved + failed + needsBrowser
                    status = "正在下载 \(downloadCompleted)/\(targets.count)"
                    continue
                }
                let previousStatus = resources[index].status
                resources[index].status = .downloading
                let resource = resources[index]
                do {
                    let file = try await InvoiceDownloader.save(resource, to: destinationFolder)
                    rememberDownloaded(resource, file: file)
                    savedAmountCache.removeValue(forKey: file.path)
                    let amount = await amountFromSavedFile(file)
                    guard let currentIndex = resources.firstIndex(where: { $0.id == id }) else { continue }
                    resources[currentIndex].amount = amount ?? resources[currentIndex].amount
                    resources[currentIndex].status = .saved(file.path)
                    selectedIDs.remove(id)
                    saved += 1
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        if let currentIndex = resources.firstIndex(where: { $0.id == id }) {
                            resources[currentIndex].status = previousStatus
                        }
                        break
                    }
                    let outcome = Self.stateAfterDownloadFailure(error)
                    if let currentIndex = resources.firstIndex(where: { $0.id == id }) {
                        resources[currentIndex].status = outcome
                    }
                    if outcome == .idle {
                        needsBrowser += 1
                    } else {
                        lastError = error.localizedDescription
                        failed += 1
                    }
                }
                downloadCompleted = saved + failed + needsBrowser
                status = "正在下载 \(downloadCompleted)/\(targets.count)"
                if Task.isCancelled { break }
            }
            let wasCancelled = Task.isCancelled
            downloadTask = nil
            isDownloading = false
            persistCurrentResults()
            if wasCancelled {
                status = "已停止下载（已完成 \(saved)/\(targets.count)）"
            } else {
                status = Self.downloadCompletionStatus(
                    saved: saved,
                    total: targets.count,
                    failed: failed,
                    needsBrowser: needsBrowser,
                    lastError: lastError
                )
                notifyCompletionIfBackground()
            }
        }
    }

    private func selectedDateRange() -> MailDateRange {
        applyDateRangePreset()
        switch dateRangeMode {
        case .all:
            return MailDateRange()
        case .lastThreeDays, .lastMonth, .lastThreeMonths, .custom:
            return MailDateRange(start: startDate, end: endDate)
        }
    }

    private func startOfDay(_ date: Date) -> Date {
        Self.mailCalendar.startOfDay(for: date)
    }

    func applySavedDownloadHistory(to found: [InvoiceResource]) -> [InvoiceResource] {
        let downloads = savedDownloads()
        var restored = found
        var pathsNeedingAmount: [String] = []

        // 下载记录永久保留：文件被删了也标记 .saved，statusLabel 会显示"已下载过"，
        // 避免用户删完文件重扫又被当作"从没下载过"。
        func apply(to resource: inout InvoiceResource) {
            if let path = downloads[resource.persistentKey] {
                resource.status = .saved(path)
                // 这里只查内存缓存：解析 PDF/ZIP 金额要读盘、跑 PDFKit、甚至 fork unzip，
                // 而本方法在主线程、每个扫描进度快照都会调一次，同步解析会把界面卡死。
                if let cached = savedAmountCache[path] {
                    if let cached { resource.amount = cached }
                } else if FileManager.default.fileExists(atPath: path) {
                    pathsNeedingAmount.append(path)
                }
            }
            for index in resource.alternates.indices {
                apply(to: &resource.alternates[index])
            }
        }

        for index in restored.indices {
            apply(to: &restored[index])
        }
        backfillSavedAmounts(for: pathsNeedingAmount)
        return restored
    }

    /// 在后台解析已下载文件的金额，算完写进缓存再回主线程刷新列表。
    private func backfillSavedAmounts(for paths: [String]) {
        let pending = Set(paths).subtracting(amountBackfillInFlight)
        guard !pending.isEmpty else { return }
        amountBackfillInFlight.formUnion(pending)

        Task {
            let parsed = await Task.detached(priority: .utility) {
                pending.reduce(into: [String: String?]()) { result, path in
                    result[path] = InvoiceClassifier.amount(fromFileAt: URL(fileURLWithPath: path))
                }
            }.value
            savedAmountCache.merge(parsed) { _, new in new }
            amountBackfillInFlight.subtract(pending)
            applyCachedAmountsToCurrentResources()
        }
    }

    private func applyCachedAmountsToCurrentResources() {
        let downloads = savedDownloads()

        func apply(to resource: inout InvoiceResource) {
            if let path = downloads[resource.persistentKey],
               let cached = savedAmountCache[path],
               let cached {
                resource.amount = cached
            }
            for index in resource.alternates.indices {
                apply(to: &resource.alternates[index])
            }
        }

        for index in resources.indices {
            apply(to: &resources[index])
        }
    }

    func savedFileURL(for resource: InvoiceResource) -> URL? {
        guard case .saved(let path) = resource.status,
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    func statusLabel(for resource: InvoiceResource) -> String {
        if weChatMiniProgramURL(for: resource) != nil, savedFileURL(for: resource) == nil {
            return "在微信中打开"
        }
        if resource.requiresWeChat, savedFileURL(for: resource) == nil {
            return "需微信打开"
        }
        if resource.kind == .webEntry, resource.status == .idle {
            return "需打开"
        }
        if case .saved = resource.status, savedFileURL(for: resource) == nil {
            return "文件已删除"
        }
        return resource.status.label
    }

    private func isPreviouslyDownloaded(_ resource: InvoiceResource) -> Bool {
        if case .saved = resource.status { return true }
        return false
    }

    private func rememberDownloaded(_ resource: InvoiceResource, file: URL) {
        var downloads = savedDownloads()
        downloads[resource.persistentKey] = file.path
        saveDownloads(downloads)
    }

    /// 解析 PDF/ZIP 要读盘、跑 PDFKit、fork unzip，放后台做，别卡住界面。
    private func amountFromSavedFile(_ file: URL) async -> String? {
        if let cached = savedAmountCache[file.path] { return cached }
        let amount = await Task.detached(priority: .userInitiated) {
            InvoiceClassifier.amount(fromFileAt: file)
        }.value
        savedAmountCache[file.path] = amount
        return amount
    }

    private func savedDownloads() -> [String: String] {
        userDefaults
            .dictionary(forKey: Self.savedDownloadsDefaultsKey)?
            .compactMapValues { $0 as? String } ?? [:]
    }

    private func saveDownloads(_ downloads: [String: String]) {
        userDefaults.set(downloads, forKey: Self.savedDownloadsDefaultsKey)
    }

    func persistCurrentResults() {
        guard let key = cachedResultsKey() else { return }
        let cached = resources.map(CachedInvoiceResource.init)
        guard let data = try? JSONEncoder().encode(cached) else { return }
        userDefaults.set(data, forKey: key)
    }

    private func restoreCachedResults() {
        guard let key = cachedResultsKey(),
              let data = userDefaults.data(forKey: key),
              let cached = try? JSONDecoder().decode([CachedInvoiceResource].self, from: data) else {
            return
        }
        let raw = cached.compactMap(\.resource)
        resources = applySavedDownloadHistory(to: InvoiceResourceNormalizer.normalize(raw))
        if !resources.isEmpty {
            lastScannedRange = currentDateRangeSnapshot()
            dateRangeChangedSinceLastScan = false
        }
    }

    private func cachedResultsKey() -> String? {
        let account = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !account.isEmpty else { return nil }
        return Self.cachedResultsDefaultsKeyPrefix + account
    }

    private func currentCredentials() -> MailCredentials {
        MailCredentials(
            email: email.trimmingCharacters(in: .whitespacesAndNewlines),
            authCode: authCode.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    static func isDownloadable(_ resource: InvoiceResource) -> Bool {
        guard !resource.requiresWeChat,
              !(resource.kind == .webEntry && InvoiceDownloader.weChatMiniProgramURL(for: resource.url) != nil) else {
            return false
        }
        return isFileDownload(resource) || resource.kind == .webEntry
    }

    /// 网页打不开文件时回到「需打开」，不要记成失败。其它错误仍是失败。
    static func stateAfterDownloadFailure(_ error: Error) -> DownloadState {
        if let downloadError = error as? DownloadError, downloadError == .webEntryNeedsBrowser {
            return .idle
        }
        return .failed(error.localizedDescription)
    }

    static func downloadCompletionStatus(
        saved: Int,
        total: Int,
        failed: Int,
        needsBrowser: Int,
        lastError: String
    ) -> String {
        if failed == 0, needsBrowser == 0 {
            return "下载完成：成功 \(saved)/\(total)"
        }
        if failed == 0 {
            return "下载完成：成功 \(saved)/\(total)，\(needsBrowser) 项需打开"
        }
        if needsBrowser == 0 {
            return "下载完成：成功 \(saved)/\(total)，失败 \(failed)：\(lastError)"
        }
        return "下载完成：成功 \(saved)/\(total)，失败 \(failed)，\(needsBrowser) 项需打开：\(lastError)"
    }

    private static func isFileDownload(_ resource: InvoiceResource) -> Bool {
        guard !resource.requiresWeChat,
              !(resource.kind == .webEntry && InvoiceDownloader.weChatMiniProgramURL(for: resource.url) != nil) else {
            return false
        }
        return resource.kind == .pdfAttachment
            || resource.kind == .fileAttachment
            || resource.kind == .invoiceLink
            || resource.kind == .archiveLink
    }
}

private struct CachedInvoiceResource: Codable {
    let uid: Int
    let subject: String
    let from: String
    let date: String
    let receivedAt: Date?
    let kind: String
    let name: String
    let amount: String?
    let url: URL?
    let contentHash: String?
    let alternates: [CachedInvoiceResource]

    init(_ resource: InvoiceResource) {
        uid = resource.uid
        subject = resource.subject
        from = resource.from
        date = resource.date
        receivedAt = resource.receivedAt
        kind = resource.kind.rawValue
        name = resource.name
        amount = resource.amount
        url = resource.url
        contentHash = resource.resolvedContentHash
        alternates = resource.alternates.map(CachedInvoiceResource.init)
    }

    var resource: InvoiceResource? {
        guard let kind = InvoiceResourceKind(rawValue: kind) else { return nil }
        return InvoiceResource(
            uid: uid,
            subject: subject,
            from: from,
            date: date,
            receivedAt: receivedAt,
            kind: kind,
            name: name,
            amount: amount,
            url: url,
            attachmentData: nil,
            contentHash: contentHash,
            alternates: alternates.compactMap(\.resource)
        )
    }
}

private enum CredentialsLoadResult: Sendable {
    case success(MailCredentials)
    case notFound
    case failure(String)
}
