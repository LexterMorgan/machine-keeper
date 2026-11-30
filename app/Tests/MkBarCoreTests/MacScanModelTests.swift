import Foundation
import Testing
@testable import MkBarCore
@testable import MkBar

private enum ScanModelTestError: Error, LocalizedError {
    case notConfigured
    case forced

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "The test did not configure a cleanup bridge."
        case .forced:
            return "The test forced this failure."
        }
    }
}

/// Records the exact arguments the model hands to the report-guarded cleanup
/// closure without running `mk` or deleting anything.
private final class CleanRuleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedIDs: [String] = []
    private var storedIncludeOptIn = false
    private var calls = 0

    var ids: [String] {
        lock.lock(); defer { lock.unlock() }
        return storedIDs
    }

    var includeOptIn: Bool {
        lock.lock(); defer { lock.unlock() }
        return storedIncludeOptIn
    }

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    func record(ids: [String], includeOptIn: Bool) {
        lock.lock()
        defer { lock.unlock() }
        storedIDs = ids
        storedIncludeOptIn = includeOptIn
        calls += 1
    }
}

private func scanModelPolicy(
    protectedRoots: [String] = []
) -> ProtectionPolicy {
    ProtectionPolicy(neverTouch: [".ssh"], exploreProtectedRoots: protectedRoots)
}

private func scanModelReport(
    rows: [RuleRow] = [],
    optInRows: [RuleRow] = []
) -> Report {
    Report(
        generatedAt: "2026-01-01T00:00:00Z",
        rows: rows,
        optInRows: optInRows
    )
}

private func scanRule(
    id: String,
    title: String? = nil,
    bytes: Int64,
    files: Int = 1,
    optIn: Bool = false,
    app: String? = nil,
    running: Bool = false
) -> RuleRow {
    RuleRow(
        id: id,
        title: title ?? id,
        risk: "rebuild",
        optIn: optIn,
        app: app,
        appRunning: running,
        reclaim: "Test rule.",
        bytes: bytes,
        files: files
    )
}

@MainActor
private func makeScanModel(
    fixture: ExploreTempFixture,
    report: Report? = nil,
    targets: [String: [String]] = [:],
    policy: ProtectionPolicy? = scanModelPolicy(),
    service: MacScanService? = nil,
    trashService: ExploreTrashService? = nil,
    displayLimit: Int = ScanModel.defaultDisplayLimit,
    personalDisplayLimit: Int = ScanModel.defaultPersonalDisplayLimit,
    cleanRules: @escaping ScanModel.CleanRulesAction = { _, _ in
        throw ScanModelTestError.notConfigured
    }
) -> ScanModel {
    let scanService = service ?? MacScanService(
        home: fixture.canonicalHome,
        policy: policy,
        cleanupTargetPaths: targets.values.flatMap { $0 },
        rootOverride: fixture.home,
        progressInterval: 1
    )
    return ScanModel(
        home: fixture.canonicalHome,
        policy: policy,
        report: report,
        cleanupRuleTargets: targets,
        cleanRules: cleanRules,
        trashService: trashService,
        service: scanService,
        displayLimit: displayLimit,
        personalDisplayLimit: personalDisplayLimit
    )
}

private func trashRecorderService(
    fixture: ExploreTempFixture,
    policy: ProtectionPolicy = scanModelPolicy(),
    recorder: TrashRecorder,
    failingSuffix: String? = nil
) -> ExploreTrashService {
    ExploreTrashService(
        home: fixture.canonicalHome,
        policy: policy,
        trashOperation: { url in
            if let failingSuffix, url.lastPathComponent == failingSuffix {
                throw ScanModelTestError.forced
            }
            recorder.record(url)
        }
    )
}

@Suite("Scan model")
@MainActor
struct ScanModelTests {
    @Test func initialStateIsIdleAndNeverStartsItself() throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Documents/report.txt")
        let model = makeScanModel(fixture: fixture)

