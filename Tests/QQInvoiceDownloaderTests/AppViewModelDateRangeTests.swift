import AppKit
import Foundation
import XCTest
@testable import QQInvoiceDownloader
import QQInvoiceDownloaderCore

@MainActor
final class AppViewModelDateRangeTests: XCTestCase {
    func testOldWeChatCacheRestoresAsUnselectableManualEntry() throws {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        // 写入旧版本的原始格式，避免构造器先纠正分类而掩盖迁移问题。
        let cache = """
        [{"uid":90,"subject":"示例发票","from":"示例发票服务平台","date":"",
          "kind":"发票链接","name":"点击下载 PDF 文件","amount":"500.00",
          "url":"https://wxmpurl.cn/test-invoice","alternates":[]}]
        """
        defaults.set(Data(cache.utf8), forKey: "cachedScanResults.v1.test@qq.com")
        let model = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        model.email = "test@qq.com"
        model.authCode = "test"
        XCTAssertTrue(model.login())
        let resource = try XCTUnwrap(model.resources.first)
        XCTAssertTrue(resource.requiresWeChat)
        XCTAssertEqual(resource.amount, "500.00")
        XCTAssertEqual(model.statusLabel(for: resource), "在微信中打开")
        XCTAssertEqual(model.downloadActionTitle(for: resource), "在微信中打开")
        XCTAssertEqual(model.count(for: .web), 1)
        XCTAssertEqual(model.pendingDownloadCount, 0)
        XCTAssertEqual(model.failedCount, 0)
        model.mergeScanResults([resource])
        XCTAssertTrue(model.selectedIDs.isEmpty)
        model.selectAll()
        model.setSelected(resource, true)
        XCTAssertTrue(model.selectedIDs.isEmpty)
        model.downloadPending()
        XCTAssertFalse(model.isDownloading)
        model.selectedIDs = [resource.id] // 防御旧勾选/过期界面状态。
        model.downloadSelected()
        XCTAssertFalse(model.isDownloading)
    }

