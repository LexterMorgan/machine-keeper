import Darwin
import Foundation
import MkBarCore
import Observation

// MARK: - Presentation values

/// The three phases of the window. `MacScanStatus` describes a finished
/// result; this enum also covers "not started" and a failure to start.
enum ScanPhase: Equatable {
    case idle
    case scanning
    case finished
    case failed(String)
}

/// One cleanup rule from the last report plus the scan measurement for its
/// target paths. `reportBytes` is what the CLI audit says is eligible;
/// `scannedBytes` is what this read-only scan found under the rule's paths.
struct ScanCleanupRule: Identifiable, Equatable {
    let id: String
    let title: String
    let risk: String
    let reclaim: String
    let isOptIn: Bool
    let app: String?
    let appRunning: Bool
    let reportBytes: Int64
    let reportFileCount: Int
    let scannedBytes: Int64?

    /// A rule is offered only when the report measured something and its app is
    /// not running. The CLI repeats both checks before deleting anything.
    var isSelectable: Bool {
        !appRunning && reportBytes > 0
    }

    var mechanism: String { "Deleted directly" }
}

/// The browser's short label for a row.
enum ScanItemDisposition: Equatable {
    case personal
    case protected
    case hidden
    case package
    case folder
    case outsideHome
    case unverifiable

    var label: String {
        switch self {
        case .personal:
            return "Personal"
        case .protected:
            return "Protected"
        case .hidden:
            return "Hidden"
        case .package:
            return "Package"
        case .folder:
            return "Folder"
        case .outsideHome:
            return "Outside home"
        case .unverifiable:
            return "Inspect only"
        }
    }

    var isInspectOnly: Bool { self != .personal }
}

/// A Deep Clean "Inspect only" group. These are never offered for deletion.
enum ScanInspectKind: String, CaseIterable, Identifiable {
    case system
    case applications
    case otherUsers
    case protected
    case hidden
    case package
    case folder
    case unverifiable

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system:
            return "System and other locations"
        case .applications:
            return "Applications"
        case .otherUsers:
            return "Other users"
        case .protected:
            return "Protected"
        case .hidden:
            return "Hidden"
        case .package:
            return "App bundles and packages"
        case .folder:
            return "Folders (browse only)"
        case .unverifiable:
            return "Unverifiable"
        }
    }

    var symbol: String {
        switch self {
        case .system:
            return "gearshape.2"
        case .applications:
            return "square.grid.2x2"
        case .otherUsers:
            return "person.2"
        case .protected:
            return "lock.shield"
        case .hidden:
            return "eye.slash"
        case .package:
            return "shippingbox"
        case .folder:
            return "folder"
        case .unverifiable:
            return "questionmark.circle"
        }
    }

    var explanation: String {
        switch self {
        case .system:
            return "macOS, system libraries, and other locations outside your home folder."
        case .applications:
            return "Installed applications and their bundles."
        case .otherUsers:
            return "Home folders that belong to other accounts."
        case .protected:
            return "Paths the protection policy marks read-only or on the never-touch list."
        case .hidden:
            return "Hidden files or files inside a hidden folder."
        case .package:
            return "Bundles such as .app, .framework, and Xcode projects. Their contents are not cleanup targets."
        case .folder:
            return "Folders are containers for browsing, not files. Open one to inspect its contents."
        case .unverifiable:
            return "Files the scanner could not offer as independent cleanup, including paths owned by cleanup rules."
        }
    }
}

struct ScanInspectGroup: Identifiable, Equatable, Sendable {
    let kind: ScanInspectKind
    let itemCount: Int
    let bytes: Int64
    let examples: [MacScanItem]

    var id: String { kind.rawValue }
}

/// A wiring error for the injected cleanup bridge. `ReportStore.cleanSelected`
/// returns nil and records a human-readable reason in `cleanError`; the scene
/// adapter can throw this so the Scan outcome shows that reason.
enum ScanBridgeError: Error, LocalizedError, Equatable {
    case cleanupUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .cleanupUnavailable(let detail):
            return detail
        }
    }
}

/// The frozen review shown in the confirmation sheet. Paths, ids, and sizes are
/// exactly what the model will send to the services.
struct ScanConfirmationPlan: Identifiable, Equatable {
    struct Rule: Identifiable, Equatable {
        let id: String
        let title: String
        let reportBytes: Int64
        let isOptIn: Bool

        var mechanism: String { "Deleted directly" }
    }

    struct File: Identifiable, Equatable {
        let id: String
        let url: URL
        let size: Int64
        let allocatedSize: Int64

        var mechanism: String { "Moved to Trash" }
    }

    let id = UUID()
    let rules: [Rule]
    let files: [File]
    let excludedOverlapFiles: [File]
    let rulesWithoutTargetPaths: [String]

    var cleanupBytes: Int64 {
        rules.reduce(0) { $0 + $1.reportBytes }
    }

    var trashBytes: Int64 {
        files.reduce(0) { $0 + $1.size }
    }
}

/// What a confirmed Deep Clean actually did. Frees and Trash moves stay
/// separate: Trash bytes are recoverable and are not free space.
struct ScanCleanupOutcome: Equatable {
    let ruleRows: [CleanRow]
    let ruleErrorText: String?
    let freedBytes: Int64
    let trashResults: [ExploreTrashResult]
    let trashErrorText: String?
    let trashedBytes: Int64
    let ranAt: Date

    var ruleSucceeded: [CleanRow] {
        ruleRows.filter { $0.cleanStatus == .removed }
    }

    var ruleSkipped: [CleanRow] {
        ruleRows.filter {
            $0.cleanStatus == .skippedAppRunning
                || $0.cleanStatus == .optInSkipped
                || $0.cleanStatus == .missing
                || $0.cleanStatus == .wouldRemove
        }
    }

    var ruleFailed: [CleanRow] {
        ruleRows.filter { $0.cleanStatus == .error }
    }

    var trashSucceeded: [ExploreTrashResult] {
        trashResults.filter { $0.outcome == .trashed }
    }

