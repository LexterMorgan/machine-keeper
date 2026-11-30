import MkBarCore
import SwiftUI

/// The separate "Scan My Mac" window.
///
/// It is intentionally user-driven: nothing starts at launch or on appear, and
/// there is no schedule or `ReportStore` polling here. Deep Clean only asks the
/// injected services after the confirmation sheet lists exact ids, paths, and
/// sizes.
struct ScanView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case overview
        case deepClean

        var id: String { rawValue }

        var title: String {
            switch self {
            case .overview:
                return "Overview"
            case .deepClean:
                return "Deep Clean"
            }
        }

        var symbol: String {
            switch self {
            case .overview:
                return "magnifyingglass"
            case .deepClean:
                return "sparkles"
            }
        }
    }

    @State private var model: ScanModel
    @State private var tab: Tab = .overview
    @State private var tableSelection: Set<String> = []

    @State private var filename = ""
    @State private var extensionText = ""
    @State private var minimumSizeMB = 0
    @State private var modifiedAfterEnabled = false
    @State private var modifiedAfterDate = Date()

    private let reportSource: Report?

    init(model: ScanModel) {
        _model = State(initialValue: model)
        reportSource = nil
    }

    /// Convenience wiring for the scene owner. The caller passes the current
    /// report snapshot and the report-guarded cleanup bridge; this view never
    /// starts polling and never calls the CLI directly.
    init(
        report: Report?,
        cleanupRuleTargets: [String: [String]] = [:],
        cleanRules: @escaping ScanModel.CleanRulesAction
    ) {
        reportSource = report
        _model = State(initialValue: ScanModel.loadDefault(
            report: report,
            cleanupRuleTargets: cleanupRuleTargets,
            cleanRules: cleanRules
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            tabPicker
            Divider()
            content
        }
        .frame(minWidth: 980, idealWidth: 1160, minHeight: 650, idealHeight: 780)
        .sheet(isPresented: confirmationBinding) {
            confirmationSheet
        }
        .onChange(of: reportSource) { _, newReport in
            model.updateReport(newReport)
        }
        .onChange(of: tableSelection) { _, selection in
            guard let id = selection.first,
                  let item = model.displayItems.first(where: { $0.id == id })
            else { return }
            model.inspect(item)
        }
        .onChange(of: model.currentDirectoryPath) { _, _ in
            tableSelection.removeAll()
        }
        .onChange(of: model.selectedCategoryName) { _, _ in
            tableSelection.removeAll()
        }
        .onChange(of: tab) { _, _ in
            tableSelection.removeAll()
        }
        .onChange(of: filename) { _, _ in
            applyFilters()
        }
        .onChange(of: extensionText) { _, _ in
            applyFilters()
        }
        .onChange(of: minimumSizeMB) { _, _ in
            applyFilters()
        }
        .onChange(of: modifiedAfterEnabled) { _, _ in
            applyFilters()
        }
        .onChange(of: modifiedAfterDate) { _, _ in
            applyFilters()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Scan My Mac")
                    .font(.title2.weight(.semibold))
                Text(headerDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if model.isScanning {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)

                Button("Cancel") {
                    model.cancelScan()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(model.isCancelling)
                .help("Stop the scan. Entries already read stay available.")
                .accessibilityLabel("Cancel scan")
            }

            Button {
                model.startScan()
            } label: {
                Label(
                    model.result == nil ? "Start Scan" : "Scan Again",
                    systemImage: "magnifyingglass"
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .keyboardShortcut("r", modifiers: [.command])
            .disabled(!model.canStartScan)
            .help("Read the startup disk's file sizes. Nothing is changed by a scan.")
            .accessibilityLabel(model.result == nil ? "Start scanning this Mac" : "Scan this Mac again")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var headerDetail: String {
        switch model.phase {
        case .scanning:
            return model.isCancelling
                ? "Stopping the scan…"
                : "Scanning the startup disk. Metadata only; no file contents are opened."
        case .finished:
            let bytes = ByteFormat.string(model.totalBytes)
            let files = model.totalFiles.formatted()
            return "\(model.statusText) scan · \(bytes) · \(files) files. Open Deep Clean to review cleanup."
        case .failed:
            return model.scanErrorText ?? "The scan could not start."
        case .idle:
            return "Read-only scan of this Mac. Starts only when you press Start Scan."
        }
    }

    private var tabPicker: some View {
        Picker("Section", selection: $tab) {
            ForEach(Tab.allCases) { tab in
                Label(tab.title, systemImage: tab.symbol)
                    .tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityLabel("Scan window section")
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .overview:
            overview
        case .deepClean:
            deepClean
        }
    }

    // MARK: - Overview

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            notices

            coverageCard

            HStack(alignment: .top, spacing: 0) {
                categorySidebar
                    .frame(width: 250)

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    filterBar
                    breadcrumbBar
                    browser
                }
                .padding(.leading, 12)

                if model.inspectedItem != nil {
                    Divider()
                    inspector
                        .frame(width: 300)
                        .padding(.leading, 12)
                }
            }
        }
        .padding(16)
    }

    // MARK: Notices

    @ViewBuilder
    private var notices: some View {
        if let policyError = model.policyError {
            notice(
                icon: "exclamationmark.triangle.fill",
                tint: .orange,
                title: "Protection policy unavailable",
                detail: policyError
            )
        }

        if let scanError = model.scanErrorText {
            notice(
                icon: "exclamationmark.octagon.fill",
                tint: .red,
                title: "The scan failed",
                detail: scanError
            )
        }

        if let actionError = model.actionErrorText {
            notice(
                icon: "info.circle.fill",
                tint: .orange,
                title: "Deep Clean",
                detail: actionError
            )
        }
    }

    private func notice(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(8)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }

    // MARK: Coverage

    private var coverageCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    statusPill

                    if model.isScanning {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)

                        if let progress = model.progress {
                            Text("\(progress.entries.formatted()) entries · \(ByteFormat.string(progress.bytes))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Starting…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)

                        Text("Elapsed \(model.elapsedText)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if model.result != nil {
                        coverageMetrics
                    } else {
                        Text("Nothing scanned yet. The scan is read-only and only runs when you ask.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                    }
                }

                if model.isScanning, let progress = model.progress {
                    Text(progress.currentPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(progress.currentPath)
                        .accessibilityLabel("Current path \(progress.currentPath)")
                }

                if let coverageNote = model.coverageNote {
                    Text(coverageNote)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let outcome = model.lastCleanup,
                   outcome.freedBytes > 0 || outcome.trashedBytes > 0
                {
                    Text(
                        "Totals above describe the scan itself. Since then, "
                            + "\(ByteFormat.string(outcome.freedBytes)) was freed by rules and "
                            + "\(ByteFormat.string(outcome.trashedBytes)) moved to Trash. Scan again for fresh sizes."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if model.result != nil {
                    coverageDetails
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Coverage", systemImage: "gauge.with.dots.needle.67percent")
                .font(.caption.weight(.semibold))
        }
    }

    private var statusPill: some View {
        Text(model.statusText)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .foregroundStyle(statusTint)
            .background(statusTint.opacity(0.14), in: Capsule())
            .accessibilityLabel("Scan status \(model.statusText)")
    }

    private var statusTint: Color {
        if case .scanning = model.phase {
            return .blue
        }
        if case .failed = model.phase {
            return .red
        }
        switch model.result?.status {
        case .complete:
            return .green
        case .partial:
            return .orange
        case .cancelled:
            return .secondary
        case nil:
            return .secondary
        }
    }

    private var coverageMetrics: some View {
        HStack(spacing: 22) {
            coverageMetric("Total size", ByteFormat.string(model.totalBytes))
            coverageMetric("Files", model.totalFiles.formatted())
            coverageMetric("Elapsed", model.elapsedText)
            coverageMetric("Entries", model.progress?.entries.formatted() ?? "—")

            Spacer(minLength: 8)

            coverageMetric("Inaccessible", model.inaccessibleCount.formatted())
            coverageMetric("Excluded", model.excludedCount.formatted())
        }
    }

    private func coverageMetric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var coverageDetails: some View {
        if model.hardLinksSkipped > 0 {
            Text("\(model.hardLinksSkipped.formatted()) duplicate hard link(s) were counted once.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        if model.inaccessibleCount > 0 {
            DisclosureGroup {
                ScrollView {
                    coveragePathList(
                        entries: model.inaccessibleExamples.map { ($0.path, $0.reason) },
                        remaining: model.inaccessibleCount - model.inaccessibleExamples.count
                    )
                }
                .frame(maxHeight: 120)
            } label: {
                Label(
                    "\(model.inaccessibleCount.formatted()) inaccessible location(s)",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
            }
        }

        if model.excludedCount > 0 {
            DisclosureGroup {
                ScrollView {
                    coveragePathList(
                        entries: model.excludedExamples.map { ($0.path, $0.reason) },
                        remaining: model.excludedCount - model.excludedExamples.count
                    )
                }
                .frame(maxHeight: 120)
            } label: {
                Label(
                    "\(model.excludedCount.formatted()) deliberately excluded path(s)",
                    systemImage: "nosign"
                )
                .font(.caption)
            }
        }
    }

    private func coveragePathList(entries: [(String, String)], remaining: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.0)
                        .font(.caption2.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(entry.0)
                    Text(entry.1)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if remaining > 0 {
                Text("and \(remaining.formatted()) more")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: Category sidebar

    private var categorySidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Categories")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if model.result == nil {
                Text("Categories appear after the scan.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        categoryRow(
                            title: "All categories",
                            subtitle: "\(model.totalFiles.formatted()) files",
                            bytes: model.totalBytes,
                            selected: model.selectedCategoryName == nil
                                && model.currentDirectoryPath == nil
                        ) {
                            model.selectCategory(nil)
                        }

                        ForEach(model.categories) { category in
                            categoryRow(
                                title: category.name,
                                subtitle: "\(category.itemCount.formatted()) files",
                                bytes: category.bytes,
                                selected: model.selectedCategoryName == category.name
                                    && model.currentDirectoryPath == nil
                            ) {
                                model.selectCategory(category.name)
                            }
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            Text("Totals are for the whole scan, not the visible rows.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func categoryRow(
        title: String,
        subtitle: String,
        bytes: Int64,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Text(ByteFormat.string(bytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                selected ? Color.accentColor.opacity(0.16) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(subtitle), \(ByteFormat.string(bytes))")
    }

    // MARK: Filters

    private var filterBar: some View {
        GroupBox {
            HStack(alignment: .bottom, spacing: 9) {
                filterField("Name contains") {
                    TextField("report", text: $filename)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Filename contains")
                        .frame(minWidth: 120)
                }

                filterField("Extension") {
                    TextField("txt", text: $extensionText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("File extension")
                        .frame(width: 72)
                }

                filterField("Min size (MB)") {
                    TextField("0", value: $minimumSizeMB, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Minimum size in megabytes")
                        .frame(width: 66)
                }

                filterField("Modified after") {
                    HStack(spacing: 5) {
                        Toggle("", isOn: $modifiedAfterEnabled)
                            .labelsHidden()
                            .toggleStyle(.checkbox)
                            .accessibilityLabel("Filter by modification date")

                        DatePicker(
                            "",
                            selection: $modifiedAfterDate,
                            displayedComponents: .date
                        )
                        .labelsHidden()
                        .disabled(!modifiedAfterEnabled)
                        .accessibilityLabel("Modified after date")
                    }
                }

                Spacer(minLength: 4)

                Button("Clear") {
                    clearFilters()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!hasFilterInput)
                .help("Clear all filters")
                .accessibilityLabel("Clear filters")
            }
            .padding(.top, 2)
        } label: {
            Label(
                "Filters",
                systemImage: model.hasActiveFilters
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle"
            )
            .font(.caption.weight(.semibold))
        }
        .disabled(model.result == nil)
    }

    private var hasFilterInput: Bool {
        !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !extensionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || minimumSizeMB > 0
            || modifiedAfterEnabled
    }

    private func filterField<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func applyFilters() {
        let afterDate = modifiedAfterEnabled
            ? Calendar.current.startOfDay(for: modifiedAfterDate)
            : nil
        let minimumBytes: Int64?
        if minimumSizeMB > 0 {
            let (bytes, overflow) = Int64(minimumSizeMB)
                .multipliedReportingOverflow(by: 1_048_576)
            minimumBytes = overflow ? Int64.max : bytes
        } else {
            minimumBytes = nil
        }

        model.setFilters(
            ExploreFilters(
                filenameContains: filename,
                fileExtension: extensionText,
                minimumSizeBytes: minimumBytes,
                modifiedAfter: afterDate
            )
        )
    }

    private func clearFilters() {
        filename = ""
        extensionText = ""
        minimumSizeMB = 0
        modifiedAfterEnabled = false
        model.clearFilters()
    }

    // MARK: Breadcrumbs and browser

    private var breadcrumbBar: some View {
        HStack(alignment: .center, spacing: 4) {
            ForEach(model.breadcrumbs.indices, id: \.self) { index in
                if index > 0 {
                    Text("/")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                let crumb = model.breadcrumbs[index]
                Button(crumb.title) {
                    model.navigate(to: crumb.relativePath)
                }
                .buttonStyle(.link)
                .font(.caption)
                .lineLimit(1)
                .disabled(crumb.relativePath == model.currentDirectoryPath)
            }

            Spacer(minLength: 8)

            if model.currentDirectoryPath != nil {
                Button("Up") {
                    model.goUp()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Go to parent folder")
            }

            if let inspected = model.inspectedItem, inspected.isDirectory {
                Button("Open Folder") {
                    model.enter(inspected)
                    tableSelection.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Open inspected folder")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder path")
    }

    @ViewBuilder
    private var browser: some View {
        if model.isScanning {
            statusPanel(
                icon: "magnifyingglass",
                title: "Scanning…",
                detail: "Entries stream in as they are read. Use Cancel to stop early; what was found remains inspectable."
            )
        } else if model.result == nil {
            statusPanel(
                icon: "internaldrive",
                title: "Ready to scan",
                detail: "Press Start Scan to read the startup disk. The scan only reads metadata and changes nothing."
            )
        } else if model.displayItemCount == 0 {
            statusPanel(
                icon: "line.3.horizontal.decrease.circle",
                title: "Nothing to show here",
                detail: model.hasActiveFilters
                    ? "Clear or adjust the filters. The whole-scan totals above still include this folder."
                    : "This folder has no readable entries in the scan."
            )
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Table(model.shownItems, selection: $tableSelection) {
                    TableColumn("Name") { item in
                        HStack(spacing: 6) {
                            Image(systemName: item.isDirectory ? "folder.fill" : "doc")
                                .font(.caption)
                                .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                            Text(item.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(item.name)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            open(item)
                        }
                        .contextMenu {
                            if item.isDirectory {
                                Button("Open Folder") {
                                    open(item)
                                }
                            }
                            Button("Inspect") {
                                model.inspect(item)
                                tableSelection = [item.id]
                            }
                        }
                        .accessibilityLabel("\(item.isDirectory ? "Folder" : "File") \(item.name)")
                    }
                    .width(min: 190, ideal: 300)

                    TableColumn("Allocated") { item in
                        Text(ByteFormat.string(item.allocatedSize))
                            .font(.caption.monospacedDigit())
                            .accessibilityLabel("Allocated size \(ByteFormat.string(item.allocatedSize))")
                    }
                    .width(min: 76, ideal: 92)

                    TableColumn("Modified") { item in
                        Text(
                            item.modifiedAt.formatted(
                                date: .abbreviated,
                                time: .shortened
                            )
                        )
                        .font(.caption.monospacedDigit())
                    }
                    .width(min: 118, ideal: 140)

                    TableColumn("Category") { item in
                        Text(item.category)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 76, ideal: 100)

                    TableColumn("Status") { item in
                        statusLabel(for: item)
                    }
                    .width(min: 112, ideal: 150)
                }
                .frame(minHeight: 220, maxHeight: .infinity)
                .accessibilityLabel("Scanned folders and files")

                if let truncation = model.displayTruncationText {
                    Text(truncation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(truncation)
                }
            }
        }
    }

    private func open(_ item: MacScanItem) {
        if item.isDirectory {
            model.enter(item)
            tableSelection.removeAll()
        } else {
            model.inspect(item)
            tableSelection = [item.id]
        }
    }

    @ViewBuilder
    private func statusLabel(for item: MacScanItem) -> some View {
        if item.isEligiblePersonal {
            Label("Personal", systemImage: "person.crop.circle")
                .font(.caption)
                .foregroundStyle(.green)
        } else if item.isProtected {
            Label("Protected", systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        } else {
            Label(
                model.disposition(for: item).label,
                systemImage: item.isDirectory ? "folder" : "eye"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func statusPanel(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 440)
        }
        .frame(maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: Inspector

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Inspector")
                    .font(.headline)
                Spacer(minLength: 4)
                Button {
                    model.clearInspection()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Close inspector")
                .accessibilityLabel("Close inspector")
            }

            if let item = model.inspectedItem {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.name)
                            .font(.headline)
                            .lineLimit(2)
                            .textSelection(.enabled)

                        Text(item.url.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)

                        inspectorRow("Kind", item.isDirectory ? "Folder" : "File")
                        inspectorRow("Logical size", ByteFormat.string(item.size))
                        inspectorRow("Allocated", ByteFormat.string(item.allocatedSize))
                        inspectorRow("Category", item.category)
                        inspectorRow(
                            "Modified",
                            item.modifiedAt.formatted(date: .abbreviated, time: .shortened)
                        )
                        inspectorRow("Status", model.disposition(for: item).label)

                        if let relative = model.homeRelativePath(for: item), !relative.isEmpty {
                            inspectorRow("In home", "~/\(relative)")
                        }

                        if let reason = item.protectionReason {
                            Text(reason)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let identity = item.identity {
                            inspectorRow("Device", "\(identity.device)")
                            inspectorRow("Inode", "\(identity.inode)")
                        }

                        Text(model.inspectionFlags(for: item).joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if item.isEligiblePersonal {
                            Button {
                                model.replacePersonalSelection(
                                    model.selectedPersonalFileIDs.union([item.id])
                                )
                                tab = .deepClean
                            } label: {
                                Label("Select for Deep Clean", systemImage: "checkmark.circle")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Add this file to the personal files review list")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inspector")
    }

    private func inspectorRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Deep Clean

    private var deepClean: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    notices
                    deepCleanIntro
                    cleanupRulesSection
                    personalFilesSection
                    inspectOnlySection
                    if let outcome = model.lastCleanup {
                        lastOutcomeSection(outcome)
                    }
                }
                .padding(16)
            }

            Divider()
            deepCleanFooter
        }
        .task(id: model.metricsRevision) {
            await model.prepareRuleMetrics()
        }
    }

    private var deepCleanIntro: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.title3)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text("Deep Clean")
                    .font(.title3.weight(.semibold))
                Text(
                    "Nothing is selected initially. Rules delete their own targets through mk; "
                        + "personal files move to the native Trash. Review the exact list before anything runs."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Cleanup rules

    private var cleanupRulesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if model.report == nil {
                    emptyLine(
                        "No report loaded. Open the Machine Keeper panel and refresh before reviewing cleanup rules."
                    )
                } else if model.cleanupRules.isEmpty {
                    emptyLine("The current report has no cleanup rules.")
                } else {
                    Text(
                        "Scanned is what this read-only scan found under the rule's paths. "
                            + "Eligible is the last report's cleanup estimate. Both are shown; "
                            + "mk rechecks every target before deleting."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    if !model.safeCleanupRules.isEmpty {
                        ruleGroupHeader("Safe rules", count: model.safeCleanupRules.count)
                        ForEach(model.safeCleanupRules) { rule in
                            ruleRow(rule)
                            if rule.id != model.safeCleanupRules.last?.id {
                                Divider()
                            }
                        }
                    }

                    if !model.optInCleanupRules.isEmpty {
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(model.optInCleanupRules) { rule in
                                    ruleRow(rule)
                                    if rule.id != model.optInCleanupRules.last?.id {
                                        Divider()
                                    }
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            HStack {
                                Label("Opt-in rules", systemImage: "exclamationmark.shield")
                                    .font(.caption.weight(.semibold))
                                Spacer(minLength: 4)
                                Text("\(model.optInCleanupRules.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Cleanup rules", systemImage: "sparkles")
                .font(.caption.weight(.semibold))
        }
        .disabled(model.isRunningActions || model.isScanning)
    }

    private func ruleGroupHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.caption.weight(.semibold))
            Text("\(count)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private func ruleRow(_ rule: ScanCleanupRule) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Toggle(
                "",
                isOn: Binding(
                    get: { model.isRuleSelected(rule.id) },
                    set: { model.setRuleSelected(rule.id, $0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.checkbox)
            // A rule that became unavailable must still be removable from the
            // selection; otherwise a running app would strand the checkbox on.
            .disabled(!rule.isSelectable && !model.isRuleSelected(rule.id))
            .accessibilityLabel("Select \(rule.title) cleanup rule")
            .accessibilityHint(rule.isSelectable
                ? "Deletes this rule's targets through mk after confirmation."
                : ruleDisabledHelp(rule))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(rule.title)
                        .font(.callout.weight(.medium))
                    badge(rule.isOptIn ? "Opt-in" : "Safe", tint: rule.isOptIn ? .orange : .green)

                    if rule.appRunning {
                        badge("\(rule.app ?? "App") running", tint: .red)
                    }
                }

                Text(rule.id)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)

                if !rule.reclaim.isEmpty {
                    Text(rule.reclaim)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 2) {
                Text("Scanned \(model.scalarSizeText(for: rule))")
                    .font(.caption.monospacedDigit())
                Text("Cleanup-eligible \(ByteFormat.string(rule.reportBytes))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if rule.reportFileCount > 0 {
                    Text("\(rule.reportFileCount.formatted()) files in report")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: 194, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .opacity(rule.isSelectable ? 1 : 0.65)
        .help(rule.isSelectable ? rule.reclaim : ruleDisabledHelp(rule))
    }

    private func ruleDisabledHelp(_ rule: ScanCleanupRule) -> String {
        if rule.appRunning {
            return "Quit \(rule.app ?? "the app") before selecting this rule."
        }
        if rule.reportBytes <= 0 {
            return "The last report found nothing to clean for this rule."
        }
        return "This rule cannot run right now."
    }

    // MARK: Personal files

    private var personalFilesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if model.result == nil {
                    emptyLine("Run a scan to find personal files. Nothing is selected automatically.")
                } else if model.personalCandidateCount == 0 {
                    emptyLine(
                        "No eligible personal files. Protected, hidden, packaged, system, "
                            + "and cleanup-rule paths stay out of this list."
                    )
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(
                            "\(model.personalCandidateCount.formatted()) eligible files · "
                                + ByteFormat.string(model.personalCandidateBytes)
                        )
                        .font(.callout)
                        .monospacedDigit()

                        Spacer(minLength: 8)

                        Text(
                            "\(model.selectedPersonalItems.count.formatted()) selected · "
                                + ByteFormat.string(model.selectedPersonalBytes)
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }

                    Table(model.shownPersonalCandidates, selection: personalSelectionBinding) {
                        TableColumn("File") { item in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(personalPath(item))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("\(item.name), \(personalPath(item))")
                        }
                        .width(min: 280, ideal: 430)

                        TableColumn("Size") { item in
                            Text(ByteFormat.string(item.size))
                                .font(.caption.monospacedDigit())
                        }
                        .width(min: 78, ideal: 92)

                        TableColumn("Modified") { item in
                            Text(
                                item.modifiedAt.formatted(
                                    date: .abbreviated,
                                    time: .shortened
                                )
                            )
                            .font(.caption.monospacedDigit())
                        }
                        .width(min: 118, ideal: 140)

                        TableColumn("Category") { item in
                            Text(item.category)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .width(min: 74, ideal: 96)
                    }
                    .frame(minHeight: 210, maxHeight: 300)
                    .accessibilityLabel("Eligible personal files")

                    if let truncation = model.personalTruncationText {
                        HStack(spacing: 8) {
                            Text(truncation)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Show More") {
                                model.showMorePersonalFiles()
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                            .accessibilityLabel("Show more personal files")
                        }
                    }

                    Text(
                        "Moved files go to the macOS Trash, where you can recover them until "
                            + "you empty it. Machine Keeper never empties the Trash."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    if !model.overlappingPersonalItems.isEmpty {
                        notice(
                            icon: "exclamationmark.triangle.fill",
                            tint: .orange,
                            title: "Overlap with selected cleanup rules",
                            detail: overlapDetail
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Personal files for review", systemImage: "person.crop.circle")
                .font(.caption.weight(.semibold))
        }
        .disabled(model.isRunningActions || model.isScanning)
    }

    private var personalSelectionBinding: Binding<Set<String>> {
        Binding(
            get: { model.selectedPersonalFileIDs },
            set: { model.replacePersonalSelection($0) }
        )
    }

    private var overlapDetail: String {
        let count = model.overlappingPersonalItems.count
        let bytes = model.overlappingPersonalItems.reduce(Int64(0)) { $0 + $1.size }
        return "\(count) selected file\(count == 1 ? "" : "s") "
            + "(\(ByteFormat.string(bytes))) are inside selected cleanup rule paths and "
            + "will not be moved to Trash."
    }

    private func personalPath(_ item: MacScanItem) -> String {
        guard let relative = model.homeRelativePath(for: item), !relative.isEmpty else {
            return item.url.path
        }
        return "~/\(relative)"
    }

    // MARK: Inspect only

    private var inspectOnlySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if model.result == nil {
                    emptyLine("Run a scan to see what is inspect-only.")
                } else if model.inspectGroups.isEmpty {
                    emptyLine("Nothing outside personal review was found.")
                } else {
                    Text(
                        "These locations are never cleanup targets here. Expand a group to see examples; "
                            + "use the Overview browser to inspect the path."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    ForEach(model.inspectGroups) { group in
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.kind.explanation)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                ForEach(group.examples) { item in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Button(personalPath(item)) {
                                            model.reveal(item)
                                            tab = .overview
                                            tableSelection = [item.id]
                                        }
                                        .buttonStyle(.link)
                                        .font(.caption2.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(personalPath(item))

                                        Spacer(minLength: 4)

                                        Text(ByteFormat.string(item.allocatedSize))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                if group.itemCount > group.examples.count {
                                    Text("and \(group.itemCount - group.examples.count) more")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 3)
                        } label: {
                            HStack(spacing: 6) {
                                Label(group.kind.title, systemImage: group.kind.symbol)
                                    .font(.caption)
                                Spacer(minLength: 4)
                                Text(
                                    "\(group.itemCount.formatted()) items · "
                                        + ByteFormat.string(group.bytes)
                                )
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Inspect only", systemImage: "eye")
                .font(.caption.weight(.semibold))
        }
    }

    // MARK: Last outcome

    private func lastOutcomeSection(_ outcome: ScanCleanupOutcome) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Label(
                        "Last Deep Clean",
                        systemImage: outcome.hasFailures
                            ? "exclamationmark.triangle.fill"
                            : "checkmark.circle.fill"
                    )
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(outcome.hasFailures ? .orange : .green)

                    Spacer(minLength: 8)

                    Text(outcome.ranAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    resultMetric(
                        "Freed by rules",
                        ByteFormat.string(outcome.freedBytes),
                        detail: "No longer on disk"
                    )
                    resultMetric(
                        "Moved to Trash",
                        ByteFormat.string(outcome.trashedBytes),
                        detail: "Recoverable until Trash is emptied"
                    )
                    resultMetric(
                        "Rule results",
                        "\(outcome.ruleSucceeded.count) ok · \(outcome.ruleSkipped.count) skipped · \(outcome.ruleFailed.count) failed",
                        detail: nil
                    )
                    resultMetric(
                        "File results",
                        "\(outcome.trashSucceeded.count) ok · \(outcome.trashSkipped.count) skipped · \(outcome.trashFailed.count) failed",
                        detail: nil
                    )
                }

                if let ruleError = outcome.ruleErrorText {
                    notice(
                        icon: "exclamationmark.octagon.fill",
                        tint: .red,
                        title: "Cleanup rules",
                        detail: ruleError
                    )
                }

                if let trashError = outcome.trashErrorText {
                    notice(
                        icon: "exclamationmark.triangle.fill",
                        tint: .orange,
                        title: "Personal files",
                        detail: trashError
                    )
                }

                if !outcome.ruleRows.isEmpty {
                    Text("Cleanup rule results")
                        .font(.caption.weight(.semibold))
                    ForEach(outcome.ruleRows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: ruleResultSymbol(row))
                                .font(.caption)
                                .foregroundStyle(ruleResultTint(row))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.title)
                                    .font(.caption)
                                if let error = row.error, !error.isEmpty {
                                    Text(error)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 4)
                            Text(row.cleanStatus?.label ?? row.status)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(ByteFormat.string(row.bytes))
                                .font(.caption2.monospacedDigit())
                        }
                    }
                }

                if !outcome.trashResults.isEmpty {
                    Text("Personal file results")
                        .font(.caption.weight(.semibold))
                    ForEach(outcome.trashResults) { result in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: trashResultSymbol(result))
                                .font(.caption)
                                .foregroundStyle(trashResultTint(result))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(result.url.path)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(result.url.path)
                                Text(result.message)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Text(trashResultLabel(result))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Text(
                    "Trash bytes are separate from freed bytes and are not free space "
                        + "until you empty the Trash in Finder. Scan results still describe "
                        + "the state before this run."
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Results", systemImage: "list.bullet.clipboard")
                .font(.caption.weight(.semibold))
        }
    }

    private func resultMetric(_ label: String, _ value: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func ruleResultSymbol(_ row: CleanRow) -> String {
        switch row.cleanStatus {
        case .removed:
            return "checkmark.circle.fill"
        case .error:
            return "xmark.octagon.fill"
        default:
            return "minus.circle"
        }
    }

    private func ruleResultTint(_ row: CleanRow) -> Color {
        switch row.cleanStatus {
        case .removed:
            return .green
        case .error:
            return .red
        default:
            return .secondary
        }
    }

    private func trashResultSymbol(_ result: ExploreTrashResult) -> String {
        switch result.outcome {
        case .trashed:
            return "trash.circle.fill"
        case .skipped:
            return "minus.circle"
        case .failed:
            return "xmark.octagon.fill"
        }
    }

    private func trashResultTint(_ result: ExploreTrashResult) -> Color {
        switch result.outcome {
        case .trashed:
            return .green
        case .skipped:
            return .secondary
        case .failed:
            return .red
        }
    }

    private func trashResultLabel(_ result: ExploreTrashResult) -> String {
        switch result.outcome {
        case .trashed:
            return "Moved to Trash"
        case .skipped:
            return "Skipped"
        case .failed:
            return "Failed"
        }
    }

    // MARK: Deep Clean footer

    private var deepCleanFooter: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        "\(model.selectedCleanupRules.filter(\.isSelectable).count.formatted()) rules · "
                            + "\(ByteFormat.string(model.selectedReportBytes)) eligible"
                    )
                    .font(.caption.monospacedDigit())

                    Text(
                        "\(model.effectivePersonalItems.count.formatted()) personal files · "
                            + "\(ByteFormat.string(model.effectivePersonalBytes)) to Trash"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }

                Spacer(minLength: 8)

                if model.isRunningActions {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text("Running…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button("Clear Selection") {
                    model.clearAllSelections()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!hasDeepCleanSelection || model.isRunningActions)
                .accessibilityLabel("Clear Deep Clean selection")

                Button {
                    model.requestConfirmation()
                } label: {
                    Label("Review Cleanup…", systemImage: "checklist")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!model.canReviewDeepClean)
                .help(model.deepCleanDisabledReason ?? "Review exact rules, paths, and sizes before running")
                .accessibilityLabel("Review selected cleanup rules and personal files")
            }

            if let reason = model.deepCleanDisabledReason, !reason.isEmpty {
                Label(reason, systemImage: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var hasDeepCleanSelection: Bool {
        !model.selectedRuleIDs.isEmpty || !model.selectedPersonalFileIDs.isEmpty
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(tint)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Confirmation sheet

    private var confirmationBinding: Binding<Bool> {
        Binding(
            get: { model.pendingConfirmation != nil },
            set: { presented in
                if !presented {
                    model.cancelConfirmation()
                }
            }
        )
    }

    @ViewBuilder
    private var confirmationSheet: some View {
        if let plan = model.pendingConfirmation {
            confirmationContent(plan)
        } else {
            ProgressView()
                .frame(width: 420, height: 180)
        }
    }

    private func confirmationContent(_ plan: ScanConfirmationPlan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Review Deep Clean")
                    .font(.title3.weight(.semibold))
                Text("The exact selection below is what will run. Nothing else is touched.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Label(
                    "Cleanup rules are deleted directly by mk and cannot be recovered.",
                    systemImage: "trash.slash"
                )
                .font(.caption)
                .foregroundStyle(.red)
                Label(
                    "Personal files move to the macOS Trash and stay recoverable until you empty it. "
                        + "Machine Keeper never empties the Trash.",
                    systemImage: "trash"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

            if !plan.rules.isEmpty {
                confirmationSectionTitle(
                    "Cleanup rules",
                    detail: "\(plan.rules.count) rule\(plan.rules.count == 1 ? "" : "s") · "
                        + "\(ByteFormat.string(plan.cleanupBytes)) report estimate"
                )
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(plan.rules) { rule in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(rule.title)
                                        .font(.callout)
                                    Text("Rule id: \(rule.id)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 6)
                                Text(ByteFormat.string(rule.reportBytes))
                                    .font(.caption.monospacedDigit())
                                Text(rule.mechanism)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 150)
                .padding(8)
                .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            }

            if !plan.files.isEmpty {
                confirmationSectionTitle(
                    "Personal files",
                    detail: "\(plan.files.count) file\(plan.files.count == 1 ? "" : "s") · "
                        + "\(ByteFormat.string(plan.trashBytes)) to Trash"
                )
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(plan.files) { file in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(file.url.path)
                                    .font(.caption2.monospaced())
                                    .lineLimit(nil)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                Spacer(minLength: 6)
                                Text(ByteFormat.string(file.size))
                                    .font(.caption.monospacedDigit())
                                Text(file.mechanism)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 170)
                .padding(8)
                .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            }

            if !plan.excludedOverlapFiles.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Label(
                        "\(plan.excludedOverlapFiles.count) selected file(s) overlap cleanup rule paths",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    Text(
                        "They will not be moved to Trash. They stay selected so you can review them again."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !plan.rulesWithoutTargetPaths.isEmpty {
                Text(
                    "No target paths were provided for: \(plan.rulesWithoutTargetPaths.joined(separator: ", ")). "
                        + "Their scanned size cannot be shown, but mk still guards each deletion."
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 18) {
                LabeledContent("Rules", value: ByteFormat.string(plan.cleanupBytes))
                LabeledContent("To Trash", value: ByteFormat.string(plan.trashBytes))
            }
            .font(.callout.monospacedDigit())

            if model.isRunningActions {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text("Running the confirmed selection…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }

            HStack {
                Spacer(minLength: 0)

                Button("Cancel") {
                    model.cancelConfirmation()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .keyboardShortcut(.cancelAction)
                .disabled(model.isRunningActions)
                .accessibilityLabel("Cancel Deep Clean")

                Button(confirmationActionTitle(plan), role: .destructive) {
                    Task { await model.confirmDeepClean() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.regular)
                .disabled(model.isRunningActions)
                .accessibilityLabel(confirmationActionTitle(plan))
            }
        }
        .padding(20)
        .frame(width: 690)
        .interactiveDismissDisabled(model.isRunningActions)
    }

    private func confirmationSectionTitle(_ title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.headline)
            Spacer(minLength: 6)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func confirmationActionTitle(_ plan: ScanConfirmationPlan) -> String {
        if !plan.rules.isEmpty, !plan.files.isEmpty {
            return "Clean Rules and Move Files"
        }
        if !plan.rules.isEmpty {
            return "Clean Selected Rules"
        }
        return "Move Files to Trash"
    }
}