    func testLoginRequiresCredentials() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)

        XCTAssertFalse(viewModel.login())
        XCTAssertFalse(viewModel.isLoggedIn)
        XCTAssertEqual(viewModel.status, "请先填邮箱和 IMAP 授权码")
    }

    func testRememberPasswordControlsKeychainStorage() throws {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CredentialsStore(service: "com.yunxin.qq-invoice-tests.\(UUID().uuidString)")
        defer { try? store.delete() }
        let viewModel = AppViewModel(userDefaults: defaults, credentialsStore: store)
        viewModel.email = "user@qq.com"
        viewModel.authCode = "test-auth-code"

        viewModel.rememberPassword = true
        XCTAssertTrue(viewModel.login())
        XCTAssertEqual(try store.load(), MailCredentials(email: "user@qq.com", authCode: "test-auth-code"))

        viewModel.rememberPassword = false
        XCTAssertTrue(viewModel.login())
        XCTAssertNil(try store.load())
    }

    func testInitialRestoreDoesNotAutomaticallyReadDesktopCredentialFile() async {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CredentialsStore(service: "com.yunxin.qq-invoice-tests.\(UUID().uuidString)")
        defer { try? store.delete() }
        let viewModel = AppViewModel(userDefaults: defaults, credentialsStore: store)

        viewModel.startInitialScanIfNeeded()
        for _ in 0..<100 where viewModel.status == "正在恢复登录信息" {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertFalse(viewModel.isLoggedIn)
        XCTAssertTrue(viewModel.email.isEmpty)
        XCTAssertTrue(viewModel.authCode.isEmpty)
        XCTAssertEqual(viewModel.status, "请导入授权码文件或填写授权码登录")
    }

    func testImportsCredentialsFromUserSelectedFile() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("qq-credentials-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: file) }
        try "邮箱：selected@qq.com\n授权码：selected-code\n".write(
            to: file,
            atomically: true,
            encoding: .utf8
        )
        let viewModel = AppViewModel(loadDefaultCredentials: false)

        XCTAssertTrue(viewModel.importCredentials(from: file))
        XCTAssertEqual(viewModel.email, "selected@qq.com")
        XCTAssertEqual(viewModel.authCode, "selected-code")
        XCTAssertEqual(viewModel.status, "已导入授权码文件")
    }

    func testLoginMasksEmailForMainPage() {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        viewModel.email = "1234567@qq.com"
        viewModel.authCode = "abc123"

        XCTAssertTrue(viewModel.login())
        XCTAssertTrue(viewModel.isLoggedIn)
        XCTAssertEqual(viewModel.status, "账号已保存，扫描时验证授权码")
        XCTAssertEqual(viewModel.maskedEmail, "123***@qq.com")
        XCTAssertTrue(defaults.bool(forKey: AppViewModel.hasLoggedInDefaultsKey))

        viewModel.switchAccount()
        XCTAssertFalse(viewModel.isLoggedIn)
        XCTAssertFalse(defaults.bool(forKey: AppViewModel.hasLoggedInDefaultsKey))
        XCTAssertTrue(viewModel.email.isEmpty)
        XCTAssertTrue(viewModel.authCode.isEmpty)
    }

    func testManualDateEditSwitchesPresetToCustom() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        viewModel.dateRangeMode = .lastThreeDays

        let edited = Date(timeIntervalSince1970: 1_700_000_000)
        viewModel.userSetStartDate(edited)

        XCTAssertEqual(viewModel.dateRangeMode, .custom)
        XCTAssertEqual(viewModel.startDate, edited)
        // 切到 custom 后再跑 preset 逻辑，手动改的日期不能被冲掉。
        viewModel.applyDateRangePreset()
        XCTAssertEqual(viewModel.startDate, edited)
    }

    func testRecentThreeDaysCoversThreeInclusiveCalendarDays() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        viewModel.dateRangeMode = .lastThreeDays

        viewModel.applyDateRangePreset()

        let calendar = MailDateRange.chinaCalendar
        let start = calendar.startOfDay(for: viewModel.startDate)
        let end = calendar.startOfDay(for: viewModel.endDate)
        XCTAssertEqual(calendar.dateComponents([.day], from: start, to: end).day, 2)
    }

    func testSelectedAmountTotalSumsOnlySelectedRows() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let first = InvoiceResource(
            uid: 1, subject: "发票A", from: "", date: "", kind: .pdfAttachment,
            name: "a.pdf", amount: "47.80", url: nil, attachmentData: Data()
        )
        let second = InvoiceResource(
            uid: 2, subject: "发票B", from: "", date: "", kind: .pdfAttachment,
            name: "b.pdf", amount: "100.20", url: nil, attachmentData: Data()
        )
        let third = InvoiceResource(
            uid: 3, subject: "发票C", from: "", date: "", kind: .pdfAttachment,
            name: "c.pdf", amount: "999.99", url: nil, attachmentData: Data()
        )
        viewModel.resources = [first, second, third]
        viewModel.selectedIDs = [first.id, second.id]

        XCTAssertEqual(viewModel.selectedAmountTotal, "148.00")
    }

    func testSelectedAmountTracksItemsThatNeedConfirmation() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let recognized = InvoiceResource(
            uid: 1, subject: "发票A", from: "", date: "", kind: .pdfAttachment,
            name: "a.pdf", amount: "47.80", url: nil, attachmentData: Data()
        )
        let unknown = InvoiceResource(
            uid: 2, subject: "发票B", from: "", date: "", kind: .archiveLink,
            name: "b.zip", amount: nil, url: URL(string: "https://example.com/b.zip"), attachmentData: nil
        )
        viewModel.resources = [recognized, unknown]
        viewModel.selectedIDs = [recognized.id, unknown.id]

        XCTAssertEqual(viewModel.selectedAmountTotal, "47.80")
        XCTAssertEqual(viewModel.selectedAmountMissingCount, 1)
    }

    func testCSVFieldNeutralizesSpreadsheetFormula() {
        XCTAssertEqual(AppViewModel.csvField("=HYPERLINK(\"https://example.com\")"), "\"'=HYPERLINK(\"\"https://example.com\"\")\"")
        XCTAssertEqual(AppViewModel.csvField("普通发票"), "\"普通发票\"")
    }

    func testDownloadDoesNotStartWhileScanning() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let resource = InvoiceResource(
            uid: 1,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .pdfAttachment,
            name: "invoice.pdf",
            url: nil,
            attachmentData: Data("%PDF-test".utf8)
        )
        viewModel.resources = [resource]
        viewModel.isScanning = true

        viewModel.downloadOne(resource)

        XCTAssertFalse(viewModel.isDownloading)
        XCTAssertEqual(viewModel.resources.first?.status, .idle)
    }

    func testSuccessfulSelectedDownloadClearsItsCheckmark() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        viewModel.destinationFolder = folder
        let resource = InvoiceResource(
            uid: 1,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .pdfAttachment,
            name: "invoice.pdf",
            url: nil,
            attachmentData: Data("%PDF-test".utf8)
        )
        viewModel.resources = [resource]
        viewModel.selectedIDs = [resource.id]

        viewModel.downloadSelected()
        while viewModel.isDownloading {
            await Task.yield()
        }

        XCTAssertTrue(viewModel.selectedIDs.isEmpty)
        XCTAssertEqual(viewModel.statusLabel(for: viewModel.resources[0]), "已下载")
    }

    func testScanDoesNotStartWhileDownloading() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let resource = InvoiceResource(
            uid: 1,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .pdfAttachment,
            name: "invoice.pdf",
            url: nil,
            attachmentData: Data("%PDF-test".utf8)
        )
        viewModel.email = "test@qq.com"
        viewModel.authCode = "auth-code"
        viewModel.isLoggedIn = true
        viewModel.isDownloading = true
        viewModel.resources = [resource]
        defer { viewModel.cancelScan() }

        viewModel.scan()

        XCTAssertFalse(viewModel.isScanning)
        XCTAssertEqual(viewModel.resources.map(\.id), [resource.id])
    }

    func testCustomEndDateSurvivesReapplyingPreset() {
        let viewModel = AppViewModel()
        viewModel.dateRangeMode = .custom
        let customEnd = Date(timeIntervalSince1970: 1_700_000_000)
        viewModel.endDate = customEnd

        // Regression: scan()/selectedDateRange() call applyDateRangePreset() again,
        // which used to reset endDate to "now" even in .custom mode.
        viewModel.applyDateRangePreset()

        XCTAssertEqual(viewModel.endDate, customEnd)
    }

    func testSavedDownloadActionFallsBackWhenFileIsMissing() throws {
        let viewModel = AppViewModel()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = folder.appendingPathComponent("invoice.pdf")
        try Data("%PDF-test".utf8).write(to: file)
        let resource = InvoiceResource(
            uid: 1,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .pdfAttachment,
            name: "invoice.pdf",
            url: nil,
            attachmentData: Data("%PDF-test".utf8),
            status: .saved(file.path)
        )

        XCTAssertEqual(viewModel.downloadActionTitle(for: resource), "打开")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(viewModel.downloadActionTitle(for: resource), "重新下载")
    }

    func testSavedDownloadHistoryKeepsRecordWhenFileDeleted() throws {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = AppViewModel(userDefaults: defaults)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = folder.appendingPathComponent("invoice.pdf")
        try Data("%PDF-test".utf8).write(to: file)
        let resource = InvoiceResource(
            uid: 2,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .pdfAttachment,
            name: "invoice.pdf",
            url: nil,
            attachmentData: Data("%PDF-test".utf8)
        )
        defaults.set([resource.persistentKey: file.path], forKey: AppViewModel.savedDownloadsDefaultsKey)

        let existing = viewModel.applySavedDownloadHistory(to: [resource]).first
        XCTAssertEqual(existing?.status, .saved(file.path))
        XCTAssertEqual(viewModel.statusLabel(for: existing!), "已下载")

        // 文件删除后下载记录仍保留，并明确提示可以重新下载。
        try FileManager.default.removeItem(at: file)
        let deleted = viewModel.applySavedDownloadHistory(to: [resource]).first
        XCTAssertEqual(deleted?.status, .saved(file.path))
        XCTAssertEqual(viewModel.statusLabel(for: deleted!), "文件已删除")
        XCTAssertEqual(viewModel.downloadActionTitle(for: deleted!), "重新下载")
    }

    func testScanAutoSelectsOnlyResourcesNeverDownloadedBefore() throws {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let existingFile = folder.appendingPathComponent("existing.pdf")
        try Data("%PDF-test".utf8).write(to: existingFile)
        var missing = makeResource(uid: 20, name: "missing.pdf")
        missing.attachmentData = Data("%PDF-missing".utf8)
        var existing = makeResource(uid: 21, name: "existing.pdf")
        existing.attachmentData = Data("%PDF-existing".utf8)
        var neverDownloaded = makeResource(uid: 22, name: "new.pdf")
        neverDownloaded.attachmentData = Data("%PDF-new".utf8)
        defaults.set(
            [
                missing.persistentKey: folder.appendingPathComponent("deleted.pdf").path,
                existing.persistentKey: existingFile.path,
            ],
            forKey: AppViewModel.savedDownloadsDefaultsKey
        )

        viewModel.mergeScanResults([missing, existing, neverDownloaded])

        XCTAssertEqual(viewModel.selectedIDs, Set([neverDownloaded.id]))
        XCTAssertEqual(viewModel.statusLabel(for: viewModel.resources[0]), "文件已删除")
        XCTAssertEqual(viewModel.statusLabel(for: viewModel.resources[1]), "已下载")
    }

    func testDownloadedResourcesRemainVisibleInMainList() throws {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let savedFile = folder.appendingPathComponent("saved.pdf")
        try Data("%PDF-test".utf8).write(to: savedFile)
        let pending = makeResource(uid: 10, name: "pending.pdf")
        let downloaded = makeResource(uid: 12, name: "saved.pdf", status: .saved(savedFile.path))
        viewModel.resources = [pending, downloaded]

        XCTAssertEqual(viewModel.pendingDownloadCount, 1)
        viewModel.resources[0].status = .saved(savedFile.path)

        XCTAssertEqual(viewModel.pendingDownloadCount, 0)
        XCTAssertEqual(viewModel.filteredResources.map(\.id), [pending.id, downloaded.id])
        XCTAssertEqual(viewModel.statusLabel(for: viewModel.resources[0]), "已下载")
    }

    func testGroupsResourcesFromTheSameEmailForDisplay() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let webEntry = InvoiceResource(
            uid: 30,
            subject: "发票已开具",
            from: "",
            date: "",
            kind: .webEntry,
            name: "发票详情",
            url: URL(string: "https://example.com/invoice/detail"),
            attachmentData: nil
        )
        let directDownload = makeResource(uid: 30, name: "invoice.pdf")
        let otherMail = makeResource(uid: 31, name: "other.pdf")
        viewModel.resources = [webEntry, directDownload, otherMail]

        XCTAssertEqual(viewModel.resourceGroups.map { $0.resources.count }, [2, 1])
        XCTAssertEqual(viewModel.resourceGroups[0].resources.map(\.id), [directDownload.id, webEntry.id])
        XCTAssertEqual(viewModel.resourceGroups[1].resources.map(\.id), [otherMail.id])
        XCTAssertEqual(viewModel.statusLabel(for: webEntry), "需打开")
    }

    func testWebEntryWithoutAFileStaysNeedsOpenInsteadOfFailed() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        var resource = InvoiceResource(
            uid: 32,
            subject: "发票已开具",
            from: "",
            date: "",
            kind: .webEntry,
            name: "查看发票",
            url: URL(string: "https://fp.example.com/detail"),
            attachmentData: nil
        )

        resource.status = AppViewModel.stateAfterDownloadFailure(DownloadError.webEntryNeedsBrowser)
        XCTAssertEqual(resource.status, .idle)
        XCTAssertEqual(viewModel.statusLabel(for: resource), "需打开")
        XCTAssertEqual(
            AppViewModel.downloadCompletionStatus(saved: 0, total: 1, failed: 0, needsBrowser: 1, lastError: ""),
            "下载完成：成功 0/1，1 项需打开"
        )

        guard case .failed = AppViewModel.stateAfterDownloadFailure(DownloadError.httpStatus(404)) else {
            return XCTFail("服务器错误仍应记为失败")
        }
    }

    func testWeChatInvoiceShortLinkOpensInWeChatInsteadOfFailing() throws {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let resource = InvoiceResource(
            uid: 33,
            subject: "示例发票",
            from: "示例发票服务平台 <invoice@example.com>",
            date: "",
            kind: .invoiceLink,
            name: "点击下载PDF文件",
            amount: "1698.44",
            url: URL(string: "https://wxmpurl.cn/testTicket01"),
            attachmentData: nil,
            status: .failed("链接没有直接返回 PDF/OFD，可先在浏览器打开")
        )
        viewModel.resources = [resource]

        XCTAssertFalse(AppViewModel.isDownloadable(resource))
        XCTAssertEqual(viewModel.statusLabel(for: resource), "在微信中打开")
        XCTAssertEqual(viewModel.statusBucket(for: resource), .web)
        XCTAssertEqual(viewModel.downloadActionTitle(for: resource), "在微信中打开")
        XCTAssertEqual(viewModel.count(for: .failed), 0)
        XCTAssertEqual(viewModel.count(for: .web), 1)
        XCTAssertEqual(
            viewModel.weChatMiniProgramURL(for: resource)?.absoluteString,
            "weixin://dl/business/?t=testTicket01"
        )
    }

    func testDateRangeSummaryShowsDatesForPresetsOnly() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)

        viewModel.setDateRangeMode(.lastThreeDays)
        let summary = viewModel.dateRangeSummary
        XCTAssertNotNil(summary)
        XCTAssertTrue(summary!.contains("年"))
        XCTAssertTrue(summary!.contains("至"))

        viewModel.setDateRangeMode(.custom)
        XCTAssertNil(viewModel.dateRangeSummary)
        viewModel.setDateRangeMode(.all)
        XCTAssertNil(viewModel.dateRangeSummary)
    }

    func testDateRangeAndDestinationPersistAcrossLaunches() {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = Date(timeIntervalSince1970: 1_700_086_400)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("invoice-folder", isDirectory: true)

        first.setDateRangeMode(.custom)
        first.userSetStartDate(start)
        first.userSetEndDate(end)
        first.setDestinationFolder(folder)

        let restored = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        XCTAssertEqual(restored.dateRangeMode, .custom)
        XCTAssertEqual(restored.startDate, start)
        XCTAssertEqual(restored.endDate, end)
        XCTAssertEqual(restored.destinationFolder, folder)
    }

    func testLastScanResultsRestoreForTheSameAccountWithoutCachingPDFBytes() {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let resource = InvoiceResource(
            uid: 21,
            subject: "电子发票",
            from: "商家 <invoice@example.com>",
            date: "",
            receivedAt: Date(timeIntervalSince1970: 1_700_000_000),
            kind: .invoiceLink,
            name: "invoice.pdf",
            amount: "88.00",
            url: URL(string: "https://example.com/invoice.pdf"),
            attachmentData: Data("%PDF-large-payload".utf8)
        )
        let first = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        first.email = "first@qq.com"
        first.authCode = "auth"
        XCTAssertTrue(first.login())
        first.resources = [resource]
        first.persistCurrentResults()

        let restored = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        restored.email = "first@qq.com"
        restored.authCode = "auth"
        XCTAssertTrue(restored.login())
        XCTAssertEqual(restored.resources.count, 1)
        XCTAssertEqual(restored.resources.first?.subject, resource.subject)
        XCTAssertEqual(restored.resources.first?.amount, "88.00")
        XCTAssertEqual(restored.resources.first?.url, resource.url)
        XCTAssertNil(restored.resources.first?.attachmentData)

        let otherAccount = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        otherAccount.email = "other@qq.com"
        otherAccount.authCode = "auth"
        XCTAssertTrue(otherAccount.login())
        XCTAssertTrue(otherAccount.resources.isEmpty)
    }

    func testCachedPDFAttachmentKeepsDownloadedStateWithoutCachingPDFBytes() throws {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("saved-\(UUID().uuidString).pdf")
        try Data("%PDF-saved".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let resource = InvoiceResource(
            uid: 22,
            subject: "电子发票",
            from: "invoice@example.com",
            date: "",
            kind: .pdfAttachment,
            name: "invoice.pdf",
            amount: "88.00",
            url: nil,
            attachmentData: Data("%PDF-original".utf8)
        )
        defaults.set([resource.persistentKey: file.path], forKey: AppViewModel.savedDownloadsDefaultsKey)

        let first = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        first.email = "first@qq.com"
        first.resources = [resource]
        first.persistCurrentResults()

        let restored = AppViewModel(userDefaults: defaults, loadDefaultCredentials: false)
        restored.email = "first@qq.com"
        restored.authCode = "auth"
        XCTAssertTrue(restored.login())

        XCTAssertNil(restored.resources.first?.attachmentData)
        XCTAssertEqual(restored.resources.first?.persistentKey, resource.persistentKey)
        XCTAssertEqual(restored.resources.first?.status, .saved(file.path))
    }

    func testSidebarFiltersNarrowTheList() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let pending = makeResource(uid: 40, name: "a.pdf", data: Data("%PDF-a".utf8))
        var saved = makeResource(uid: 41, name: "b.pdf", data: Data("%PDF-b".utf8))
        saved.status = .saved("/tmp/该文件不存在-\(UUID().uuidString).pdf")
        var web = makeResource(uid: 42, name: "c.pdf", data: Data("%PDF-c".utf8))
        web.kind = .webEntry
        web.from = "携程商旅 <fp@ctrip.com>"
        viewModel.resources = [pending, saved, web]

        XCTAssertEqual(viewModel.count(for: .all), 3)
        XCTAssertEqual(viewModel.count(for: .pending), 1)
        // 文件被删掉也算下载过，归到"已下载"档，不能又被当成没下过。
        XCTAssertEqual(viewModel.count(for: .saved), 1)
        XCTAssertEqual(viewModel.count(for: .web), 1)

        viewModel.statusFilter = .web
        XCTAssertEqual(viewModel.filteredResources.map(\.id), [web.id])

        viewModel.statusFilter = .all
        viewModel.merchantFilter = "携程商旅"
        XCTAssertEqual(viewModel.filteredResources.map(\.id), [web.id])

        XCTAssertTrue(viewModel.hasActiveFilter)
        viewModel.clearFilters()
        XCTAssertEqual(viewModel.filteredResources.count, 3)
    }

    func testDeletedDownloadsCountAsDoneNotPending() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        viewModel.resources = [
            makeResource(uid: 1, name: "deleted.pdf", status: .saved("/nonexistent/deleted.pdf")),
            makeResource(uid: 2, name: "new.pdf")
        ]
        XCTAssertEqual(viewModel.pendingDownloadCount, viewModel.count(for: .pending))
        XCTAssertEqual(viewModel.savedCount, viewModel.count(for: .saved))

        viewModel.statusFilter = .saved
        XCTAssertEqual(viewModel.pendingDownloadCount, 1)
        XCTAssertEqual(viewModel.filteredPendingCount, 0)
    }

    func testDownloadPendingLeavesDeletedFilesAlone() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        viewModel.resources = [makeResource(uid: 1, name: "deleted.pdf", status: .saved("/nonexistent/deleted.pdf"))]

        viewModel.downloadPending()

        XCTAssertFalse(viewModel.isDownloading)
    }

    func testSecondDownloadDoesNotStartWhileOneIsRunning() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        var group = makeResource(uid: 1, name: "a.pdf")
        let option = makeResource(uid: 1, name: "a.ofd", data: Data("%PDF-other".utf8))
        group.alternates = [option]
        viewModel.resources = [group]
        viewModel.isDownloading = true

        viewModel.downloadOne(group)
        XCTAssertEqual(viewModel.status, "正在下载，请等这一批完成")
        viewModel.status = ""
        viewModel.downloadAlternate(option, of: group)
        XCTAssertEqual(viewModel.status, "正在下载，请等这一批完成")
        XCTAssertEqual(viewModel.resources[0].alternates[0].status, .idle)
    }

    func testExpandingMailShowsOtherFormatsOfEveryInvoiceInIt() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        var first = makeResource(uid: 60, name: "1.pdf", data: Data("%PDF-1".utf8))
        var second = makeResource(uid: 60, name: "2.pdf", data: Data("%PDF-2".utf8))
        let firstOFD = makeResource(uid: 60, name: "1.ofd", data: Data("ofd1".utf8))
        let secondOFD = makeResource(uid: 60, name: "2.ofd", data: Data("ofd2".utf8))
        first.alternates = [firstOFD]
        second.alternates = [secondOFD]
        viewModel.resources = [first, second]
        viewModel.toggleExpanded(60)

        let rows = viewModel.dayGroups[0].rows
        XCTAssertEqual(rows.map(\.id), [first.id, firstOFD.id, second.id, secondOFD.id])
        XCTAssertEqual(rows.last?.alternateOf?.id, second.id)
    }

    func testNegativeAmountStaysANumberInCSV() {
        XCTAssertEqual(AppViewModel.csvField("-128.00"), "\"-128.00\"")
    }

    func testDayGroupsExpandAlternatesUnderTheirOwnMail() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let alternate = InvoiceResource(
            uid: 50, subject: "电子发票", from: "腾讯云 <inv@tencent.com>", date: "",
            receivedAt: Date(), kind: .invoiceLink, name: "发票OFD",
            url: URL(string: "https://example.com/invoice.ofd"), attachmentData: nil
        )
        let primary = InvoiceResource(
            uid: 50, subject: "电子发票", from: "腾讯云 <inv@tencent.com>", date: "",
            receivedAt: Date(), kind: .invoiceLink, name: "发票PDF", amount: "599.00",
            url: URL(string: "https://example.com/invoice.pdf"), attachmentData: nil,
            alternates: [alternate]
        )
        viewModel.resources = [primary]

        let collapsed = viewModel.dayGroups
        XCTAssertEqual(collapsed.map(\.label), ["今天"])
        XCTAssertEqual(collapsed[0].meta, "1 项 · ¥599.00")
        XCTAssertEqual(collapsed[0].rows.count, 1)
        XCTAssertTrue(collapsed[0].rows[0].canExpand)

        viewModel.toggleExpanded(50)
        let expanded = viewModel.dayGroups[0].rows
        XCTAssertEqual(expanded.map(\.id), [primary.id, alternate.id])
        // 其它格式那行不能进多选：多选是按顶层 id 取项的。
        XCTAssertFalse(expanded[1].isSelectable)
        XCTAssertEqual(expanded[1].alternateOf?.id, primary.id)
    }

    func testFriendlyScanErrorMessageTranslatesRawIMAPResponses() {
        XCTAssertEqual(
            AppViewModel.friendlyScanErrorMessage(
                IMAPError.commandFailed("A0002 NO Login fail. Please enter your authorization code to login.")
            ),
            "QQ 邮箱授权码不对或已失效，请重新获取授权码登录"
        )
        XCTAssertEqual(
            AppViewModel.friendlyScanErrorMessage(IMAPError.connectionFailed("网络似乎已断开")),
            "连不上 QQ 邮箱，请检查网络后重试（网络似乎已断开）"
        )
    }

    func testIntermediateScanSnapshotKeepsResourcesNotYetRescanned() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let cached = makeResource(uid: 1, name: "cached.pdf", data: Data("%PDF-cached".utf8))
        let freshlyScanned = makeResource(uid: 2, name: "fresh.pdf", data: Data("%PDF-fresh".utf8))
        viewModel.resources = [cached]

        // 扫描途中的快照只包含已扫到的邮件，旧项目要留住，否则列表会先"清空"再长回来。
        viewModel.mergeScanResults([freshlyScanned], isFinal: false)
        XCTAssertEqual(
            Set(viewModel.resources.map(\.persistentKey)),
            Set([cached.persistentKey, freshlyScanned.persistentKey])
        )

        // 最终结果是完整的，此时才允许把不在范围内的旧项目清掉。
        viewModel.mergeScanResults([freshlyScanned])
        XCTAssertEqual(viewModel.resources.map(\.persistentKey), [freshlyScanned.persistentKey])
    }

    func testSavedDownloadHistoryFillsAmountFromSavedPDF() async throws {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = AppViewModel(userDefaults: defaults)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = folder.appendingPathComponent("invoice.pdf")
        try makePDFData(text: "价税合计（大写） 肆拾柒圆捌角整 ¥47.80\n（小写）").write(to: file)
        let resource = InvoiceResource(
            uid: 3,
            subject: "小桔车服电子发票",
            from: "",
            date: "",
            kind: .invoiceLink,
            name: "invoice.pdf",
            amount: "999.00",
            url: URL(string: "https://example.com/invoice.pdf"),
            attachmentData: nil
        )
        defaults.set([resource.persistentKey: file.path], forKey: AppViewModel.savedDownloadsDefaultsKey)

        viewModel.resources = viewModel.applySavedDownloadHistory(to: [resource])

        // 解析 PDF 金额放后台，所以先只标下载状态，金额随后补上（不能同步解析，会卡住界面）。
        XCTAssertEqual(viewModel.resources.first?.status, .saved(file.path))
        let filled = await waitUntil { viewModel.resources.first?.amount == "47.80" }
        XCTAssertTrue(filled, "后台解析没把金额补上，当前是 \(viewModel.resources.first?.amount ?? "nil")")
    }

    func testMoneyFormatsNegativeNearZeroAndThousands() {
        XCTAssertEqual(AppViewModel.money(-128.0), "-¥128.00")
        XCTAssertEqual(AppViewModel.money(-1234.56), "-¥1,234.56")
        XCTAssertEqual(AppViewModel.money(-0.001), "¥0.00")
        XCTAssertEqual(AppViewModel.money(0.004), "¥0.00")
        XCTAssertEqual(AppViewModel.money(1234.5), "¥1,234.50")
    }

    func testSelectionTotalsAndDownloadSelectedAreScopedToFilteredResources() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let viewModel = AppViewModel(loadDefaultCredentials: false)
        viewModel.destinationFolder = folder
        let first = InvoiceResource(
            uid: 70, subject: "发票A", from: "商家A <a@example.com>", date: "",
            kind: .pdfAttachment, name: "a.pdf", amount: "100.00", url: nil, attachmentData: Data("%PDF-a".utf8)
        )
        let red = InvoiceResource(
            uid: 71, subject: "红字发票A", from: "商家A <a@example.com>", date: "",
            kind: .pdfAttachment, name: "red.pdf", amount: "-128.00", url: nil, attachmentData: Data("%PDF-red".utf8)
        )
        let second = InvoiceResource(
            uid: 72, subject: "发票B", from: "商家B <b@example.com>", date: "",
            kind: .pdfAttachment, name: "b.pdf", amount: "1234.56", url: nil, attachmentData: Data("%PDF-b".utf8)
        )
        viewModel.resources = [first, red, second]
        viewModel.selectAll()
        XCTAssertEqual(viewModel.selectedAmountDisplay, "¥1,206.56")

        viewModel.merchantFilter = "商家A"
        XCTAssertEqual(viewModel.visibleSelectedResources.map(\.id), [first.id, red.id])
        XCTAssertEqual(viewModel.selectedVisibleCount, 2)
        XCTAssertEqual(viewModel.selectedAmountTotal, "-28.00")
        XCTAssertEqual(viewModel.selectedAmountDisplay, "-¥28.00")

        viewModel.downloadSelected()
        let finished = await waitUntil { !viewModel.isDownloading }
        XCTAssertTrue(finished)

        XCTAssertEqual(viewModel.statusLabel(for: viewModel.resources[0]), "已下载")
        XCTAssertEqual(viewModel.statusLabel(for: viewModel.resources[1]), "已下载")
        XCTAssertEqual(viewModel.resources[2].status, .idle)
        XCTAssertEqual(viewModel.selectedIDs, Set([second.id]))
    }

    func testCollapsedMultiInvoiceRowTogglesAllDownloadableSiblingsTogether() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let first = makeResource(uid: 80, name: "1.pdf", data: Data("%PDF-1".utf8))
        let second = makeResource(uid: 80, name: "2.pdf", data: Data("%PDF-2".utf8))
        let web = InvoiceResource(
            uid: 80, subject: "电子发票", from: "", date: "", kind: .webEntry,
            name: "查看详情", url: URL(string: "https://example.com/detail"), attachmentData: nil
        )
        let wechat = InvoiceResource(
            uid: 80, subject: "电子发票", from: "", date: "", kind: .webEntry,
            name: "微信取票", url: URL(string: "https://wxmpurl.cn/test-invoice"), attachmentData: nil
        )
        viewModel.resources = [first, second, web, wechat]

        let collapsedRow = viewModel.dayGroups[0].rows[0]
        XCTAssertTrue(collapsedRow.canExpand)
        XCTAssertFalse(viewModel.isRowSelected(collapsedRow))

        viewModel.toggleSelection(for: collapsedRow)
        XCTAssertEqual(viewModel.selectedIDs, Set([first.id, second.id, web.id]))
        XCTAssertTrue(viewModel.isRowSelected(collapsedRow))

        viewModel.toggleSelection(for: collapsedRow)
        XCTAssertTrue(viewModel.selectedIDs.isEmpty)
        XCTAssertFalse(viewModel.isRowSelected(collapsedRow))

        // 仅选中其中一个子项时，折叠行也视为选中；取消会一并清掉。
        viewModel.setSelected(first, true)
        XCTAssertTrue(viewModel.isRowSelected(collapsedRow))
        viewModel.setRowSelected(collapsedRow, false)
        XCTAssertTrue(viewModel.selectedIDs.isEmpty)

        viewModel.toggleExpanded(80)
        let expandedRows = viewModel.dayGroups[0].rows
        viewModel.toggleSelection(for: expandedRows[0])
        XCTAssertEqual(viewModel.selectedIDs, Set([first.id]))
        XCTAssertTrue(viewModel.isRowSelected(expandedRows[0]))
        XCTAssertFalse(viewModel.isRowSelected(expandedRows[1]))
    }

    func testDayGroupsSeparateSameMonthDayAcrossYearsAndCountTopLevelInvoices() {
        let calendar = MailDateRange.chinaCalendar
        let now = Date()
        let currentYear = calendar.component(.year, from: now)
        let yearOne = currentYear - 1
        let yearTwo = currentYear - 2

        let dateOne = DateComponents(calendar: calendar, year: yearOne, month: 8, day: 15, hour: 10).date!
        let dateTwo = DateComponents(calendar: calendar, year: yearTwo, month: 8, day: 15, hour: 10).date!
        let safeCurrentMonth = calendar.component(.month, from: now) == 6 ? 1 : 6
        let currentYearDate = DateComponents(calendar: calendar, year: currentYear, month: safeCurrentMonth, day: 15, hour: 10).date!

        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let currentYearItem = InvoiceResource(
            uid: 90, subject: "当年", from: "", date: "", receivedAt: currentYearDate,
            kind: .pdfAttachment, name: "cur.pdf", amount: "10.00", url: nil, attachmentData: Data("%PDF-c".utf8)
        )
        let siblingA = InvoiceResource(
            uid: 91, subject: "前年A", from: "", date: "", receivedAt: dateOne,
            kind: .pdfAttachment, name: "a.pdf", amount: "100.00", url: nil, attachmentData: Data("%PDF-1".utf8)
        )
        let siblingB = InvoiceResource(
            uid: 91, subject: "前年B", from: "", date: "", receivedAt: dateOne,
            kind: .pdfAttachment, name: "b.pdf", amount: "50.00", url: nil, attachmentData: Data("%PDF-2".utf8)
        )
        let olderYearItem = InvoiceResource(
            uid: 92, subject: "大前年", from: "", date: "", receivedAt: dateTwo,
            kind: .pdfAttachment, name: "c.pdf", amount: "20.00", url: nil, attachmentData: Data("%PDF-3".utf8)
        )
        viewModel.resources = [currentYearItem, siblingA, siblingB, olderYearItem].sortedByReceivedDate()

        let groups = viewModel.dayGroups
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups[0].label, "\(safeCurrentMonth)月15日")
        XCTAssertEqual(groups[1].id, "\(yearOne)-08-15")
        XCTAssertEqual(groups[1].label, "\(yearOne)年8月15日")
        XCTAssertEqual(groups[1].meta, "2 项 · ¥150.00")
        XCTAssertEqual(groups[2].id, "\(yearTwo)-08-15")
        XCTAssertEqual(groups[2].label, "\(yearTwo)年8月15日")
        XCTAssertEqual(groups[2].meta, "1 项 · ¥20.00")
    }

    func testDateRangeChangedSinceLastScanTracksEditsAndResetsOnSwitchAccount() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        viewModel.setDateRangeMode(.lastMonth)
        XCTAssertFalse(viewModel.dateRangeChangedSinceLastScan)

        viewModel.isLoggedIn = true
        viewModel.resources = [makeResource(uid: 1, name: "a.pdf")]
        viewModel.setDateRangeMode(.lastThreeDays)
        XCTAssertTrue(viewModel.dateRangeChangedSinceLastScan)

        viewModel.dateRangeChangedSinceLastScan = false
        viewModel.userSetStartDate(Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertTrue(viewModel.dateRangeChangedSinceLastScan)

        viewModel.switchAccount()
        XCTAssertFalse(viewModel.dateRangeChangedSinceLastScan)
    }

    func testFilteredResourcesMatchesRawAndFormattedAmounts() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let first = InvoiceResource(
            uid: 1, subject: "滴滴", from: "", date: "", kind: .pdfAttachment,
            name: "a.pdf", amount: "11.85", url: nil, attachmentData: Data()
        )
        let red = InvoiceResource(
            uid: 2, subject: "红字", from: "", date: "", kind: .pdfAttachment,
            name: "b.pdf", amount: "-128.00", url: nil, attachmentData: Data()
        )
        let large = InvoiceResource(
            uid: 3, subject: "大额", from: "", date: "", kind: .pdfAttachment,
            name: "c.pdf", amount: "1234.56", url: nil, attachmentData: Data()
        )
        let empty = InvoiceResource(
            uid: 4, subject: "无金额", from: "", date: "", kind: .pdfAttachment,
            name: "d.pdf", amount: nil, url: nil, attachmentData: Data()
        )
        viewModel.resources = [first, red, large, empty]

        viewModel.filterText = "11.85"
        XCTAssertEqual(viewModel.filteredResources.map(\.id), [first.id])

        viewModel.filterText = "-128.00"
        XCTAssertEqual(viewModel.filteredResources.map(\.id), [red.id])

        viewModel.filterText = "1,234.56"
        XCTAssertEqual(viewModel.filteredResources.map(\.id), [large.id])

        viewModel.filterText = "-¥128"
        XCTAssertEqual(viewModel.filteredResources.map(\.id), [red.id])
    }

    func testLoginTrimsWhitespaceAndNewlinesFromEmailAndAuthCode() throws {
        let suiteName = UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CredentialsStore(service: "com.yunxin.qq-invoice-tests.\(UUID().uuidString)")
        defer { try? store.delete() }

        let viewModel = AppViewModel(userDefaults: defaults, credentialsStore: store)
        viewModel.rememberPassword = true
        viewModel.email = "  user@qq.com \n"
        viewModel.authCode = "  secret-code \r\n"

        XCTAssertTrue(viewModel.login())
        XCTAssertEqual(try store.load(), MailCredentials(email: "user@qq.com", authCode: "secret-code"))

        viewModel.authCode = " \n\t "
        XCTAssertFalse(viewModel.login())
        XCTAssertEqual(viewModel.status, "请先填邮箱和 IMAP 授权码")
    }

    func testWeChatActionsOpenPickupSheetWithoutLaunchingBrowser() {
        let wechat = InvoiceResource(
            uid: 95, subject: "示例发票", from: "", date: "",
            kind: .webEntry, name: "点击下载 PDF 文件",
            url: URL(string: "https://wxmpurl.cn/test-invoice"), attachmentData: nil
        )

        // Mac 微信可用时：直接用 weixin:// 拉起小程序，不启动下载也不打开浏览器；点网页/扫码入口弹取票弹窗。
        var openedURLs: [URL] = []
        let withWeChat = AppViewModel(loadDefaultCredentials: false) { url in
            openedURLs.append(url)
            return true
        }
        withWeChat.openWebPage(wechat)
        XCTAssertEqual(withWeChat.weChatPickupResource?.id, wechat.id)
        XCTAssertTrue(openedURLs.isEmpty)

        withWeChat.weChatPickupResource = nil
        withWeChat.performDownloadAction(wechat)
        withWeChat.open(wechat)
        withWeChat.downloadOne(wechat)
        XCTAssertEqual(
            openedURLs.map(\.absoluteString),
            Array(repeating: "weixin://dl/business/?t=test-invoice", count: 3)
        )
        XCTAssertNil(withWeChat.weChatPickupResource)
        XCTAssertFalse(withWeChat.isDownloading)

        // Mac 微信拉起失败时：自动回退到二维码/复制链接弹窗。
        let fallbackModel = AppViewModel(loadDefaultCredentials: false) { _ in false }
        fallbackModel.performDownloadAction(wechat)
        XCTAssertEqual(fallbackModel.weChatPickupResource?.id, wechat.id)
        XCTAssertFalse(fallbackModel.isDownloading)

        fallbackModel.weChatPickupResource = nil
        fallbackModel.open(wechat)
        XCTAssertEqual(fallbackModel.weChatPickupResource?.id, wechat.id)

        fallbackModel.weChatPickupResource = nil
        fallbackModel.downloadOne(wechat)
        XCTAssertEqual(fallbackModel.weChatPickupResource?.id, wechat.id)
        XCTAssertFalse(fallbackModel.isDownloading)
    }

    func testPDFAttachmentFoldedWithWeChatURLRemainsDownloadableAndWxaurlIsWeChat() {
        let viewModel = AppViewModel(loadDefaultCredentials: false)
        let pdfWithWeChatAlt = InvoiceResource(
            uid: 96, subject: "电子发票", from: "", date: "",
            kind: .pdfAttachment, name: "invoice.pdf",
            url: URL(string: "https://wxmpurl.cn/testTicket01"),
            attachmentData: Data("%PDF-1".utf8)
        )
        let wxaEntry = InvoiceResource(
            uid: 97, subject: "电子发票", from: "", date: "",
            kind: .invoiceLink, name: "点击下载 PDF",
            url: URL(string: "https://wxaurl.cn/abc123XYZ"),
            attachmentData: nil
        )
        viewModel.resources = [pdfWithWeChatAlt, wxaEntry]

        XCTAssertFalse(pdfWithWeChatAlt.requiresWeChat)
        XCTAssertNil(viewModel.weChatMiniProgramURL(for: pdfWithWeChatAlt))
        XCTAssertTrue(AppViewModel.isDownloadable(pdfWithWeChatAlt))
        XCTAssertEqual(viewModel.statusBucket(for: pdfWithWeChatAlt), .pending)
        XCTAssertEqual(viewModel.downloadActionTitle(for: pdfWithWeChatAlt), "下载")

        XCTAssertEqual(wxaEntry.kind, .webEntry)
        XCTAssertTrue(wxaEntry.requiresWeChat)
        XCTAssertEqual(
            viewModel.weChatMiniProgramURL(for: wxaEntry)?.absoluteString,
            "weixin://dl/business/?t=abc123XYZ"
        )
        XCTAssertFalse(AppViewModel.isDownloadable(wxaEntry))
        XCTAssertEqual(viewModel.statusBucket(for: wxaEntry), .web)
        XCTAssertEqual(viewModel.downloadActionTitle(for: wxaEntry), "在微信中打开")
    }

    func testCancelDownloadStopsInFlightBatchCleanly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let viewModel = AppViewModel(loadDefaultCredentials: false)
        viewModel.destinationFolder = folder
        let first = makeResource(uid: 100, name: "first.pdf", data: Data("%PDF-1".utf8))
        let second = makeResource(uid: 101, name: "second.pdf", data: Data("%PDF-2".utf8))
        viewModel.resources = [first, second]
        viewModel.selectedIDs = [first.id, second.id]

        viewModel.downloadSelected()
        XCTAssertTrue(viewModel.isDownloading)
        viewModel.cancelDownload()

        let stopped = await waitUntil { !viewModel.isDownloading }
        XCTAssertTrue(stopped)
        XCTAssertEqual(viewModel.status, "已停止下载（已完成 0/2）")
        XCTAssertEqual(viewModel.resources.map(\.status), [.idle, .idle])
        XCTAssertEqual(viewModel.selectedIDs, Set([first.id, second.id]))

        // 空闲时再调一次不应出错或改动状态。
        viewModel.cancelDownload()
        XCTAssertFalse(viewModel.isDownloading)
    }

    /// 轮询等一个条件成立，用于验证后台补数据的结果。
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func makePDFData(text: String) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 360, height: 180)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            return Data()
        }

        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(
            in: CGRect(x: 24, y: 80, width: 300, height: 80),
            withAttributes: [.font: NSFont.systemFont(ofSize: 13)]
        )
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private func makeResource(
        uid: Int,
        name: String,
        status: DownloadState = .idle,
        data: Data = Data("%PDF-test".utf8)
    ) -> InvoiceResource {
        InvoiceResource(
            uid: uid,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .pdfAttachment,
            name: name,
            url: nil,
            attachmentData: data,
            status: status
        )
    }
}
