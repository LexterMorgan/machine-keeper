import Darwin
import Foundation

// MARK: - Status and progress

/// The outcome of one whole-Mac scan.
///
/// `complete` means every location the scanner entered was read. `partial`
/// means at least one location could not be read; its totals do not include
/// what was behind it. `cancelled` means the caller stopped the scan and the
/// totals cover only the entries read before cancellation.
public enum MacScanStatus: String, Sendable, Equatable, CaseIterable {
    case complete
    case partial
    case cancelled
}

/// A point-in-time progress sample from a running scan.
///
/// `entries` counts every directory entry examined, including excluded,
/// symlinked, special, and inaccessible entries. `bytes` counts the allocated
/// bytes of counted regular files only, so it is a lower bound for the final
/// `MacScanResult.totalBytes` while the scan is running.
public struct MacScanProgress: Sendable, Equatable {
    public let entries: Int
    public let bytes: Int64
    public let currentPath: String

    public init(entries: Int, bytes: Int64, currentPath: String) {
        self.entries = entries
        self.bytes = bytes
        self.currentPath = currentPath
    }
}

/// A path the scanner could not read. These are errors, not policy choices,
/// and their presence makes the result `partial`.
public struct MacScanInaccessible: Sendable, Equatable, Identifiable {
    public let path: String
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }

    public var id: String { "\(path)|\(reason)" }
}

/// A path the scanner deliberately did not enter: a system/volume exclusion,
/// a symlink (never followed), a caller-provided test skip, or a special file
/// that is neither a directory nor a regular file.
public struct MacScanExcluded: Sendable, Equatable, Identifiable {
    public let path: String
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }

    public var id: String { "\(path)|\(reason)" }
}

// MARK: - Items

/// One directory or regular file retained for drill-down and sorting.
///
/// Every directory/file item is kept; there is deliberately no UI-facing cap
/// in the scanner. A directory's `allocatedSize` is the sum of the allocated
/// bytes of the counted regular files below it, not the directory inode's own
/// block usage. `size` is the regular file's logical size and is zero for
/// directories.
public struct MacScanItem: Sendable, Equatable, Identifiable {
    public let url: URL
    public let relativePath: String
    public let name: String
    public let parentPath: String
    public let isDirectory: Bool
    public let isFile: Bool
    public let size: Int64
    public let allocatedSize: Int64
    public let category: String
    public let isProtected: Bool
    public let protectionReason: String?
    public let isHidden: Bool
    public let isInsideHidden: Bool
    public let isPackage: Bool
    public let isInsidePackage: Bool
    public let isInHome: Bool
    public let isEligiblePersonal: Bool

    /// Present only for regular files. Directories and skipped entries have no
    /// file identity.
    public let identity: FileIdentity?
    public let modifiedAt: Date

    public init(
        url: URL,
        relativePath: String,
        name: String,
        parentPath: String,
        isDirectory: Bool,
        isFile: Bool,
        size: Int64,
        allocatedSize: Int64,
        category: String,
        isProtected: Bool,
        protectionReason: String?,
        isHidden: Bool,
        isInsideHidden: Bool,
        isPackage: Bool,
        isInsidePackage: Bool,
        isInHome: Bool,
        isEligiblePersonal: Bool,
        identity: FileIdentity?,
        modifiedAt: Date
    ) {
        self.url = url
        self.relativePath = relativePath
        self.name = name
        self.parentPath = parentPath
        self.isDirectory = isDirectory
        self.isFile = isFile
        self.size = size
        self.allocatedSize = allocatedSize
        self.category = category
        self.isProtected = isProtected
        self.protectionReason = protectionReason
        self.isHidden = isHidden
        self.isInsideHidden = isInsideHidden
        self.isPackage = isPackage
        self.isInsidePackage = isInsidePackage
        self.isInHome = isInHome
        self.isEligiblePersonal = isEligiblePersonal
        self.identity = identity
        self.modifiedAt = modifiedAt
    }

    public var id: String { url.path }
}

