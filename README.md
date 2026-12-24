# QQ发票下载器 / QQ Mail Invoice Downloader

[中文](#中文) | [English](#english)

## 中文

本地 macOS 工具，用 QQ 邮箱 IMAP 授权码扫描收件箱里的发票邮件，提取 PDF/OFD/ZIP 附件、PDF/OFD/ZIP 下载链接和报销凭证网页入口。纯本地运行，没有后端。需要 macOS 13 及以上。

### 下载安装

1. 从 [Releases](https://github.com/XX888QM/qq-invoice-downloader/releases/latest) 下载 `QQInvoiceDownloader-1.0.dmg`（Apple 芯片和 Intel 通用）。
2. 打开后把“QQ发票下载器”拖进“应用程序”。
3. 安装包没有经过苹果公证，第一次打开会被系统拦下。到“系统设置 → 隐私与安全性”，点“仍要打开”。如果提示“已损坏”，在终端运行 `xattr -cr "/Applications/QQ发票下载器.app"` 后再打开。

### 功能

- 支持最近 3 天、最近 1 个月、最近 3 个月和自定义日期范围，日期按中国时间计算。
- 扫描结果按邮件收件时间倒序排列，并按 PDF 内容或链接地址去重。
- 支持单选、多选、全部下载，以及一键下载全部待处理发票。只有从未下载过的可下载项目会自动勾选。
- 启动后先恢复上次扫描结果并自动刷新。
- 同一封邮件里的多个文件默认折叠成一行，展开后可分别查看和下载。
- 下载完成的项目显示“已下载”，可直接打开文件，右键菜单可在访达中显示、查看原网页或复制链接。
- 微信小程序取票链接可直接在微信中打开，打不开时可扫二维码或复制链接。
- 保存位置和日期范围会自动记住，文件被删除后显示“文件已删除”并可重新下载。
- 用 4 个 IMAP 连接并行扫描，读不出来的邮件会跳过并提示数量，结果边扫边显示。
- 可按商家、主题、文件名或金额搜索，显示发票金额和选中合计，失败项一键重试，可导出 CSV 报销清单。
- 扫描或批量下载完成时，如果应用不在前台，会用程序坞弹跳和提示音提醒。

### 运行

```bash
swift run QQInvoiceDownloader
```

### 打包成本地 App

```bash
chmod +x scripts/build_app.sh
scripts/build_app.sh
open .build/QQInvoiceDownloader.app
```

`scripts/install_app.sh` 使用你本机的 Apple Development 证书签名并安装到 `/Applications`，避免每次覆盖安装后反复询问钥匙串。由旧临时签名首次迁移时仍需点一次“始终允许”。

### 登录与隐私

首次登录可手动填写邮箱和授权码，也可选择一个文本文件导入（文件里包含邮箱地址和一行“授权码：xxxx”）。登录后授权码保存在 macOS 钥匙串。源码和扫描缓存都不会保存真实授权码。

### 许可证

[MIT](LICENSE)

## English

A local macOS app that scans your QQ Mail inbox for invoice emails using an IMAP authorization code. It collects PDF/OFD/ZIP attachments, PDF/OFD/ZIP download links, and web pages for expense receipts. Everything runs on your Mac, with no backend. Requires macOS 13 or later. The app interface is in Chinese.

### Download

1. Get `QQInvoiceDownloader-1.0.dmg` from [Releases](https://github.com/XX888QM/qq-invoice-downloader/releases/latest) (universal: Apple silicon and Intel).
2. Open it and drag the app into Applications.
3. The app is not notarized by Apple, so macOS blocks it the first time. Go to System Settings → Privacy & Security and click "Open Anyway". If macOS says the app is damaged, run `xattr -cr "/Applications/QQ发票下载器.app"` in Terminal and open it again.

### Features

- Date ranges: last 3 days, last month, last 3 months, or custom. Dates are calculated in China Standard Time.
- Results are sorted by received time, newest first, and deduplicated by PDF content or link URL.
- Download one, several, or all items, or all pending invoices in one click. Only downloadable items that were never downloaded are preselected.
- On launch, the last scan results are restored and then refreshed automatically.
- Multiple files from the same email are collapsed into one row; expand it to view and download each.
- Downloaded items are marked as such and can be opened directly. The context menu can reveal the file in Finder, open the original web page, or copy the link.
- WeChat mini program invoice links open directly in WeChat, with a QR code and copyable link as a fallback.
- The save location and date range are remembered. Deleted files are flagged and can be downloaded again.
- Scanning uses 4 parallel IMAP connections. Unreadable emails are skipped and counted, and results appear as they are found.
- Search by merchant, subject, file name, or amount; see invoice amounts and the selected total; retry failed items; export a CSV expense list.
- When a scan or batch download finishes in the background, the Dock icon bounces and a sound plays.

### Run

```bash
swift run QQInvoiceDownloader
```

### Build the app

```bash
chmod +x scripts/build_app.sh
scripts/build_app.sh
open .build/QQInvoiceDownloader.app
```

`scripts/install_app.sh` signs the app with your own Apple Development certificate and installs it to `/Applications`, so the Keychain does not prompt again after every reinstall. When migrating from an older ad-hoc signature, you still need to click "Always Allow" once.

### Sign-in and privacy

On first launch, enter your email and authorization code, or import them from a text file containing the email address and a line `授权码：xxxx`. The authorization code is stored in the macOS Keychain. Neither the source code nor the scan cache contains your real authorization code.

### License

[MIT](LICENSE)
