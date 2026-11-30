import Foundation
import MkBarCore
import Observation

@MainActor
@Observable
final class ReportStore {
    static let shared = ReportStore()

    private(set) var report: Report?
    private(set) var summary: ReportSummary?
    private(set) var errorMessage: String?
    private(set) var setupHint: String?
    private(set) var isLoading = false
    private(set) var lastUpdated: Date?
    private(set) var cleanPreview: CleanResult?
    private(set) var isPreviewing = false
    private(set) var previewError: String?
    private(set) var isCleaning = false
    private(set) var cleanOutcome: String?
    private(set) var cleanOutcomeDetail: String?
    private(set) var cleanOutcomeIsSuccess = false
    private(set) var cleanError: String?

    private let service: MKService
    private var pollingTask: Task<Void, Never>?
    private var refreshInFlight = false

    init(service: MKService = MKService()) {
        self.service = service
    }

    var isBusy: Bool { isLoading || isPreviewing || isCleaning }
    var safeRuleCount: Int { summary?.safeRuleIDs.count ?? 0 }
    var hasSafeRules: Bool { safeRuleCount > 0 }

    /// Starts over with the current settings, so callers do not have to know
    /// whether a loop was already running.
    func startPolling() {
        restartPolling()
    }

    /// Applies changes to the refresh interval and pause switch immediately.
    func restartPolling() {
        stopPolling()

        let settings = AppSettings.shared
        guard !settings.pauseRefresh, settings.refreshInterval.seconds != nil else {
            return
        }

        // The store is a singleton that lives as long as the app; capturing it
        // strongly is the honest lifetime here.
        pollingTask = Task {
            await refresh()

            while !Task.isCancelled {
                let current = AppSettings.shared
                guard !current.pauseRefresh, let seconds = current.refreshInterval.seconds else {
                    break
                }

                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }

                let afterSleep = AppSettings.shared
                guard !afterSleep.pauseRefresh, afterSleep.refreshInterval.seconds != nil else {
                    break
                }
                await refresh()
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    func refreshIfStale(maxAge: TimeInterval = 30) async {
        if let lastUpdated, Date().timeIntervalSince(lastUpdated) < maxAge { return }
        await refresh()
    }

    func refresh() async {
        // A poll must not replace the report while a clean or dry run is
        // measuring it. Operations refresh explicitly when they finish.
        guard !isCleaning, !isPreviewing else { return }
        await loadReport(clearingCleanOutcome: true)
    }

    func previewClean() async {
        if cleanPreview != nil {
            dismissPreview()
            return
        }
        guard !isPreviewing, !isCleaning else { return }

        isPreviewing = true
        previewError = nil
        defer { isPreviewing = false }

        do {
            cleanPreview = try await service.previewClean()
        } catch {
            cleanPreview = nil
            previewError = Self.inlineDescription(error)
        }
    }

    func dismissPreview() {
        cleanPreview = nil
        previewError = nil
    }

    func cleanSafe() async {
        guard !isCleaning else { return }

        // `summary` already excludes opt-in rows; repeat the exclusion here so
        // this call can never widen if the summary changes. Opt-in rules only
        // run through `cleanOptIn`.
        let optInIDs = Set(report?.optInRows.map(\.id) ?? [])
        let ids = (summary?.safeRuleIDs ?? []).filter { !optInIDs.contains($0) }
        guard !ids.isEmpty else {
            clearCleanOutcome()
            cleanError = "Nothing safe to clean right now."
            return
        }

        await runClean(ids: ids, includeOptIn: false)
    }

    /// Cleans only opt-in rule ids that came from the current report. The
    /// caller supplies the explicit selection; this method never infers one.
    func cleanOptIn(ruleIDs: [String]) async {
        guard !isCleaning else { return }

        var seen = Set<String>()
        let ids = ruleIDs.compactMap { raw -> String? in
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return id
        }

        guard !ids.isEmpty else {
            clearCleanOutcome()
            cleanError = "No opt-in rules were selected."
            return
        }

        guard let report else {
            clearCleanOutcome()
            cleanError = "Refresh before cleaning opt-in rules."
            return
        }

        // Defense in depth: only ids the engine itself marked as opt-in are
        // allowed through, even if a view asks for something else.
        let optInIDs = Set(report.optInRows.map(\.id))
        guard ids.allSatisfy(optInIDs.contains) else {
            clearCleanOutcome()
            cleanError = "Only opt-in rules from the current report can be cleaned. Refresh and try again."
            return
        }

        await runClean(ids: ids, includeOptIn: true)
    }

    /// Cleans an explicit set of rule ids selected by Scan My Mac.
    ///
    /// Every id must exist in the current report. If any selected row is
    /// opt-in, the caller must explicitly set `includeOptIn`; the CLI guard
    /// still re-validates the ids and running apps at deletion time.
    @discardableResult
    func cleanSelected(ruleIDs: [String], includeOptIn: Bool) async -> CleanResult? {
        guard !isCleaning else { return nil }

        var seen = Set<String>()
        let ids = ruleIDs.compactMap { raw -> String? in
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return id
        }
        guard !ids.isEmpty else {
            clearCleanOutcome()
            cleanError = "No cleanup rules were selected."
            return nil
        }
        guard let report else {
            clearCleanOutcome()
            cleanError = "Refresh before cleaning selected rules."
            return nil
        }

        // `Report.rows` already contains opt-in rows; `optInRows` is a
        // filtered subset. Deduplicate so a report with opt-in rules cannot
        // trap on duplicate ids.
        var byID: [String: RuleRow] = [:]
        for row in report.rows {
            byID[row.id] = row
        }
        for row in report.optInRows {
            byID[row.id] = row
        }
        guard ids.allSatisfy({ byID[$0] != nil }) else {
            clearCleanOutcome()
            cleanError = "Only rules in the current report can be cleaned. Refresh and try again."
            return nil
        }
        let hasOptIn = ids.contains { byID[$0]?.optIn == true }
        guard !hasOptIn || includeOptIn else {
            clearCleanOutcome()
            cleanError = "Those rules are opt-in. Confirm them explicitly before cleaning."
            return nil
        }

        return await runClean(ids: ids, includeOptIn: includeOptIn)
    }

    /// The shared tail of a clean: one in-flight flag, the same outcome
    /// rendering, and a post-clean read that polling cannot replace.
    @discardableResult
    private func runClean(ids: [String], includeOptIn: Bool) async -> CleanResult? {
        isCleaning = true
        clearCleanOutcome()
        cleanError = nil

        var cleanResult: CleanResult?
        do {
            let result = try await service.clean(ruleIDs: ids, includeOptIn: includeOptIn)
            cleanResult = result
            applyCleanOutcome(result)
            dismissPreview()
        } catch {
            cleanError = Self.inlineDescription(error)
        }

        // Keep isCleaning true through the final read: it blocks polling, and
        // the refresh preserves the outcome this operation just recorded.
        await refreshAfterClean()
        isCleaning = false
        return cleanResult
    }

    // MARK: - Report loading

    private func loadReport(clearingCleanOutcome: Bool) async {
        guard !refreshInFlight else { return }

        refreshInFlight = true
        isLoading = true
        defer {
            refreshInFlight = false
            isLoading = false
        }

        if clearingCleanOutcome {
            clearCleanOutcome()
        }

        do {
            let fresh = try await service.loadReport()
            report = fresh
            summary = fresh.summary()
            errorMessage = nil
            setupHint = nil
            lastUpdated = Date()
            NotificationManager.shared.evaluate(report: fresh, settings: AppSettings.shared)
        } catch {
            // Keep the last good report and summary on screen; only the status
            // line changes.
            let described = Self.describe(error)
            errorMessage = described.message
            setupHint = described.hint
        }
    }

    /// A poll may already be reading when a clean finishes. Let it drain so
    /// the post-clean read is not silently dropped.
    private func refreshAfterClean() async {
        while refreshInFlight {
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
        }
        await loadReport(clearingCleanOutcome: false)
    }

    // MARK: - Clean outcome

    /// `mk clean` exits 0 even when individual rules fail or are skipped, so
    /// the result rows decide whether this was a clean success.
    private func applyCleanOutcome(_ result: CleanResult) {
        let errors = result.results.filter { $0.cleanStatus == .error }
        let skipped = result.results.filter {
            $0.cleanStatus == .skippedAppRunning || $0.cleanStatus == .optInSkipped
        }

        cleanOutcomeDetail = errors
            .compactMap(\.error)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        let freed = ByteFormat.string(result.freedBytes)
        let failed = errors.count == 1 ? "1 rule failed" : "\(errors.count) rules failed"

        if result.freedBytes > 0, errors.isEmpty {
            cleanOutcome = "Freed \(freed)"
            cleanOutcomeIsSuccess = true
            return
        }

        cleanOutcomeIsSuccess = false
        if result.freedBytes > 0 {
            let skippedPart = skipped.isEmpty ? "" : "\(skipped.count) skipped, "
            cleanOutcome = "Freed \(freed) — \(skippedPart)\(failed)."
        } else if errors.isEmpty {
            cleanOutcome = skipped.isEmpty
                ? "Nothing removed — nothing was left to clean."
                : "Nothing removed — \(skipped.count) skipped."
        } else {
            let skippedPart = skipped.isEmpty ? "" : "\(skipped.count) skipped, "
            cleanOutcome = "Nothing removed — \(skippedPart)\(failed)."
        }
    }

    private func clearCleanOutcome() {
        cleanOutcome = nil
        cleanOutcomeDetail = nil
        cleanOutcomeIsSuccess = false
    }

    // MARK: - Errors

    private static func describe(_ error: Error) -> (message: String, hint: String?) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return (message, (error as? LocatorError)?.setupHint)
    }

    private static func inlineDescription(_ error: Error) -> String {
        let described = describe(error)
        guard let hint = described.hint, !hint.isEmpty else { return described.message }
        return "\(described.message) \(hint)"
    }
}