        #expect(model.phase == .idle)
        #expect(model.result == nil)
        #expect(model.progress == nil)
        #expect(!model.isScanning)
        #expect(model.canStartScan)
        #expect(model.selectedRuleIDs.isEmpty)
        #expect(model.selectedPersonalFileIDs.isEmpty)
        #expect(model.pendingConfirmation == nil)
        #expect(model.inspectedItem == nil)
    }

    @Test func scanBuildsWholeScanTotalsCategoriesAndFolderBrowser() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Documents/report.pdf", byteCount: 64)
        try fixture.write("Downloads/big.bin", byteCount: 4096)
        try fixture.write("Downloads/nested/notes.txt", byteCount: 32)

        let model = makeScanModel(fixture: fixture)
        model.startScan()
        #expect(model.isScanning)
        await model.waitForScanToFinish()

        #expect(model.phase == .finished)
        #expect(model.result?.status == .complete)
        #expect(model.totalFiles == 3)
        #expect(model.totalBytes > 0)
        #expect(Set(model.categories.map(\.name)) == Set(["Documents", "Downloads"]))
        #expect(model.selectedPersonalFileIDs.isEmpty)
        #expect(model.selectedRuleIDs.isEmpty)

        let rootNames = Set(model.currentFolderItems.map(\.name))
        #expect(rootNames == ["Documents", "Downloads"])

        let downloads = try #require(model.currentFolderItems.first { $0.name == "Downloads" })
        model.enter(downloads)
        #expect(model.currentDirectoryPath == "Downloads")
        #expect(model.currentFolderTitle == "Downloads")
        #expect(Set(model.displayItems.map(\.name)) == ["big.bin", "nested"])
        #expect(model.totalFiles == 3)

        let documents = try #require(
            model.result?.items.first { $0.relativePath == "Documents" }
        )
        model.enter(documents)
        model.setFilters(ExploreFilters(filenameContains: "report", fileExtension: "pdf"))
        #expect(model.displayItems.map(\.name) == ["report.pdf"])
        #expect(model.displayItemCount == 1)
        #expect(model.totalFiles == 3)

        model.clearFilters()
        model.navigate(to: nil)
        model.selectCategory("Downloads")
        #expect(model.currentFolderItems.map(\.name) == ["Downloads"])

        model.selectCategory(nil)
        #expect(model.currentFolderItems.count == 2)
    }

    @Test func displayCapDoesNotChangeWholeScanTotals() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Downloads/small.bin", byteCount: 1)
        try fixture.write("Downloads/large.bin", byteCount: 8192)
        try fixture.write("Downloads/medium.bin", byteCount: 512)

        let model = makeScanModel(fixture: fixture, displayLimit: 2)
        model.startScan()
        await model.waitForScanToFinish()

        let downloads = try #require(model.currentFolderItems.first { $0.name == "Downloads" })
        model.enter(downloads)

        #expect(model.displayItemCount == 3)
        #expect(model.shownItems.count == 2)
        #expect(model.shownItems.map(\.name) == ["large.bin", "medium.bin"])
        #expect(model.isDisplayTruncated)
        #expect(model.displayTruncationText == "Showing 2 of 3 items")
        #expect(model.totalFiles == 3)
        #expect(model.totalFiles > model.shownItems.count)
    }

    @Test func cleanupRulesKeepReportBytesScannedBytesAndRunningStateSeparate() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Downloads/CacheA/a.bin", byteCount: 300)
        try fixture.write("Library/OptIn/opt.bin", byteCount: 120)
        try fixture.write("Documents/keep.txt", byteCount: 12)

        let report = scanModelReport(
            rows: [
                scanRule(id: "cache-a", bytes: 1_000, files: 5),
                scanRule(
                    id: "cache-b",
                    bytes: 2_000,
                    app: "Slacker",
                    running: true
                ),
                scanRule(id: "no-map", bytes: 50),
            ],
            optInRows: [
                scanRule(id: "opt-in", bytes: 700, optIn: true),
            ]
        )
        let targets: [String: [String]] = [
            "cache-a": ["Downloads/CacheA"],
            "cache-b": ["Library/Caches/CacheB"],
            "opt-in": ["Library/OptIn"],
        ]

        let model = makeScanModel(fixture: fixture, report: report, targets: targets)
        model.startScan()
        await model.waitForScanToFinish()
        #expect(model.result?.status == .complete)

        await model.prepareRuleMetrics()
        #expect(model.areRuleMeasurementsReady)

        let cacheA = try #require(model.cleanupRules.first { $0.id == "cache-a" })
        let cacheB = try #require(model.cleanupRules.first { $0.id == "cache-b" })
        let optIn = try #require(model.cleanupRules.first { $0.id == "opt-in" })
        let noMap = try #require(model.cleanupRules.first { $0.id == "no-map" })

        let scannedFile = try #require(
            model.result?.items.first { $0.url.lastPathComponent == "a.bin" }
        )
        let scannedOptIn = try #require(
            model.result?.items.first { $0.url.lastPathComponent == "opt.bin" }
        )

        #expect(cacheA.reportBytes == 1_000)
        #expect(cacheA.scannedBytes == scannedFile.allocatedSize)
        #expect(cacheA.reportBytes != cacheA.scannedBytes)
        #expect(cacheA.isSelectable)
        #expect(!cacheB.isSelectable)
        #expect(cacheB.appRunning)
        #expect(optIn.isOptIn)
        #expect(optIn.scannedBytes == scannedOptIn.allocatedSize)
        #expect(noMap.scannedBytes == nil)
        #expect(model.scalarSizeText(for: noMap) == "No path mapping")
        #expect(model.scalarSizeText(for: cacheA) == ByteFormat.string(scannedFile.allocatedSize))

        model.setRuleSelected("cache-b", true)
        #expect(!model.isRuleSelected("cache-b"))
        model.setRuleSelected("cache-a", true)
        #expect(model.isRuleSelected("cache-a"))
        #expect(model.selectedReportBytes == 1_000)
        #expect(model.selectedScannedBytes == scannedFile.allocatedSize)
    }

    @Test func confirmationFreezesExactIDsPathsSizesAndMechanisms() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Documents/keep.txt", byteCount: 128)

        let report = scanModelReport(
            rows: [scanRule(id: "cache-a", title: "Cache A", bytes: 4_096)]
        )
        let targets = ["cache-a": ["Downloads/CacheA"]]
        let model = makeScanModel(fixture: fixture, report: report, targets: targets)
        model.startScan()
        await model.waitForScanToFinish()

        let keep = try #require(model.personalCandidates.first { $0.name == "keep.txt" })
        model.setRuleSelected("cache-a", true)
        model.replacePersonalSelection([keep.id])
        #expect(model.canReviewDeepClean)

        model.requestConfirmation()
        let plan = try #require(model.pendingConfirmation)
        #expect(plan.rules.count == 1)
        #expect(plan.rules.map(\.id) == ["cache-a"])
        #expect(plan.rules[0].reportBytes == 4_096)
        #expect(plan.rules[0].mechanism == "Deleted directly")
        #expect(plan.files.count == 1)
        #expect(plan.files[0].url.path == keep.url.path)
        #expect(plan.files[0].size == 128)
        #expect(plan.files[0].mechanism == "Moved to Trash")
        #expect(plan.cleanupBytes == 4_096)
        #expect(plan.trashBytes == 128)
        #expect(plan.excludedOverlapFiles.isEmpty)
    }

    @Test func personalFilesUnderSelectedRuleTargetsAreExcludedFromThePlan() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Downloads/CacheA/a.bin", byteCount: 256)
        try fixture.write("Documents/keep.txt", byteCount: 64)

        let report = scanModelReport(
            rows: [scanRule(id: "cache-a", bytes: 4_096)]
        )
        let targets = ["cache-a": ["Downloads/CacheA"]]
        // Deliberately do not give the scanner cleanup paths: the model must
        // still exclude the file when the selected rule owns that path.
        let service = MacScanService(
            home: fixture.canonicalHome,
            policy: scanModelPolicy(),
            cleanupTargetPaths: [],
            rootOverride: fixture.home,
            progressInterval: 1
        )
        let model = makeScanModel(
            fixture: fixture,
            report: report,
            targets: targets,
            service: service
        )
        model.startScan()
        await model.waitForScanToFinish()

        let cacheFile = try #require(model.personalCandidates.first { $0.name == "a.bin" })
        let keep = try #require(model.personalCandidates.first { $0.name == "keep.txt" })

        model.setRuleSelected("cache-a", true)
        model.replacePersonalSelection([cacheFile.id, keep.id])
        model.requestConfirmation()
        let plan = try #require(model.pendingConfirmation)

        #expect(plan.files.map(\.url.lastPathComponent) == ["keep.txt"])
        #expect(plan.excludedOverlapFiles.map(\.url.lastPathComponent) == ["a.bin"])
        #expect(model.effectivePersonalItems.map(\.id) == [keep.id])

        // With only the overlapping file selected, the rule can still run and
        // the file stays out of the Trash move.
        model.replacePersonalSelection([cacheFile.id])
        #expect(model.canReviewDeepClean)
        model.requestConfirmation()
        let rulesOnlyPlan = try #require(model.pendingConfirmation)
        #expect(rulesOnlyPlan.rules.map(\.id) == ["cache-a"])
        #expect(rulesOnlyPlan.files.isEmpty)
        #expect(rulesOnlyPlan.excludedOverlapFiles.map(\.url.lastPathComponent) == ["a.bin"])
        model.clearAllSelections()

        // With no rule selected, the same file is a normal personal file.
        model.replacePersonalSelection([cacheFile.id])
        #expect(model.canReviewDeepClean)
        model.requestConfirmation()
        #expect(model.pendingConfirmation?.files.map(\.url.lastPathComponent) == ["a.bin"])
    }

    @Test func confirmReportsRuleFreedBytesSeparatelyFromTrashBytes() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Documents/keep.txt", byteCount: 128)

        let report = scanModelReport(
            rows: [scanRule(id: "cache-a", bytes: 4_096)]
        )
        let targets = ["cache-a": ["Downloads/CacheA"]]
        let cleanRecorder = CleanRuleRecorder()
        let trashRecorder = TrashRecorder()
        let model = makeScanModel(
            fixture: fixture,
            report: report,
            targets: targets,
            trashService: trashRecorderService(
                fixture: fixture,
                recorder: trashRecorder
            ),
            cleanRules: { ids, includeOptIn in
                cleanRecorder.record(ids: ids, includeOptIn: includeOptIn)
                return CleanResult(
                    schemaVersion: 1,
                    dryRun: false,
                    results: [
                        CleanRow(
                            id: "cache-a",
                            title: "Cache A",
                            bytes: 4_096,
                            status: "removed",
                            error: nil
                        ),
                    ],
                    freedBytes: 4_096
                )
            }
        )
        model.startScan()
        await model.waitForScanToFinish()

        let keep = try #require(model.personalCandidates.first { $0.name == "keep.txt" })
        model.setRuleSelected("cache-a", true)
        model.replacePersonalSelection([keep.id])
        model.requestConfirmation()
        await model.confirmDeepClean()

        #expect(cleanRecorder.callCount == 1)
        #expect(cleanRecorder.ids == ["cache-a"])
        #expect(cleanRecorder.includeOptIn == false)
        #expect(trashRecorder.urls.map(\.lastPathComponent) == ["keep.txt"])

        let outcome = try #require(model.lastCleanup)
        #expect(outcome.freedBytes == 4_096)
        #expect(outcome.trashedBytes == 128)
        #expect(outcome.ruleSucceeded.count == 1)
        #expect(outcome.trashSucceeded.count == 1)
        #expect(outcome.ruleFailed.isEmpty)
        #expect(outcome.trashFailed.isEmpty)
        #expect(!outcome.hasFailures)

        #expect(model.pendingConfirmation == nil)
        #expect(!model.isRunningActions)
        #expect(model.selectedRuleIDs.isEmpty)
        #expect(model.selectedPersonalFileIDs.isEmpty)
        #expect(model.trashedFileIDs.contains(keep.id))
        #expect(model.personalCandidateCount == 0)
        #expect(model.actionErrorText == nil)
    }

    @Test func optInRuleRunsOnlyWithTheIncludeOptInFlag() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        let report = scanModelReport(
            optInRows: [scanRule(id: "opt-in", bytes: 700, optIn: true)]
        )
        let cleanRecorder = CleanRuleRecorder()
        let model = makeScanModel(
            fixture: fixture,
            report: report,
            cleanRules: { ids, includeOptIn in
                cleanRecorder.record(ids: ids, includeOptIn: includeOptIn)
                return CleanResult(
                    schemaVersion: 1,
                    dryRun: false,
                    results: [
                        CleanRow(
                            id: "opt-in",
                            title: "Opt in",
                            bytes: 700,
                            status: "removed",
                            error: nil
                        ),
                    ],
                    freedBytes: 700
                )
            }
        )

        model.setRuleSelected("opt-in", true)
        #expect(model.selectedOptInRuleCount == 1)
        #expect(model.canReviewDeepClean)
        model.requestConfirmation()
        let plan = try #require(model.pendingConfirmation)
        #expect(plan.rules.map(\.id) == ["opt-in"])
        #expect(plan.rulesWithoutTargetPaths == ["opt-in"])

        await model.confirmDeepClean()
        #expect(cleanRecorder.ids == ["opt-in"])
        #expect(cleanRecorder.includeOptIn)
        #expect(model.lastCleanup?.freedBytes == 700)
        #expect(model.selectedRuleIDs.isEmpty)
    }

    @Test func failedTrashIsReportedAndKeepsTheFileSelected() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Documents/keep.txt", byteCount: 96)

        let recorder = TrashRecorder()
        let model = makeScanModel(
            fixture: fixture,
            trashService: trashRecorderService(
                fixture: fixture,
                recorder: recorder,
                failingSuffix: "keep.txt"
            )
        )
        model.startScan()
        await model.waitForScanToFinish()

        let keep = try #require(model.personalCandidates.first { $0.name == "keep.txt" })
        model.replacePersonalSelection([keep.id])
        model.requestConfirmation()
        await model.confirmDeepClean()

        let outcome = try #require(model.lastCleanup)
        #expect(outcome.trashedBytes == 0)
        #expect(outcome.trashFailed.count == 1)
        #expect(outcome.trashSkipped.isEmpty)
        #expect(outcome.hasFailures)
        #expect(recorder.urls.isEmpty)
        #expect(model.selectedPersonalFileIDs.contains(keep.id))
        #expect(!model.trashedFileIDs.contains(keep.id))
        #expect(model.personalCandidateCount == 1)
        #expect(outcome.trashErrorText != nil)
    }

    @Test func missingPolicyBlocksDeepCleanButNotTheScan() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Documents/keep.txt", byteCount: 10)
        let model = makeScanModel(fixture: fixture, policy: nil)

        #expect(model.policyError != nil)
        model.startScan()
        await model.waitForScanToFinish()
        #expect(model.result?.status == .complete)

        let keep = try #require(model.personalCandidates.first { $0.name == "keep.txt" })
        model.replacePersonalSelection([keep.id])
        #expect(!model.canReviewDeepClean)
        #expect(model.deepCleanDisabledReason?.contains("policy") == true)

        model.requestConfirmation()
        #expect(model.pendingConfirmation == nil)
        #expect(model.actionErrorText != nil)
    }

    @Test func inspectGroupsSeparateProtectedHiddenAndFoldersFromPersonalFiles() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Downloads/keep.txt", byteCount: 20)
        try fixture.write("Library/cache.bin", byteCount: 20)
        try fixture.write(".ssh/key", byteCount: 20)
        try fixture.write(".hidden/secret.bin", byteCount: 20)
        try fixture.directory("Documents")

        let model = makeScanModel(
            fixture: fixture,
            policy: scanModelPolicy(protectedRoots: ["Library"])
        )
        model.startScan()
        await model.waitForScanToFinish()
        #expect(model.result?.status == .complete)

        #expect(model.personalCandidates.map(\.name) == ["keep.txt"])
        let kinds = Set(model.inspectGroups.map(\.kind))
        #expect(kinds.contains(.protected))
        #expect(kinds.contains(.hidden))
        #expect(kinds.contains(.folder))

        let folderGroup = try #require(model.inspectGroups.first { $0.kind == .folder })
        #expect(folderGroup.itemCount >= 2)
        #expect(!folderGroup.examples.isEmpty)
        let keepItem = try #require(
            model.result?.items.first { $0.relativePath == "Downloads/keep.txt" }
        )
        #expect(model.disposition(for: keepItem) == .personal)
    }

    @Test func reportRefreshWithTheSameRulesKeepsSelectionAndOpenReview() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        let first = scanModelReport(
            rows: [scanRule(id: "cache-a", bytes: 1_000)]
        )
        let model = makeScanModel(fixture: fixture, report: first)
        model.setRuleSelected("cache-a", true)
        model.requestConfirmation()
        #expect(model.pendingConfirmation != nil)

        // A normal polling refresh changes report bytes but not the rule set.
        // It must not clear the user's selection or close the review sheet.
        let refreshed = scanModelReport(
            rows: [scanRule(id: "cache-a", bytes: 2_000)]
        )
        model.updateReport(refreshed)

        #expect(model.isRuleSelected("cache-a"))
        #expect(model.cleanupRules.first?.reportBytes == 2_000)
        #expect(model.pendingConfirmation?.rules.map(\.id) == ["cache-a"])
        #expect(model.actionErrorText == nil)
    }

    @Test func reportUpdatePrunesRulesThatDisappeared() async throws {
        let fixture = try ExploreTempFixture()
        defer { fixture.cleanup() }

        let report = scanModelReport(
            rows: [scanRule(id: "cache-a", bytes: 1_000)]
        )
        let model = makeScanModel(fixture: fixture, report: report)
        model.setRuleSelected("cache-a", true)
        #expect(model.isRuleSelected("cache-a"))

        model.updateReport(nil)
        #expect(model.selectedRuleIDs.isEmpty)
        #expect(model.cleanupRules.isEmpty)
    }
}
