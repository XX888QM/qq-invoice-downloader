// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "QQInvoiceDownloader",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "QQInvoiceDownloader", targets: ["QQInvoiceDownloader"]),
        .library(name: "QQInvoiceDownloaderCore", targets: ["QQInvoiceDownloaderCore"])
    ],
    targets: [
        .target(name: "QQInvoiceDownloaderCore"),
        .executableTarget(
            name: "QQInvoiceDownloader",
            dependencies: ["QQInvoiceDownloaderCore"]
        ),
        .testTarget(
            name: "QQInvoiceDownloaderCoreTests",
            dependencies: ["QQInvoiceDownloaderCore"]
        ),
        .testTarget(
            name: "QQInvoiceDownloaderTests",
            dependencies: ["QQInvoiceDownloader", "QQInvoiceDownloaderCore"]
        )
    ]
)