    var trashSkipped: [ExploreTrashResult] {
        trashResults.filter { $0.outcome == .skipped }
    }

    var trashFailed: [ExploreTrashResult] {
        trashResults.filter { $0.outcome == .failed }
    }

    var hasFailures: Bool {
        !ruleFailed.isEmpty || !trashFailed.isEmpty
            || ruleErrorText != nil || trashErrorText != nil
    }
}

struct ScanBreadcrumb: Identifiable, Equatable {
    let title: String
    let relativePath: String?

    var id: String { relativePath ?? "\u{0}root" }
}

// MARK: - Model

/// State for the separate "Scan My Mac" window.
///
/// The model never starts a scan on its own, never schedules one, and has no
/// reference to `ReportStore` or its polling loop. It owns the scan service, the
/// protection policy, the result, and the Deep Clean selection. Deletion is
/// always delegated: cleanup rules go through the injected `cleanRules`
/// closure (the lead wires this to the report guard), and personal files go
/// through `ExploreTrashService` and the native Trash.
@MainActor
@Observable
final class ScanModel {
    typealias CleanRulesAction = @MainActor @Sendable ([String], Bool) async throws -> CleanResult

    /// The default number of browser rows shown at once. Totals and category
    /// summaries always describe the whole scan, never these rows.
    static let defaultDisplayLimit = 500
    static let defaultPersonalDisplayLimit = 500

    let home: URL
    let policy: ProtectionPolicy?
    let policyError: String?
    let displayLimit: Int

    private(set) var report: Report?
    private(set) var cleanupRuleTargets: [String: [String]]
    private(set) var phase: ScanPhase = .idle
    private(set) var progress: MacScanProgress?
    private(set) var result: MacScanResult?
    private(set) var scanErrorText: String?
    private(set) var actionErrorText: String?

    private(set) var filters = ExploreFilters()
    private(set) var inspectedItem: MacScanItem?
    private(set) var currentDirectoryPath: String?
    private(set) var selectedCategory: String?

    private(set) var selectedRuleIDs: Set<String> = []
    private(set) var selectedPersonalFileIDs: Set<String> = []
    private(set) var trashedFileIDs: Set<String> = []

    private(set) var personalDisplayLimit: Int
    private(set) var pendingConfirmation: ScanConfirmationPlan?
    private(set) var isRunningActions = false
    private(set) var lastCleanup: ScanCleanupOutcome?

    /// Increments whenever the scan result changes. The Deep Clean view uses it
    /// as a `.task(id:)` trigger for the rule-size measurement.
    private(set) var metricsRevision = 0
    private(set) var ruleScannedBytes: [String: Int64]?

    @ObservationIgnored private let cleanRules: CleanRulesAction
    @ObservationIgnored private let trashService: ExploreTrashService?
    @ObservationIgnored private let injectedService: MacScanService?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var scanStartedAt: Date?
    private(set) var isCancelling = false
    @ObservationIgnored private var generation = 0