/// Allocated bytes and regular-file count for one top-level path component.
///
/// The category is the first path component below the scan root, or `Other`
/// for a regular file directly at the root. `itemCount` counts regular files,
/// matching `MacScanResult.totalFiles`.
public struct MacScanCategory: Sendable, Equatable, Identifiable {
    public let name: String
    public let bytes: Int64
    public let itemCount: Int

    public init(name: String, bytes: Int64, itemCount: Int) {
        self.name = name
        self.bytes = bytes
        self.itemCount = itemCount
    }

    public var id: String { name }
}

// MARK: - Result

/// The complete, possibly partial or cancelled result of one whole-Mac scan.
///
/// `totalBytes` and `MacScanCategory.bytes` are allocated bytes (block usage),
/// not logical file sizes. Symbolic links and inaccessible entries are not
/// counted. Hard-linked files are counted once by `(device, inode)`.
public struct MacScanResult: Sendable, Equatable {
    public let root: URL
    public let home: URL
    public let items: [MacScanItem]
    public let categories: [MacScanCategory]
    public let inaccessible: [MacScanInaccessible]
    public let excluded: [MacScanExcluded]
    public let totalBytes: Int64
    public let totalFiles: Int
    public let hardLinksSkipped: Int
    public let status: MacScanStatus
    public let startedAt: Date
    public let finishedAt: Date
    public let coverageNote: String

    public init(
        root: URL,
        home: URL,
        items: [MacScanItem],
        categories: [MacScanCategory],
        inaccessible: [MacScanInaccessible],
        excluded: [MacScanExcluded],
        totalBytes: Int64,
        totalFiles: Int,
        hardLinksSkipped: Int,
        status: MacScanStatus,
        startedAt: Date,
        finishedAt: Date,
        coverageNote: String
    ) {
        self.root = root
        self.home = home
        self.items = items
        self.categories = categories
        self.inaccessible = inaccessible
        self.excluded = excluded
        self.totalBytes = totalBytes
        self.totalFiles = totalFiles
        self.hardLinksSkipped = hardLinksSkipped
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.coverageNote = coverageNote
    }
}

// MARK: - Service

/// A cancellable, off-main scanner for the internal startup disk.
///
/// The default root is `/`. The scan walks the root exactly once, so the
/// System and Data parts of an APFS volume group are not counted twice:
/// `/System/Volumes` (including the Data firmlink) is excluded, while `/Users`,
/// `/Applications`, `/Library`, `/private`, and the other root-level paths are
/// read through the startup volume root. External volumes, network mounts,
/// device nodes, virtual memory, and simulator runtime volumes are excluded
/// explicitly. Symlinks are never followed. Only metadata is read (`lstat`);
/// file contents are never opened.
///
/// `rootOverride` and `skipPaths` exist so tests can point the same traversal
/// at a disposable temporary tree. Production callers should leave both at
/// their defaults.
public struct MacScanService: Sendable {
    public typealias ProgressHandler = @Sendable (MacScanProgress) -> Void

    /// The startup disk root scanned in production.
    public static let startupDiskRoot = URL(fileURLWithPath: "/", isDirectory: true)

    /// Root-relative subtrees that are deliberately not scanned. The reasons
    /// are attached to each `MacScanExcluded` entry.
    public static let excludedSubtrees: [(path: String, reason: String)] = [
        ("Volumes", "External volumes are not part of the startup disk scan."),
        (
            "System/Volumes",
            "System volume snapshots and the Data volume are not scanned separately; "
                + "Data is counted through the startup disk root."
        ),
        ("dev", "Device nodes are not part of the startup disk scan."),
        ("Network", "Network mounts are not part of the startup disk scan."),
        ("net", "Network mounts are not part of the startup disk scan."),
        ("private/var/vm", "Virtual memory swap files are not part of the startup disk scan."),
        (
            "Library/Developer/CoreSimulator/Volumes",
            "Simulator runtime volumes are not part of the startup disk scan."
        ),
    ]

    public let home: URL
    public let policy: ProtectionPolicy?

