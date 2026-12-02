// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WizardBackupContract",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "WizardBackupContract", path: "Shared", exclude: ["Shared.swift"], sources: ["BackupContract.swift", "DownloadDestinations.swift", "FrontDoorHandoff.swift"]),
        .testTarget(name: "WizardBackupContractTests", dependencies: ["WizardBackupContract"], path: "Tests/Backup"),
        .target(name: "WizardRollbackRetirement", path: "Shared", exclude: ["Shared.swift"], sources: ["RollbackRetirement.swift"]),
        .testTarget(name: "WizardRollbackRetirementTests", dependencies: ["WizardRollbackRetirement"], path: "Tests/RollbackRetirement"),
        .target(name: "WizardBundleName", path: "Shared", exclude: ["Shared.swift"], sources: ["BundleName.swift"]),
        .testTarget(name: "WizardBundleNameTests", dependencies: ["WizardBundleName"], path: "Tests/BundleName"),
        .target(name: "WizardHostHandover", path: "Shared", exclude: ["Shared.swift"], sources: ["HostHandover.swift"]),
        .testTarget(name: "WizardHostHandoverTests", dependencies: ["WizardHostHandover"], path: "Tests/HostHandover"),
        .target(name: "WizardAppLocation", path: "Shared", exclude: ["Shared.swift"], sources: ["AppLocation.swift"]),
        .testTarget(name: "WizardAppLocationTests", dependencies: ["WizardAppLocation"], path: "Tests/AppLocation"),
        .target(name: "WizardNowPlaying", path: "Shared", exclude: ["Shared.swift"], sources: ["NowPlaying.swift"]),
        .testTarget(name: "WizardNowPlayingTests", dependencies: ["WizardNowPlaying"], path: "Tests/NowPlaying"),
        .target(name: "WizardDockApps", path: "Shared", exclude: ["Shared.swift"], sources: ["DockApps.swift"]),
        .testTarget(name: "WizardDockAppsTests", dependencies: ["WizardDockApps"], path: "Tests/DockApps"),
        .target(name: "WizardStandardAdmission", path: "Shared", exclude: ["Shared.swift"], sources: ["StandardAdmission.swift"]),
        .testTarget(name: "WizardStandardAdmissionTests", dependencies: ["WizardStandardAdmission"], path: "Tests/StandardAdmission"),
        .target(name: "WizardDragRegions", path: "Shared", exclude: ["Shared.swift"], sources: ["DragRegions.swift"]),
        .testTarget(name: "WizardDragRegionsTests", dependencies: ["WizardDragRegions"], path: "Tests/DragRegions"),
        .target(name: "WizardBundledGuestUpdate", path: "Shared", exclude: ["Shared.swift"], sources: ["BundledGuestUpdate.swift"]),
        .testTarget(name: "WizardBundledGuestUpdateTests", dependencies: ["WizardBundledGuestUpdate"], path: "Tests/BundledGuestUpdate"),
        .target(name: "WizardShellToken", path: "Shared", exclude: ["Shared.swift"], sources: ["ShellToken.swift"]),
        .testTarget(name: "WizardShellTokenTests", dependencies: ["WizardShellToken"], path: "Tests/ShellToken"),
        .target(name: "WizardOSDownload", path: "Shared", exclude: ["Shared.swift"], sources: ["OSDownload.swift"]),
        .testTarget(name: "WizardOSDownloadTests", dependencies: ["WizardOSDownload"], path: "Tests/OSDownload"),
        .target(name: "WizardAppUpdateStatus", path: "Shared", exclude: ["Shared.swift"], sources: ["AppUpdateStatus.swift"]),
        .testTarget(name: "WizardAppUpdateStatusTests", dependencies: ["WizardAppUpdateStatus"], path: "Tests/AppUpdateStatus"),
        .target(name: "WizardReadyUpdate", path: "Shared", exclude: ["Shared.swift"], sources: ["ReadyUpdate.swift"]),
        .testTarget(name: "WizardReadyUpdateTests", dependencies: ["WizardReadyUpdate"], path: "Tests/ReadyUpdate"),
        .target(name: "WizardLeaseRetry", path: "Shared", exclude: ["Shared.swift"], sources: ["LeaseRetry.swift"]),
        .testTarget(name: "WizardLeaseRetryTests", dependencies: ["WizardLeaseRetry"], path: "Tests/LeaseRetry"),
        .target(name: "WizardGuestUpdateNotice", path: "Shared", exclude: ["Shared.swift"], sources: ["GuestUpdateNotice.swift"]),
        .testTarget(name: "WizardGuestUpdateNoticeTests", dependencies: ["WizardGuestUpdateNotice"], path: "Tests/GuestUpdateNotice"),
        .target(name: "WizardLaunchSafety", path: "Shared", exclude: ["Shared.swift"], sources: ["LaunchSafety.swift"]),
        .testTarget(name: "WizardLaunchSafetyTests", dependencies: ["WizardLaunchSafety"], path: "Tests/LaunchSafety")
    ],
    swiftLanguageModes: [.v5]
)