    /// Derived scan state, rebuilt only when a result lands. Keeping these out
    /// of `body` avoids walking the whole item list on every redraw.
    @ObservationIgnored private var itemsByParent: [String: [Int]] = [:]
    private(set) var personalCandidates: [MacScanItem] = []
    private(set) var inspectGroups: [ScanInspectGroup] = []

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        policy: ProtectionPolicy?,
        policyError: String? = nil,
        report: Report? = nil,
        cleanupRuleTargets: [String: [String]] = [:],
        cleanRules: @escaping CleanRulesAction,
        trashService: ExploreTrashService? = nil,
        service: MacScanService? = nil,
        displayLimit: Int = ScanModel.defaultDisplayLimit,
        personalDisplayLimit: Int = ScanModel.defaultPersonalDisplayLimit
    ) {
        let canonicalHome = Self.canonicalHome(home)
        self.home = canonicalHome
        self.policy = policy
        self.policyError = policyError ?? (policy == nil
            ? "The protection policy is unavailable. Scanning still works, but Deep Clean actions are disabled."
            : nil)
        self.report = report
        self.cleanupRuleTargets = cleanupRuleTargets
        self.cleanRules = cleanRules
        self.trashService = trashService ?? policy.map {
            ExploreTrashService(home: canonicalHome, policy: $0)
        }
        self.injectedService = service
        self.displayLimit = max(1, displayLimit)
        self.personalDisplayLimit = max(1, personalDisplayLimit)
    }

    /// The production constructor: load `policy.json` from the app bundle and
    /// fail closed when it cannot be read. The caller supplies the report and
    /// the bridge to the report-guarded cleanup API.
    static func loadDefault(
        report: Report?,
        cleanupRuleTargets: [String: [String]] = [:],
        cleanRules: @escaping CleanRulesAction,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ScanModel {
        do {
            let policy = try ProtectionPolicy.loadBundled()
            return ScanModel(
                home: home,
                policy: policy,
                report: report,
                cleanupRuleTargets: cleanupRuleTargets,
                cleanRules: cleanRules
            )
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            return ScanModel(
                home: home,
                policy: nil,
                policyError: "Could not load policy.json from the app bundle. "
                    + "\(detail) Deep Clean actions are disabled.",
                report: report,
                cleanupRuleTargets: cleanupRuleTargets,
                cleanRules: cleanRules
            )
        }
    }

    // MARK: - Report wiring

    /// Replaces the report snapshot. Selections that no longer exist are
    /// dropped, and an open confirmation is cancelled because its exact list is
    /// no longer current.
    func updateReport(_ report: Report?) {
        guard report != self.report else { return }

        let oldRuleIDs = Self.ruleIDs(in: self.report)
        let newRuleIDs = Self.ruleIDs(in: report)
        self.report = report

        // A poll that only refreshes generatedAt, disk, or rule byte estimates
        // must not churn selections or the Deep Clean measurement. A frozen
        // confirmation stays open; confirmDeepClean revalidates its exact ids.
        guard oldRuleIDs != newRuleIDs else { return }

        pruneSelectionsForCurrentReport()
        invalidateRuleMetrics()
    }

    /// Cleanup target paths by rule id, home-relative or inside-home absolute.
    /// This is also what the scanner receives so personal review never overlaps
    /// a cleanup rule. Missing mappings leave the affected rule's scanned size
    /// unmeasured and make an overlap check fail closed.
    func updateCleanupRuleTargets(_ targets: [String: [String]]) {
        guard targets != cleanupRuleTargets else { return }
        cleanupRuleTargets = targets
        invalidateRuleMetrics()
    }

    // MARK: - Scan lifecycle

    var isScanning: Bool {
        phase == .scanning
    }


    var canStartScan: Bool {
        !isScanning && !isRunningActions && pendingConfirmation == nil
    }

    var resultStatus: MacScanStatus? {
        result?.status
    }

    func startScan() {
        guard canStartScan else { return }

        generation += 1
        let scanGeneration = generation
        scanTask?.cancel()

        phase = .scanning
        isCancelling = false
        scanErrorText = nil
        actionErrorText = nil
        result = nil
        progress = nil
        scanStartedAt = Date()
        lastCleanup = nil
        selectedPersonalFileIDs.removeAll()
        trashedFileIDs.removeAll()
        inspectedItem = nil
        currentDirectoryPath = nil
        selectedCategory = nil
        itemsByParent = [:]
        personalCandidates = []
        inspectGroups = []
        invalidateRuleMetrics()

        let service = makeService()
        let progressBridge: MacScanService.ProgressHandler = { [weak self] sample in
            guard let model = self else { return }
            Task { @MainActor in
                guard model.generation == scanGeneration else { return }
                model.progress = sample
            }
        }
        scanTask = Task { [weak self] in
            let scanResult = await service.scan(progress: progressBridge)

            guard let self, self.generation == scanGeneration else { return }
            await self.finishScan(scanResult)
        }
    }

    /// Stops the cooperative scan. The scanner checks cancellation for every
    /// entry, so the UI normally settles within one entry; the returned result
    /// is `.cancelled` with everything found so far.
    func cancelScan() {
        guard isScanning else { return }
        isCancelling = true
        scanTask?.cancel()
    }

    func waitForScanToFinish() async {
        await scanTask?.value
    }

    private func finishScan(_ scanResult: MacScanResult) async {
        // A natural full scan can retain millions of items. Build the indexes
        // and inspect groups off the main actor so the loading/progress UI
        // remains responsive.
        let homePath = home
        let prepared = await Task.detached(priority: .userInitiated) {
            Self.prepareScan(scanResult, home: homePath)
        }.value

        phase = .finished
        isCancelling = false
        scanStartedAt = nil
        scanTask = nil
        result = scanResult
        scanErrorText = nil
        itemsByParent = prepared.itemsByParent
        personalCandidates = prepared.personalCandidates
        inspectGroups = prepared.inspectGroups

        selectedPersonalFileIDs.removeAll()
        inspectedItem = nil
        currentDirectoryPath = nil
        selectedCategory = nil
        invalidateRuleMetrics()
    }

    private struct PreparedScan: Sendable {
        let itemsByParent: [String: [Int]]
        let personalCandidates: [MacScanItem]
        let inspectGroups: [ScanInspectGroup]
    }

    nonisolated private static func prepareScan(
        _ scanResult: MacScanResult,
        home: URL
    ) -> PreparedScan {
        // Store indices, not copies of the item structs: duplicating every
        // whole-disk row in per-folder arrays would multiply memory.
        let scannedItems = scanResult.items
        var itemsByParent: [String: [Int]] = [:]
        for (index, item) in scannedItems.enumerated() {
            itemsByParent[item.parentPath, default: []].append(index)
        }
        for key in itemsByParent.keys {
            itemsByParent[key]?.sort {
                sizeOrder(scannedItems[$0], scannedItems[$1])
            }
        }

        let personal = scanResult.items
            .filter { $0.isEligiblePersonal && $0.isFile && !$0.isDirectory }
            .sorted(by: sizeOrder)
        return PreparedScan(
            itemsByParent: itemsByParent,
            personalCandidates: personal,
            inspectGroups: makeInspectGroups(items: scanResult.items, home: home)
        )
    }

    private func makeService() -> MacScanService {
        if let injectedService {
            return injectedService
        }
        // Do not exclude every rule-owned path at scan time: a personal file
        // is only overlapping if the user selects the owning cleanup rule.
        // The confirmation path resolves overlap against the selected targets.
        return MacScanService(
            home: home,
            policy: policy,
            cleanupTargetPaths: []
        )
    }

    private func allCleanupTargetPaths() -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        for values in cleanupRuleTargets.values {
            for value in values {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
                paths.append(trimmed)
            }
        }
        return paths
    }

    // MARK: - Coverage and progress

    var elapsed: TimeInterval {
        if let result {
            return max(0, result.finishedAt.timeIntervalSince(result.startedAt))
        }
        guard let scanStartedAt else { return 0 }
        return max(0, Date().timeIntervalSince(scanStartedAt))
    }

    var elapsedText: String {
        Self.durationText(elapsed)
    }

    var coverageNote: String? {
        result?.coverageNote
    }

    var inaccessibleCount: Int {
        result?.inaccessible.count ?? 0
    }

    var excludedCount: Int {
        result?.excluded.count ?? 0
    }

    var inaccessibleExamples: [MacScanInaccessible] {
        Array((result?.inaccessible ?? []).prefix(5))
    }

    var excludedExamples: [MacScanExcluded] {
        Array((result?.excluded ?? []).prefix(5))
    }

    var totalBytes: Int64 {
        result?.totalBytes ?? 0
    }

    var totalFiles: Int {
        result?.totalFiles ?? 0
    }

    var hardLinksSkipped: Int {
        result?.hardLinksSkipped ?? 0
    }

    var statusText: String {
        switch phase {
        case .idle:
            return "Not scanned"
        case .scanning:
            return isCancelling ? "Cancelling…" : "Scanning…"
        case .failed:
            return "Scan failed"
        case .finished:
            switch result?.status {
            case .complete:
                return "Complete"
            case .partial:
                return "Partial"
            case .cancelled:
                return "Cancelled"
            case nil:
                return "Finished"
            }
        }
    }

    // MARK: - Filters and categories

    var hasActiveFilters: Bool { filters.isActive }

    func setFilters(_ newFilters: ExploreFilters) {
        guard newFilters != filters else { return }
        filters = newFilters
    }

    func clearFilters() {
        filters = ExploreFilters()
    }

    var categories: [MacScanCategory] {
        result?.categories ?? []
    }

    var selectedCategoryName: String? { selectedCategory }

    func selectCategory(_ name: String?) {
        guard name != selectedCategory else { return }
        selectedCategory = name
        currentDirectoryPath = nil
        inspectedItem = nil
    }

    // MARK: - Folder browser

    var breadcrumbs: [ScanBreadcrumb] {
        guard let result else { return [] }
        var crumbs = [
            ScanBreadcrumb(
                title: result.root.path == "/" ? "Startup disk" : result.root.lastPathComponent,
                relativePath: nil
            ),
        ]
        guard let currentDirectoryPath else { return crumbs }

        var accumulated: [String] = []
        for component in currentDirectoryPath.split(separator: "/") {
            accumulated.append(String(component))
            crumbs.append(
                ScanBreadcrumb(
                    title: String(component),
                    relativePath: accumulated.joined(separator: "/")
                )
            )
        }
        return crumbs
    }

    var currentFolderTitle: String {
        currentDirectoryPath?.split(separator: "/").last.map(String.init)
            ?? (selectedCategory ?? (result?.root.path == "/" ? "Startup disk" : "Scan root"))
    }

    var currentFolderItems: [MacScanItem] {
        guard let result else { return [] }
        let directoryPath = currentDirectoryURL?.path ?? result.root.path
        let indices = itemsByParent[directoryPath] ?? []
        var items: [MacScanItem] = []
        items.reserveCapacity(indices.count)
        for index in indices {
            let item = result.items[index]
            guard !trashedFileIDs.contains(item.id) else { continue }
            if currentDirectoryPath == nil, let selectedCategory,
               item.category != selectedCategory
            {
                continue
            }
            items.append(item)
        }
        return items
    }

    /// The rows after the filters. Totals in the UI must come from
    /// `result.totalBytes`/`categories`, never from this array.
    var displayItems: [MacScanItem] {
        Self.filtered(currentFolderItems, filters: filters)
    }

    var shownItems: [MacScanItem] {
        Array(displayItems.prefix(displayLimit))
    }

    var displayItemCount: Int { displayItems.count }

    var isDisplayTruncated: Bool {
        displayItemCount > shownItems.count
    }

    var displayTruncationText: String? {
        guard isDisplayTruncated else { return nil }
        return "Showing \(shownItems.count) of \(displayItemCount) items"
    }

    var currentDirectoryURL: URL? {
        guard let result else { return nil }
        guard let currentDirectoryPath else { return result.root }
        var url = result.root
        for component in currentDirectoryPath.split(separator: "/") {
            url.appendPathComponent(String(component), isDirectory: true)
        }
        return url
    }

    func enter(_ item: MacScanItem) {
        guard item.isDirectory else { return }
        currentDirectoryPath = item.relativePath
        selectedCategory = nil
    }

    func goUp() {
        guard let currentDirectoryPath else { return }
        let components = currentDirectoryPath.split(separator: "/")
        if components.count <= 1 {
            self.currentDirectoryPath = nil
        } else {
            self.currentDirectoryPath = components.dropLast().joined(separator: "/")
        }
        inspectedItem = nil
    }

    func navigate(to relativePath: String?) {
        currentDirectoryPath = relativePath
        selectedCategory = nil
        inspectedItem = nil
    }

    /// Opens the containing folder and selects an item found elsewhere (for
    /// example an example in "Inspect only").
    @discardableResult
    func reveal(_ item: MacScanItem) -> Bool {
        guard result != nil else { return false }
        let components = item.relativePath.split(separator: "/")
        currentDirectoryPath = components.count > 1
            ? components.dropLast().joined(separator: "/")
            : nil
        selectedCategory = nil
        inspectedItem = item
        return true
    }

    var inspectedDisposition: ScanItemDisposition? {
        inspectedItem.map { Self.disposition(for: $0) }
    }

    func inspect(_ item: MacScanItem) {
        inspectedItem = item
    }

    func clearInspection() {
        inspectedItem = nil
    }

    func disposition(for item: MacScanItem) -> ScanItemDisposition {
        Self.disposition(for: item)
    }

    func homeRelativePath(for item: MacScanItem) -> String? {
        Self.homeRelativePath(path: item.url.path, homePath: home.path)
    }

    func inspectionFlags(for item: MacScanItem) -> [String] {
        var flags: [String] = []
        if item.isInHome { flags.append("In home") } else { flags.append("Outside home") }
        if item.isHidden { flags.append("Hidden") }
        if item.isInsideHidden { flags.append("Inside hidden folder") }
        if item.isPackage { flags.append("Package") }
        if item.isInsidePackage { flags.append("Inside package") }
        if item.isProtected { flags.append("Protected") }
        if item.isFile { flags.append("Regular file") }
        if item.isDirectory { flags.append("Directory") }
        if item.isEligiblePersonal { flags.append("Eligible for personal review") }
        return flags
    }

    func sizeText(for item: MacScanItem) -> String {
        if item.isDirectory {
            return ByteFormat.string(item.allocatedSize)
        }
        return ByteFormat.string(item.size)
    }

    func allocatedSizeText(for item: MacScanItem) -> String {
        ByteFormat.string(item.allocatedSize)
    }

    // MARK: - Cleanup rules

    var safeCleanupRules: [ScanCleanupRule] {
        cleanupRules.filter { !$0.isOptIn }
    }

    var optInCleanupRules: [ScanCleanupRule] {
        cleanupRules.filter(\.isOptIn)
    }

    var cleanupRules: [ScanCleanupRule] {
        guard let report else { return [] }
        var seen = Set<String>()
        var rules: [ScanCleanupRule] = []

        func append(_ row: RuleRow, isOptIn: Bool) {
            guard seen.insert(row.id).inserted else { return }
            rules.append(
                ScanCleanupRule(
                    id: row.id,
                    title: row.title,
                    risk: row.risk,
                    reclaim: row.reclaim,
                    isOptIn: isOptIn || row.optIn,
                    app: row.app,
                    appRunning: row.appRunning,
                    reportBytes: row.bytes,
                    reportFileCount: row.files,
                    scannedBytes: ruleScannedBytes?[row.id]
                )
            )
        }

        for row in report.rows { append(row, isOptIn: false) }
        for row in report.optInRows { append(row, isOptIn: true) }
        return rules
    }

    var selectedCleanupRules: [ScanCleanupRule] {
        cleanupRules.filter { selectedRuleIDs.contains($0.id) }
    }

    var selectedSafeRuleCount: Int {
        selectedCleanupRules.filter { !$0.isOptIn }.count
    }

    var selectedOptInRuleCount: Int {
        selectedCleanupRules.filter(\.isOptIn).count
    }

    var selectedReportBytes: Int64 {
        selectedCleanupRules.filter(\.isSelectable).reduce(0) { $0 + $1.reportBytes }
    }

    var selectedScannedBytes: Int64 {
        selectedCleanupRules.filter(\.isSelectable).reduce(0) {
            $0 + ($1.scannedBytes ?? 0)
        }
    }

    var selectedRulesWithoutTargetPaths: [String] {
        selectedCleanupRules.compactMap { rule in
            normalizedTargets(forRuleID: rule.id).isEmpty ? rule.id : nil
        }
    }

    var hasRuleTargetMapping: Bool {
        cleanupRuleTargets.values.contains { values in
            values.contains { !normalizedTargetComponents($0).isEmpty }
        }
    }

    var areRuleMeasurementsReady: Bool {
        ruleScannedBytes != nil
    }

    func isRuleSelected(_ id: String) -> Bool {
        selectedRuleIDs.contains(id)
    }

    func setRuleSelected(_ id: String, _ isSelected: Bool) {
        guard let rule = cleanupRules.first(where: { $0.id == id }) else { return }
        if isSelected {
            guard rule.isSelectable else { return }
            selectedRuleIDs.insert(id)
        } else {
            selectedRuleIDs.remove(id)
        }
        if pendingConfirmation != nil { refreshPendingConfirmationAfterSelectionChange() }
    }

    func clearRuleSelection() {
        selectedRuleIDs.removeAll()
        if pendingConfirmation != nil { refreshPendingConfirmationAfterSelectionChange() }
    }

    func scalarSizeText(for rule: ScanCleanupRule) -> String {
        guard let scanned = rule.scannedBytes else {
            if result == nil { return "Not scanned" }
            if !areRuleMeasurementsReady { return "Measuring…" }
            return "No path mapping"
        }
        return ByteFormat.string(scanned)
    }

    /// Measures every rule's target paths against the scan result off the main
    /// actor. The view calls this when Deep Clean appears or the scan changes.
    func prepareRuleMetrics() async {
        guard let result, report != nil, ruleScannedBytes == nil else { return }

        let revision = metricsRevision
        let targets = normalizedTargetsByRule()
        let items = result.items
        let homePath = home.path

        let measured = await Task.detached(priority: .userInitiated) {
            Self.measureRuleBytes(items: items, homePath: homePath, targets: targets)
        }.value
        guard metricsRevision == revision else { return }
        ruleScannedBytes = measured
    }

    private func invalidateRuleMetrics() {
        ruleScannedBytes = nil
        metricsRevision += 1
    }

    private func normalizedTargetsByRule() -> [String: [String]] {
        guard let report else { return [:] }
        let ruleIDs = Set(report.rows.map(\.id)).union(report.optInRows.map(\.id))
        var targets: [String: [String]] = [:]
        for id in ruleIDs {
            let normalized = normalizedTargets(forRuleID: id)
            if !normalized.isEmpty {
                targets[id] = normalized
            }
        }
        return targets
    }

    private func normalizedTargets(forRuleID id: String) -> [String] {
        (cleanupRuleTargets[id] ?? [])
            .compactMap { raw in
                let components = normalizedTargetComponents(raw)
                return components.isEmpty ? nil : components.joined(separator: "/")
            }
    }

    private func normalizedTargetComponents(_ raw: String) -> [String] {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return [] }

        let wasAbsolute = value.hasPrefix("/")
        if value.hasPrefix("~/") {
            value.removeFirst(2)
        } else if value == "~" {
            return []
        } else if wasAbsolute {
            value = String(value.drop(while: { $0 == "/" }))
        }

        var components = value
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        components.removeAll { $0 == "." || $0 == ".." }
        guard !components.isEmpty else { return [] }

        let homeComponents = home.pathComponents.filter { $0 != "/" }
        if wasAbsolute {
            guard components.starts(with: homeComponents) else { return [] }
            components.removeFirst(homeComponents.count)
            return components
        }
        // Match MacScanService's cleanup-prefix rule: a relative path that
        // repeats the home prefix is treated as home-relative.
        if components.starts(with: homeComponents) {
            components.removeFirst(homeComponents.count)
        }
        return components
    }

    nonisolated private static func measureRuleBytes(
        items: [MacScanItem],
        homePath: String,
        targets: [String: [String]]
    ) -> [String: Int64] {
        guard !targets.isEmpty else { return [:] }

        var totals = Dictionary(uniqueKeysWithValues: targets.keys.map { ($0, Int64(0)) })
        let files = items.filter(\.isFile)

        for item in files {
            guard let relative = homeRelativePath(path: item.url.path, homePath: homePath) else {
                continue
            }
            for (ruleID, prefixes) in targets {
                for prefix in prefixes {
                    guard Self.matches(relativePath: relative, prefix: prefix) else { continue }
                    totals[ruleID, default: 0] += item.allocatedSize
                    break
                }
            }
        }
        return totals
    }

    // MARK: - Personal files

    var visiblePersonalCandidates: [MacScanItem] {
        personalCandidates
    }

    var personalCandidateCount: Int {
        personalCandidates.count
    }

    var personalCandidateBytes: Int64 {
        personalCandidates.reduce(0) { $0 + $1.size }
    }

    var shownPersonalCandidates: [MacScanItem] {
        Array(personalCandidates.prefix(personalDisplayLimit))
    }

    var isPersonalListTruncated: Bool {
        personalCandidates.count > shownPersonalCandidates.count
    }

    var personalTruncationText: String? {
        guard isPersonalListTruncated else { return nil }
        return "Showing the largest \(shownPersonalCandidates.count) of \(personalCandidates.count) eligible files"
    }

    func showMorePersonalFiles() {
        personalDisplayLimit += Self.defaultPersonalDisplayLimit
    }

    var selectedPersonalItems: [MacScanItem] {
        personalCandidates.filter { selectedPersonalFileIDs.contains($0.id) }
    }

    var selectedPersonalBytes: Int64 {
        selectedPersonalItems.reduce(0) { $0 + $1.size }
    }

    var overlappingPersonalItems: [MacScanItem] {
        let targets = selectedRuleTargetPaths()
        guard !targets.isEmpty else { return [] }
        return selectedPersonalItems.filter { item in
            guard let relative = homeRelativePath(for: item) else { return false }
            return targets.contains { Self.matches(relativePath: relative, prefix: $0) }
        }
    }

    var effectivePersonalItems: [MacScanItem] {
        let overlapping = Set(overlappingPersonalItems.map(\.id))
        return selectedPersonalItems.filter { !overlapping.contains($0.id) }
    }

    var effectivePersonalBytes: Int64 {
        effectivePersonalItems.reduce(0) { $0 + $1.size }
    }

    var selectedRuleTargetsAreComplete: Bool {
        selectedRulesWithoutTargetPaths.isEmpty
    }

    var effectivePersonalBytesForPlan: Int64 { effectivePersonalBytes }

    func isPersonalFileSelected(_ id: String) -> Bool {
        selectedPersonalFileIDs.contains(id)
    }

    /// Replaces the whole personal-file selection, keeping only files that are
    /// currently eligible. Table selection uses this.
    func replacePersonalSelection(_ ids: Set<String>) {
        let eligible = Set(personalCandidates.map(\.id))
        selectedPersonalFileIDs = ids.intersection(eligible)
        if pendingConfirmation != nil { refreshPendingConfirmationAfterSelectionChange() }
    }

    func clearPersonalSelection() {
        selectedPersonalFileIDs.removeAll()
        if pendingConfirmation != nil { refreshPendingConfirmationAfterSelectionChange() }
    }

    func clearAllSelections() {
        selectedRuleIDs.removeAll()
        selectedPersonalFileIDs.removeAll()
        pendingConfirmation = nil
    }

    private func selectedRuleTargetPaths() -> [String] {
        guard !selectedRuleIDs.isEmpty else { return [] }
        return selectedRuleIDs.flatMap { normalizedTargets(forRuleID: $0) }
    }

    private func refreshPendingConfirmationAfterSelectionChange() {
        // The sheet shows a frozen plan. If the underlying checkboxes change
        // while it is open, close it instead of running a stale list.
        pendingConfirmation = nil
        actionErrorText = "The selection changed. Review the exact list again."
    }

    // MARK: - Deep Clean review

    var canReviewDeepClean: Bool {
        deepCleanDisabledReason == nil
    }

    var deepCleanDisabledReason: String? {
        if isRunningActions {
            return "Deep Clean is already running."
        }
        if policy == nil {
            return policyError ?? "The protection policy is unavailable. Deep Clean is disabled."
        }
        if isScanning {
            return "Wait for the scan to finish or cancel it first."
        }
        if pendingConfirmation != nil {
            return "Finish or cancel the current review."
        }

        let rules = selectedCleanupRules.filter(\.isSelectable)
        let files = effectivePersonalItems
        if rules.isEmpty, files.isEmpty {
            if !selectedPersonalItems.isEmpty, !overlappingPersonalItems.isEmpty {
                return "The selected personal files are inside selected cleanup rule paths. "
                    + "Deselect them or deselect the cleanup rules."
            }
            return "Select cleanup rules or personal files to review."
        }
        if !files.isEmpty, !selectedRuleTargetsAreComplete {
            let ids = selectedRulesWithoutTargetPaths.joined(separator: ", ")
            return "Overlap with cleanup rules cannot be verified because no target paths "
                + "were provided for \(ids). Resolve the rule paths before mixing rule cleanup "
                + "with personal files."
        }
        if !files.isEmpty, trashService == nil, policy != nil {
            return "Trash is unavailable in this build."
        }
        if selectedCleanupRules.contains(where: { !$0.isSelectable }) {
            return "A selected cleanup rule can no longer run. Review the selection."
        }
        return nil
    }

    func requestConfirmation() {
        guard !isRunningActions, pendingConfirmation == nil else { return }
        guard deepCleanDisabledReason == nil else {
            actionErrorText = deepCleanDisabledReason
            return
        }

        let rules = selectedCleanupRules.filter(\.isSelectable)
        let files = effectivePersonalItems
        let overlapping = overlappingPersonalItems

        guard !rules.isEmpty || !files.isEmpty else {
            actionErrorText = deepCleanDisabledReason
                ?? "Select cleanup rules or personal files first."
            return
        }

        if !files.isEmpty, !selectedRuleTargetsAreComplete {
            actionErrorText = deepCleanDisabledReason
            return
        }

        actionErrorText = nil
        pendingConfirmation = ScanConfirmationPlan(
            rules: rules.map {
                ScanConfirmationPlan.Rule(
                    id: $0.id,
                    title: $0.title,
                    reportBytes: $0.reportBytes,
                    isOptIn: $0.isOptIn
                )
            },
            files: files.map(Self.planFile),
            excludedOverlapFiles: overlapping.map(Self.planFile),
            rulesWithoutTargetPaths: selectedRulesWithoutTargetPaths
        )
    }

    func cancelConfirmation() {
        guard !isRunningActions else { return }
        pendingConfirmation = nil
    }

    /// Revalidates the frozen plan against the current report and scan, then
    /// calls the injected services. Nothing is deleted or moved here directly.
    func confirmDeepClean() async {
        guard !isRunningActions, policy != nil, let plan = pendingConfirmation else { return }

        isRunningActions = true
        actionErrorText = nil
        lastCleanup = nil

        let currentRules = Dictionary(
            uniqueKeysWithValues: cleanupRules.map { ($0.id, $0) }
        )
        let validRules = plan.rules.filter { planned in
            guard let rule = currentRules[planned.id] else { return false }
            return rule.isSelectable
        }
        let droppedRuleIDs = plan.rules.map(\.id).filter { id in
            !validRules.contains(where: { $0.id == id })
        }

        let finalRuleIDs = validRules.map(\.id)
        let finalRuleTargets = finalRuleIDs.flatMap { normalizedTargets(forRuleID: $0) }

        let candidates = Dictionary(
            uniqueKeysWithValues: personalCandidates.map { ($0.id, $0) }
        )
        var validFiles: [(plan: ScanConfirmationPlan.File, item: MacScanItem)] = []
        var droppedFileCount = 0
        for planned in plan.files {
            guard let item = candidates[planned.id],
                  item.isEligiblePersonal,
                  item.isFile,
                  !item.isDirectory
            else {
                droppedFileCount += 1
                continue
            }
            if let relative = homeRelativePath(for: item),
               finalRuleTargets.contains(where: { Self.matches(relativePath: relative, prefix: $0) })
            {
                droppedFileCount += 1
                continue
            }
            validFiles.append((planned, item))
        }

        let includeOptIn = validRules.contains { $0.isOptIn }

        var ruleRows: [CleanRow] = []
        var ruleErrorText: String?
        var freedBytes: Int64 = 0
        var rulesRanSuccessfully = false

        if !finalRuleIDs.isEmpty {
            do {
                let cleanResult = try await cleanRules(finalRuleIDs, includeOptIn)
                if cleanResult.dryRun {
                    ruleErrorText = "The cleanup returned a dry run. Nothing was removed."
                } else {
                    ruleRows = cleanResult.results
                    freedBytes = cleanResult.freedBytes
                    rulesRanSuccessfully = true
                }
            } catch {
                ruleErrorText = Self.message(for: error)
            }
        }

        var trashResults: [ExploreTrashResult] = []
        var trashErrorText: String?
        var trashedBytes: Int64 = 0

        if !validFiles.isEmpty {
            guard let trashService else {
                trashErrorText = "Trash is unavailable in this build."
                isRunningActions = false
                pendingConfirmation = nil
                lastCleanup = ScanCleanupOutcome(
                    ruleRows: ruleRows,
                    ruleErrorText: ruleErrorText,
                    freedBytes: freedBytes,
                    trashResults: [],
                    trashErrorText: trashErrorText,
                    trashedBytes: 0,
                    ranAt: Date()
                )
                actionErrorText = trashErrorText
                return
            }

            let files = validFiles.map { entry in
                Self.exploreFile(item: entry.item, home: home)
            }
            trashResults = await trashService.trash(files: files, root: home)

            let sizes = Dictionary(
                uniqueKeysWithValues: validFiles.map { ($0.plan.id, $0.plan.size) }
            )
            let trashedIDs = Set(
                trashResults.filter { $0.outcome == .trashed }.map(\.fileID)
            )
            trashedBytes = trashedIDs.reduce(Int64(0)) { sum, id in
                sum + (sizes[id] ?? 0)
            }

            if !trashedIDs.isEmpty {
                trashedFileIDs.formUnion(trashedIDs)
                selectedPersonalFileIDs.subtract(trashedIDs)
                personalCandidates.removeAll { trashedIDs.contains($0.id) }
                if let inspected = inspectedItem, trashedIDs.contains(inspected.id) {
                    inspectedItem = nil
                }
            }

            let failures = trashResults.filter {
                $0.outcome == .failed || $0.outcome == .skipped
            }
            if !failures.isEmpty {
                trashErrorText = failures.count == 1
                    ? "1 file was not moved to Trash."
                    : "\(failures.count) files were not moved to Trash."
            }
        }

        let failedRuleIDs = Set(
            ruleRows.filter { $0.cleanStatus == .error }.map(\.id)
        )
        if rulesRanSuccessfully, failedRuleIDs.isEmpty {
            selectedRuleIDs.subtract(finalRuleIDs)
        } else if rulesRanSuccessfully {
            selectedRuleIDs.subtract(finalRuleIDs.filter { !failedRuleIDs.contains($0) })
        }

        if !droppedRuleIDs.isEmpty || droppedFileCount > 0 {
            let droppedRules = droppedRuleIDs.isEmpty
                ? ""
                : "\(droppedRuleIDs.count) rule(s)"
            let droppedFiles = droppedFileCount == 0
                ? ""
                : "\(droppedFileCount) file(s)"
            let pieces = [droppedRules, droppedFiles].filter { !$0.isEmpty }
            actionErrorText = "Some selections changed and were skipped: "
                + pieces.joined(separator: " and ") + "."
        }

        lastCleanup = ScanCleanupOutcome(
            ruleRows: ruleRows,
            ruleErrorText: ruleErrorText,
            freedBytes: freedBytes,
            trashResults: trashResults,
            trashErrorText: trashErrorText,
            trashedBytes: trashedBytes,
            ranAt: Date()
        )
        isRunningActions = false
        pendingConfirmation = nil

        if ruleErrorText != nil, actionErrorText == nil {
            actionErrorText = ruleErrorText
        }
    }

    // MARK: - Helpers

    nonisolated private static func planFile(_ item: MacScanItem) -> ScanConfirmationPlan.File {
        ScanConfirmationPlan.File(
            id: item.id,
            url: item.url,
            size: item.size,
            allocatedSize: item.allocatedSize
        )
    }

    nonisolated private static func exploreFile(item: MacScanItem, home: URL) -> ExploreFile {
        let parent = ExplorePath.canonical(item.url.deletingLastPathComponent())
        let homeRelative = Self.homeRelativePath(path: item.url.path, homePath: home.path)
        return ExploreFile(
            url: item.url,
            relativePath: item.relativePath,
            homeRelativePath: homeRelative,
            size: item.size,
            modificationDate: item.modifiedAt,
            identity: item.identity ?? FileIdentity(
                device: 0,
                inode: 0,
                size: item.size,
                modifiedSeconds: 0,
                modifiedNanoseconds: 0
            ),
            parentCanonicalPath: parent.path,
            isProtected: item.isProtected,
            protectionReason: item.protectionReason
        )
    }

    nonisolated private static func filtered(
        _ items: [MacScanItem],
        filters: ExploreFilters
    ) -> [MacScanItem] {
        guard filters.isActive else { return items }
        return items.filter { item in
            filters.matches(
                name: item.name,
                fileExtension: item.url.pathExtension,
                size: item.isDirectory ? item.allocatedSize : item.size,
                modifiedAt: item.modifiedAt
            )
        }
    }

    nonisolated private static func disposition(for item: MacScanItem) -> ScanItemDisposition {
        if item.isEligiblePersonal {
            return .personal
        }
        if !item.isInHome {
            return .outsideHome
        }
        if item.isProtected {
            return .protected
        }
        if item.isHidden || item.isInsideHidden {
            return .hidden
        }
        if item.isPackage || item.isInsidePackage {
            return .package
        }
        if item.isDirectory {
            return .folder
        }
        return .unverifiable
    }

    nonisolated private static func makeInspectGroups(
        items: [MacScanItem],
        home: URL
    ) -> [ScanInspectGroup] {
        struct Accumulator {
            var count = 0
            var bytes: Int64 = 0
            var examples: [MacScanItem] = []
        }

        var accumulators: [ScanInspectKind: Accumulator] = [:]

        for item in items where !item.isEligiblePersonal {
            let kind = inspectKind(for: item, home: home)
            var accumulator = accumulators[kind] ?? Accumulator()
            accumulator.count += 1
            accumulator.bytes += item.allocatedSize
            if accumulator.examples.count < 3 {
                accumulator.examples.append(item)
            } else if let smallest = accumulator.examples.min(by: { $0.allocatedSize < $1.allocatedSize }),
                      item.allocatedSize > smallest.allocatedSize
            {
                accumulator.examples.removeAll { $0.id == smallest.id }
                accumulator.examples.append(item)
            }
            accumulators[kind] = accumulator
        }

        return ScanInspectKind.allCases.compactMap { kind in
            guard let accumulator = accumulators[kind], accumulator.count > 0 else {
                return nil
            }
            return ScanInspectGroup(
                kind: kind,
                itemCount: accumulator.count,
                bytes: accumulator.bytes,
                examples: accumulator.examples.sorted(by: sizeOrder)
            )
        }
    }

    nonisolated private static func inspectKind(for item: MacScanItem, home: URL) -> ScanInspectKind {
        if !item.isInHome {
            let components = item.url.pathComponents.filter { $0 != "/" }
            if components.starts(with: ["Applications"])
                || components.starts(with: ["System", "Applications"])
            {
                return .applications
            }
            if components.starts(with: ["Users"]),
               components.count > 1,
               "/Users/\(components[1])" != home.path
            {
                return .otherUsers
            }
            return .system
        }

        if item.isProtected { return .protected }
        if item.isHidden || item.isInsideHidden { return .hidden }
        if item.isPackage || item.isInsidePackage { return .package }
        if item.isDirectory { return .folder }
        return .unverifiable
    }

    nonisolated private static func sizeOrder(_ lhs: MacScanItem, _ rhs: MacScanItem) -> Bool {
        if lhs.allocatedSize != rhs.allocatedSize {
            return lhs.allocatedSize > rhs.allocatedSize
        }
        let comparison = lhs.name.localizedStandardCompare(rhs.name)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        return lhs.url.path < rhs.url.path
    }

    /// `ExplorePath.canonical` can leave the `/var` -> `/private/var`
    /// bootstrap symlink unresolved, while the scanner and Trash service use
    /// `realpath`. Use the same spelling for every containment and prefix
    /// check in this model.
    nonisolated private static func canonicalHome(_ url: URL) -> URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = url.path.withCString { path in
            Darwin.realpath(path, &buffer)
        }
        guard resolved != nil else { return ExplorePath.canonical(url) }
        let end = buffer.firstIndex(of: 0) ?? buffer.endIndex
        let path = String(
            decoding: buffer[..<end].map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
        return URL(fileURLWithPath: path)
    }

    nonisolated private static func homeRelativePath(path: String, homePath: String) -> String? {
        if path == homePath { return "" }
        if homePath == "/" {
            return path.hasPrefix("/") ? String(path.dropFirst()) : nil
        }
        let prefix = homePath.hasSuffix("/") ? homePath : homePath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    nonisolated private static func matches(relativePath: String, prefix: String) -> Bool {
        relativePath == prefix || relativePath.hasPrefix(prefix + "/")
    }

    nonisolated private static func durationText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 {
            return "\(total)s"
        }
        let minutes = total / 60
        let remainder = total % 60
        if minutes < 60 {
            return "\(minutes)m \(remainder)s"
        }
        let hours = minutes / 60
        return "\(hours)h \(minutes % 60)m"
    }

    nonisolated private static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    nonisolated private static func ruleIDs(in report: Report?) -> Set<String> {
        guard let report else { return [] }
        return Set(report.rows.map(\.id)).union(report.optInRows.map(\.id))
    }

    private func pruneSelectionsForCurrentReport() {
        let validRuleIDs: Set<String>
        if let report {
            validRuleIDs = Set(report.rows.map(\.id)).union(report.optInRows.map(\.id))
        } else {
            validRuleIDs = []
        }
        selectedRuleIDs.formIntersection(validRuleIDs)

        let eligible = Set(personalCandidates.map(\.id))
        selectedPersonalFileIDs.formIntersection(eligible)
    }
}