    /// Home-relative (or absolute-inside-home) paths owned by cleanup rules.
    /// A personal file inside one of these is not offered as an independent
    /// cleanup candidate, which keeps rule overlap from being deleted twice.
    public let cleanupTargetPaths: [String]

    /// Test seam: scan this root instead of `/`. The root is canonicalized
    /// once; entries below it are never followed through symlinks.
    public let rootOverride: URL?

    /// Test seam: additional absolute paths, or root-relative paths, whose
    /// subtrees are excluded and reported. Production leaves this empty.
    public let skipPaths: [String]

    /// How many examined entries occur between progress callbacks. Values
    /// below one are clamped to one. A final callback is always delivered.
    public let progressInterval: Int

    public init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        policy: ProtectionPolicy? = nil,
        cleanupTargetPaths: [String] = [],
        rootOverride: URL? = nil,
        skipPaths: [String] = [],
        progressInterval: Int = 500
    ) {
        self.home = home
        self.policy = policy
        self.cleanupTargetPaths = cleanupTargetPaths
        self.rootOverride = rootOverride
        self.skipPaths = skipPaths
        self.progressInterval = max(1, progressInterval)
    }

    /// Scans off the caller's executor. This method never throws: an
    /// unreadable or missing root is reported as `.partial` with an
    /// `inaccessible` entry and a coverage note. Cooperative cancellation
    /// returns `.cancelled` with the items discovered so far.
    public func scan(progress: ProgressHandler? = nil) async -> MacScanResult {
        let startedAt = Date()
        let canonicalRoot = Self.canonicalPath(rootOverride ?? Self.startupDiskRoot)
        let canonicalHome = Self.canonicalPath(home)

        return await withTaskGroup(of: MacScanResult.self, returning: MacScanResult.self) { group in
            group.addTask {
                self.performScan(
                    root: canonicalRoot,
                    home: canonicalHome,
                    startedAt: startedAt,
                    progress: progress
                )
            }
            guard let result = await group.next() else {
                group.cancelAll()
                return Self.failureResult(
                    root: canonicalRoot,
                    home: canonicalHome,
                    startedAt: startedAt,
                    reason: "The scanner did not produce a result."
                )
            }
            group.cancelAll()
            return result
        }
    }

    // MARK: - Walk

    private func performScan(
        root: URL,
        home: URL,
        startedAt: Date,
        progress: ProgressHandler?
    ) -> MacScanResult {
        if Task.isCancelled {
            return Self.cancelledResult(
                root: root,
                home: home,
                startedAt: startedAt,
                coverageNote: "The scan was cancelled before it started; no entries were read."
            )
        }

        let rootEntry: MacScanEntry
        do {
            rootEntry = try Self.entry(atPath: root.path)
        } catch let error as MacScanStatError {
            return Self.failureResult(
                root: root,
                home: home,
                startedAt: startedAt,
                reason: "Could not read the scan root: \(Self.errorText(error.code))"
            )
        } catch {
            return Self.failureResult(
                root: root,
                home: home,
                startedAt: startedAt,
                reason: "Could not read the scan root: \(error.localizedDescription)"
            )
        }

        guard rootEntry.isDirectory else {
            return Self.failureResult(
                root: root,
                home: home,
                startedAt: startedAt,
                reason: "The scan root is not a folder."
            )
        }

        let fixedExclusions = Self.exclusionMap(root: root)
        let skipTargets = Self.resolvedSkipPaths(skipPaths, root: root)
        let cleanupPrefixes = Self.cleanupPrefixes(cleanupTargetPaths, home: home)
        let homePath = home.path
        let fileManager = FileManager.default

        var items: [MacScanItem] = []
        var inaccessible: [MacScanInaccessible] = []
        var excluded: [MacScanExcluded] = []
        var inaccessibleKeys = Set<String>()
        var excludedKeys = Set<String>()
        var seenFiles = Set<MacScanFileKey>()
        var hardLinksSkipped = 0
        var totalBytes: Int64 = 0
        var totalFiles = 0
        var examinedEntries = 0
        var cancelled = false
        var lastPath = root.path

        func recordInaccessible(_ path: String, _ reason: String) {
            let key = "\(path)|\(reason)"
            guard inaccessibleKeys.insert(key).inserted else { return }
            inaccessible.append(MacScanInaccessible(path: path, reason: reason))
        }

        func recordExcluded(_ path: String, _ reason: String) {
            let key = "\(path)|\(reason)"
            guard excludedKeys.insert(key).inserted else { return }
            excluded.append(MacScanExcluded(path: path, reason: reason))
        }

        func emitProgress() {
            guard let progress else { return }
            progress(
                MacScanProgress(
                    entries: examinedEntries,
                    bytes: totalBytes,
                    currentPath: lastPath
                )
            )
        }

        func isCallerSkipped(_ path: String) -> Bool {
            skipTargets.contains { target in
                path == target || path.hasPrefix(target + "/")
            }
        }

        func homeRelative(_ path: String) -> String? {
            Self.relativePath(path: path, homePath: homePath)
        }

        func makeItem(
            url: URL,
            relativePath: String,
            name: String,
            parentPath: String,
            isDirectory: Bool,
            size: Int64,
            allocatedSize: Int64,
            hidden: Bool,
            insideHidden: Bool,
            package: Bool,
            insidePackage: Bool,
            identity: FileIdentity?,
            modifiedAt: Date
        ) -> MacScanItem {
            let inHome = Self.isInHome(url.path, homePath: homePath)
            let homeRelativePath = inHome ? homeRelative(url.path) : nil
            let protectionReason = homeRelativePath.flatMap {
                policy?.protectionReason(forRelativePath: $0)
            }
            let isProtected = protectionReason != nil
            let isFile = identity != nil
            var eligible = false
            if isFile,
               inHome,
               !isProtected,
               !hidden,
               !insideHidden,
               !package,
               !insidePackage,
               let homeRelativePath {
                eligible = !Self.isUnderCleanupTarget(
                    homeRelativePath,
                    prefixes: cleanupPrefixes
                )
            }

            return MacScanItem(
                url: url,
                relativePath: relativePath,
                name: name,
                parentPath: parentPath,
                isDirectory: isDirectory,
                isFile: isFile,
                size: size,
                allocatedSize: allocatedSize,
                category: Self.category(relativePath: relativePath, isDirectory: isDirectory),
                isProtected: isProtected,
                protectionReason: protectionReason,
                isHidden: hidden,
                isInsideHidden: insideHidden,
                isPackage: package,
                isInsidePackage: insidePackage,
                isInHome: inHome,
                isEligiblePersonal: eligible,
                identity: identity,
                modifiedAt: modifiedAt
            )
        }

        func walk(
            directory: URL,
            relativeDirectory: String,
            insideHidden: Bool,
            insidePackage: Bool
        ) -> Int64 {
            if Task.isCancelled {
                cancelled = true
                return 0
            }

            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil,
                    options: []
                )
            } catch {
                recordInaccessible(
                    directory.path,
                    "Could not read folder: \(error.localizedDescription)"
                )
                return 0
            }

            var subtreeBytes: Int64 = 0
            let ordered = children.sorted { $0.lastPathComponent < $1.lastPathComponent }

            for child in ordered {
                if Task.isCancelled {
                    cancelled = true
                    break
                }

                examinedEntries += 1
                lastPath = child.path

                if let reason = fixedExclusions[child.path] {
                    recordExcluded(child.path, reason)
                    emitProgress()
                    continue
                }
                if isCallerSkipped(child.path) {
                    recordExcluded(child.path, "Excluded by the caller.")
                    emitProgress()
                    continue
                }

                let entry: MacScanEntry
                do {
                    entry = try Self.entry(atPath: child.path)
                } catch let error as MacScanStatError {
                    recordInaccessible(
                        child.path,
                        "Could not read file information: \(Self.errorText(error.code))"
                    )
                    emitProgress()
                    continue
                } catch {
                    recordInaccessible(
                        child.path,
                        "Could not read file information: \(error.localizedDescription)"
                    )
                    emitProgress()
                    continue
                }

                if entry.isSymbolicLink {
                    recordExcluded(child.path, "Symbolic link (not followed).")
                    emitProgress()
                    continue
                }

                let name = child.lastPathComponent
                let hidden = name.hasPrefix(".") || entry.isHiddenFlag

                if entry.isDirectory {
                    let package = ExplorePackage.hasPackageComponent(name)
                    let childRelative = relativeDirectory.isEmpty
                        ? name
                        : "\(relativeDirectory)/\(name)"
                    emitProgress()
                    let childBytes = walk(
                        directory: child,
                        relativeDirectory: childRelative,
                        insideHidden: insideHidden || hidden,
                        insidePackage: insidePackage || package
                    )
                    subtreeBytes += childBytes
                    items.append(
                        makeItem(
                            url: child,
                            relativePath: childRelative,
                            name: name,
                            parentPath: directory.path,
                            isDirectory: true,
                            size: 0,
                            allocatedSize: childBytes,
                            hidden: hidden,
                            insideHidden: insideHidden,
                            package: package,
                            insidePackage: insidePackage,
                            identity: nil,
                            modifiedAt: entry.modifiedAt
                        )
                    )
                    continue
                }

                guard entry.isRegularFile else {
                    recordExcluded(child.path, "Not a regular file or folder.")
                    emitProgress()
                    continue
                }

                if let accessReason = Self.accessFailure(child.path) {
                    recordInaccessible(child.path, accessReason)
                    emitProgress()
                    continue
                }

                let key = MacScanFileKey(device: entry.device, inode: entry.inode)
                guard seenFiles.insert(key).inserted else {
                    hardLinksSkipped += 1
                    emitProgress()
                    continue
                }

                totalFiles += 1
                totalBytes += entry.allocatedSize
                subtreeBytes += entry.allocatedSize

                let childRelative = relativeDirectory.isEmpty
                    ? name
                    : "\(relativeDirectory)/\(name)"
                items.append(
                    makeItem(
                        url: child,
                        relativePath: childRelative,
                        name: name,
                        parentPath: directory.path,
                        isDirectory: false,
                        size: entry.size,
                        allocatedSize: entry.allocatedSize,
                        hidden: hidden,
                        insideHidden: insideHidden,
                        package: false,
                        insidePackage: insidePackage,
                        identity: entry.identity,
                        modifiedAt: entry.modifiedAt
                    )
                )
                emitProgress()
            }

            return subtreeBytes
        }

        _ = walk(
            directory: root,
            relativeDirectory: "",
            insideHidden: false,
            insidePackage: false
        )

        if Task.isCancelled {
            cancelled = true
        }
        emitProgress()
        if Task.isCancelled {
            cancelled = true
        }

        // Item order is intentionally not sorted here: a whole-disk scan can
        // retain millions of rows, and the UI builds size-sorted indexes for
        // the folder it is displaying. Sorting every item globally would add a
        // large post-walk cost without changing totals.
        inaccessible.sort { $0.path < $1.path }
        excluded.sort { $0.path < $1.path }

        var categoryBytes: [String: Int64] = [:]
        var categoryCounts: [String: Int] = [:]
        for item in items where item.isFile {
            categoryBytes[item.category, default: 0] += item.allocatedSize
            categoryCounts[item.category, default: 0] += 1
        }
        let categories = categoryBytes.map { name, bytes in
            MacScanCategory(name: name, bytes: bytes, itemCount: categoryCounts[name] ?? 0)
        }.sorted { lhs, rhs in
            if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            return lhs.name < rhs.name
        }

        let status: MacScanStatus
        if cancelled {
            status = .cancelled
        } else if inaccessible.isEmpty {
            status = .complete
        } else {
            status = .partial
        }

        return MacScanResult(
            root: root,
            home: home,
            items: items,
            categories: categories,
            inaccessible: inaccessible,
            excluded: excluded,
            totalBytes: totalBytes,
            totalFiles: totalFiles,
            hardLinksSkipped: hardLinksSkipped,
            status: status,
            startedAt: startedAt,
            finishedAt: Date(),
            coverageNote: Self.coverageNote(
                root: root,
                status: status,
                inaccessibleCount: inaccessible.count,
                hardLinksSkipped: hardLinksSkipped
            )
        )
    }

    // MARK: - Result helpers

    private static func failureResult(
        root: URL,
        home: URL,
        startedAt: Date,
        reason: String
    ) -> MacScanResult {
        MacScanResult(
            root: root,
            home: home,
            items: [],
            categories: [],
            inaccessible: [MacScanInaccessible(path: root.path, reason: reason)],
            excluded: [],
            totalBytes: 0,
            totalFiles: 0,
            hardLinksSkipped: 0,
            status: .partial,
            startedAt: startedAt,
            finishedAt: Date(),
            coverageNote: "The scan root \(root.path) could not be scanned: \(reason) "
                + "No files were counted."
        )
    }

    private static func cancelledResult(
        root: URL,
        home: URL,
        startedAt: Date,
        coverageNote: String
    ) -> MacScanResult {
        MacScanResult(
            root: root,
            home: home,
            items: [],
            categories: [],
            inaccessible: [],
            excluded: [],
            totalBytes: 0,
            totalFiles: 0,
            hardLinksSkipped: 0,
            status: .cancelled,
            startedAt: startedAt,
            finishedAt: Date(),
            coverageNote: coverageNote
        )
    }

    private static func coverageNote(
        root: URL,
        status: MacScanStatus,
        inaccessibleCount: Int,
        hardLinksSkipped: Int
    ) -> String {
        var note = "Scanned \(root.path) once. /System/Volumes is excluded so the Data volume "
            + "is not counted twice. External volumes, network mounts, device nodes, "
            + "virtual memory, and simulator runtime volumes are excluded."

        switch status {
        case .partial:
            note += " \(inaccessibleCount) path(s) could not be read; their contents are not "
                + "included in the totals."
        case .cancelled:
            note += " The scan was cancelled; totals cover only the entries read before "
                + "cancellation."
        case .complete:
            break
        }

        if hardLinksSkipped > 0 {
            note += " \(hardLinksSkipped) duplicate hard link(s) were counted once."
        }
        return note
    }

    // MARK: - Path helpers

    /// `realpath(3)` resolves the macOS `/var` -> `/private/var` bootstrap
    /// symlink the same way `FileManager` does when it returns child URLs.
    /// Foundation's `resolvingSymlinksInPath` can leave those two forms
    /// inconsistent, which would break containment and exclusion checks.
    /// Missing paths (an unreadable root, for example) fall back to a
    /// standardized path so failures still have a stable address.
    private static func canonicalPath(_ url: URL) -> URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = url.path.withCString { path in
            Darwin.realpath(path, &buffer)
        }
        guard resolved != nil else {
            return url.standardizedFileURL
        }
        return URL(fileURLWithPath: Self.string(from: buffer))
    }

    private static func string(from buffer: [CChar]) -> String {
        let end = buffer.firstIndex(of: 0) ?? buffer.endIndex
        return String(
            decoding: buffer[..<end].map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }

    private static func relativePath(path: String, homePath: String) -> String? {
        if path == homePath { return "" }
        if homePath == "/" {
            return path.hasPrefix("/") ? String(path.dropFirst()) : nil
        }
        let prefix = homePath.hasSuffix("/") ? homePath : homePath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    private static func isInHome(_ path: String, homePath: String) -> Bool {
        relativePath(path: path, homePath: homePath) != nil
    }

    private static func category(relativePath: String, isDirectory: Bool) -> String {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = components.first else { return "Other" }
        if components.count == 1 && !isDirectory {
            return "Other"
        }
        return String(first)
    }

    private static func cleanupPrefixes(_ paths: [String], home: URL) -> [[String]] {
        // `home` is already canonical. Deriving components through
        // ExplorePath would canonicalize a second time and can rewrite an
        // existing `/private/var` path to `/var`.
        let homeComponents = home.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        return paths.compactMap { raw in
            var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            let absolute = value.hasPrefix("/")
            if value.hasPrefix("~/") {
                value.removeFirst(2)
            } else if absolute {
                value = String(value.drop(while: { $0 == "/" }))
            }

            var components = value
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            components.removeAll { $0 == "." || $0 == ".." }
            guard !components.isEmpty else { return nil }

            if components.starts(with: homeComponents) {
                components.removeFirst(homeComponents.count)
                return components.isEmpty ? nil : components
            }
            return absolute ? nil : components
        }
    }

    private static func isUnderCleanupTarget(_ relativePath: String, prefixes: [[String]]) -> Bool {
        guard !prefixes.isEmpty else { return false }
        let components = relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard !components.isEmpty else { return false }

        for prefix in prefixes where prefix.count <= components.count {
            if prefix.indices.allSatisfy({ components[$0] == prefix[$0] }) {
                return true
            }
        }
        return false
    }

    // MARK: - Exclusion helpers

    private static func exclusionMap(root: URL) -> [String: String] {
        var map: [String: String] = [:]
        for entry in excludedSubtrees {
            var url = root
            for component in entry.path.split(separator: "/") {
                url = url.appendingPathComponent(String(component), isDirectory: true)
            }
            // `standardizedFileURL` unexpectedly rewrites an existing
            // `/private/var/...` path to `/var/...`; the root is already
            // canonical, so append components and keep the plain path.
            map[url.path] = entry.reason
        }
        return map
    }

    private static func resolvedSkipPaths(_ paths: [String], root: URL) -> [String] {
        paths.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            if value.hasPrefix("/") {
                return canonicalPath(URL(fileURLWithPath: value)).path
            }
            var url = root
            for component in value.split(separator: "/") {
                url = url.appendingPathComponent(String(component), isDirectory: true)
            }
            return url.path
        }
    }

    // MARK: - Metadata

    private static func accessFailure(_ path: String) -> String? {
        let result = path.withCString { Darwin.access($0, R_OK) }
        guard result != 0 else { return nil }
        let code = errno
        return "File is not readable: \(errorText(code))"
    }

    private static func errorText(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    /// `lstat` never follows the final symlink. File contents are never
    /// opened; the metadata read here is enough to classify and account the
    /// entry.
    private static func entry(atPath path: String) throws -> MacScanEntry {
        var info = stat()
        let result = path.withCString { Darwin.lstat($0, &info) }
        guard result == 0 else {
            throw MacScanStatError(code: errno)
        }

        let seconds = Int64(info.st_mtimespec.tv_sec)
        let nanoseconds = Int64(info.st_mtimespec.tv_nsec)
        let allocated = max(0, Int64(info.st_blocks) * 512)
        let identity = FileIdentity(
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modifiedSeconds: seconds,
            modifiedNanoseconds: nanoseconds
        )

        return MacScanEntry(
            mode: info.st_mode,
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            allocatedSize: allocated,
            modifiedAt: identity.modificationDate,
            isHiddenFlag: (info.st_flags & UInt32(UF_HIDDEN)) != 0,
            identity: identity
        )
    }
}

// MARK: - Private support

private struct MacScanStatError: Error {
    let code: Int32
}

private struct MacScanEntry: Sendable {
    let mode: mode_t
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let allocatedSize: Int64
    let modifiedAt: Date
    let isHiddenFlag: Bool
    let identity: FileIdentity

    var isDirectory: Bool {
        mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
    }

    var isRegularFile: Bool {
        mode & mode_t(S_IFMT) == mode_t(S_IFREG)
    }

    var isSymbolicLink: Bool {
        mode & mode_t(S_IFMT) == mode_t(S_IFLNK)
    }
}

private struct MacScanFileKey: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
}
