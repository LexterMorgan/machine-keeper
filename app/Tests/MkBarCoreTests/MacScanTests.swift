import Darwin
import Foundation
import Testing
@testable import MkBarCore

// MARK: - Fixture

/// `realpath(3)` gives the `/private/var` form that `FileManager` returns for
/// child URLs. The scanner uses the same form so containment and exclusions
/// compare one canonical spelling.
private func macScanRealPath(_ url: URL) -> URL {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let resolved = url.path.withCString { path in
        Darwin.realpath(path, &buffer)
    }
    guard resolved != nil else {
        return url.standardizedFileURL
    }
    let end = buffer.firstIndex(of: 0) ?? buffer.endIndex
    let path = String(
        decoding: buffer[..<end].map { UInt8(bitPattern: $0) },
        as: UTF8.self
    )
    return URL(fileURLWithPath: path)
}

/// A disposable tree under the system temporary directory. Tests never touch
/// the real home or the real startup disk.
private struct MacScanTempFixture {
    let container: URL
    let home: URL
    let outside: URL

    init() throws {
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("mkbar-macscan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: raw,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        container = macScanRealPath(raw)
        home = container.appendingPathComponent("home", isDirectory: true)
        outside = container.deletingLastPathComponent()
            .appendingPathComponent("mkbar-macscan-outside-\(UUID().uuidString)", isDirectory: true)

        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: outside,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try Data(repeating: 0x42, count: 64).write(
            to: outside.appendingPathComponent("outside-secret.txt")
        )
    }

    func url(_ relativePath: String) -> URL {
        container.appendingPathComponent(relativePath)
    }

    @discardableResult
    func write(_ relativePath: String, byteCount: Int = 8) throws -> URL {
        try write(relativePath, byteCount: byteCount, base: container)
    }

    @discardableResult
    func writeHome(_ relativePath: String, byteCount: Int = 8) throws -> URL {
        try write(relativePath, byteCount: byteCount, base: home)
    }

    private func write(_ relativePath: String, byteCount: Int, base: URL) throws -> URL {
        let url = base.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data(repeating: 0x41, count: byteCount).write(to: url)
        return url
    }

    @discardableResult
    func directory(_ relativePath: String) throws -> URL {
        let url = container.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    @discardableResult
    func symlink(_ relativePath: String, to destination: URL) throws -> URL {
        let url = container.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: destination)
        return url
    }

    func cleanup() {
        // Restore traversal permission in case a test changed it, then remove
        // only this disposable container and its sibling outside folder.
        if let enumerator = FileManager.default.enumerator(
            at: container,
            includingPropertiesForKeys: nil
        ) {
            for case let url as URL in enumerator {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: url.path
                )
            }
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: container.path
        )
        try? FileManager.default.removeItem(at: container)
        try? FileManager.default.removeItem(at: outside)
    }
}

private func macScanItem(
    _ result: MacScanResult,
    relativePath: String
) throws -> MacScanItem {
    try #require(result.items.first { $0.relativePath == relativePath })
}

private final class MacScanProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [MacScanProgress] = []
    private var mainThreadCallbacks = 0

    func record(_ progress: MacScanProgress) {
        lock.lock()
        storage.append(progress)
        if Thread.isMainThread {
            mainThreadCallbacks += 1
        }
        lock.unlock()
    }

    var values: [MacScanProgress] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var sawMainThreadCallback: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mainThreadCallbacks > 0
    }
}

// MARK: - Tests

@Suite("MacScan")
struct MacScanTests {
    @Test func traversalBoundarySkipsExcludedSubtreesAndSymlinks() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        let visible = try fixture.write("readable/visible.txt", byteCount: 32)
        try fixture.write("readable/keep.txt", byteCount: 16)
        try fixture.write("Volumes/external.txt")
        try fixture.write("System/Volumes/Data/duplicate.txt")
        try fixture.write("dev/zero")
        try fixture.write("Network/share.txt")
        try fixture.write("net/share.txt")
        try fixture.write("private/var/vm/swapfile")
        try fixture.write("Library/Developer/CoreSimulator/Volumes/sim.txt")
        try fixture.write("seam/skip-me.txt")

        let realDirectory = try fixture.directory("realDir")
        try fixture.write("realDir/inner.txt")
        try fixture.symlink("link.txt", to: visible)
        try fixture.symlink("linkDir", to: realDirectory)
        try fixture.symlink("escape", to: fixture.outside)

        let service = MacScanService(
            home: fixture.home,
            rootOverride: fixture.container,
            skipPaths: ["seam"],
            progressInterval: 1_000
        )
        let result = await service.scan()

        #expect(result.root.path == fixture.container.path)
        #expect(result.status == .complete)
        #expect(result.inaccessible.isEmpty)

        let paths = Set(result.items.map(\.url.path))
        #expect(paths.contains(visible.path))
        #expect(paths.contains(fixture.url("readable/keep.txt").path))
        #expect(paths.contains(fixture.url("realDir/inner.txt").path))
        #expect(!paths.contains(fixture.url("seam/skip-me.txt").path))

        for excludedPath in [
            "Volumes",
            "System/Volumes",
            "dev",
            "Network",
            "net",
            "private/var/vm",
            "Library/Developer/CoreSimulator/Volumes",
        ] {
            let path = fixture.url(excludedPath).path
            #expect(result.excluded.contains { $0.path == path }, "missing exclusion \(path)")
            #expect(paths.allSatisfy { !$0.hasPrefix(path + "/") }, "entered \(path)")
        }

        let symlinkReasons = result.excluded
            .filter { ["link.txt", "linkDir", "escape"].contains(($0.path as NSString).lastPathComponent) }
            .map(\.reason)
        #expect(symlinkReasons.count == 3)
        #expect(symlinkReasons.allSatisfy { $0.localizedCaseInsensitiveContains("symbolic link") })
        #expect(!paths.contains(fixture.outside.appendingPathComponent("outside-secret.txt").path))
        #expect(result.items.allSatisfy { $0.url.path.hasPrefix(fixture.container.path + "/") })
    }

    @Test func hardLinkedFileIsCountedOnceByDeviceAndInode() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        let first = try fixture.write("Users/lex/a.bin", byteCount: 8_192)
        let second = fixture.url("Users/lex/b.bin")
        try FileManager.default.linkItem(at: first, to: second)

        let result = await MacScanService(
            home: fixture.home,
            rootOverride: fixture.container
        ).scan()

        #expect(result.status == .complete)
        #expect(result.totalFiles == 1)
        #expect(result.hardLinksSkipped == 1)

        let files = result.items.filter(\.isFile)
        #expect(files.count == 1)
        #expect(result.totalBytes == files[0].allocatedSize)
        #expect(result.totalBytes > 0)

        let users = try #require(result.categories.first { $0.name == "Users" })
        #expect(users.itemCount == 1)
        #expect(users.bytes == result.totalBytes)

        let usersDirectory = try macScanItem(result, relativePath: "Users")
        #expect(usersDirectory.isDirectory)
        #expect(usersDirectory.allocatedSize == result.totalBytes)
        #expect(usersDirectory.identity == nil)
    }

    @Test func inaccessibleFolderAndFileAreRecordedAndStatusIsPartial() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("readable.txt", byteCount: 10)
        try fixture.write("locked/inside.txt")
        let lockedFile = try fixture.write("locked.txt", byteCount: 10)

        let lockedDirectory = fixture.url("locked")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0],
            ofItemAtPath: lockedDirectory.path
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0],
            ofItemAtPath: lockedFile.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: lockedDirectory.path
            )
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: lockedFile.path
            )
        }

        let result = await MacScanService(
            home: fixture.home,
            rootOverride: fixture.container
        ).scan()

        #expect(result.status == .partial)
        #expect(result.inaccessible.contains { $0.path == lockedDirectory.path })
        #expect(result.inaccessible.contains { $0.path == lockedFile.path })
        #expect(!result.items.contains { $0.name == "inside.txt" })
        #expect(result.items.contains { $0.name == "readable.txt" })
        #expect(result.totalFiles == 1)
        #expect(result.coverageNote.localizedCaseInsensitiveContains("could not be read"))
    }

    @Test func cancellationStopsTheWalkAndReturnsCancelledStatus() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        for index in 0..<40 {
            try fixture.write("bulk/file-\(index).txt")
        }

        let service = MacScanService(
            home: fixture.home,
            rootOverride: fixture.container,
            progressInterval: 1
        )
        let result = await service.scan { progress in
            if progress.entries >= 3 {
                withUnsafeCurrentTask { task in
                    task?.cancel()
                }
            }
        }

        #expect(result.status == .cancelled)
        #expect(result.totalFiles < 40)
        #expect(result.coverageNote.localizedCaseInsensitiveContains("cancelled"))
        #expect(result.finishedAt >= result.startedAt)
    }

    @Test func allItemsBeyondFiveHundredAreRetainedAndTotalsIncludeThem() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        for index in 0..<520 {
            try fixture.write("Bulk/file-\(index).txt", byteCount: 1)
        }

        let result = await MacScanService(
            home: fixture.home,
            rootOverride: fixture.container
        ).scan()

        #expect(result.status == .complete)
        #expect(result.totalFiles == 520)
        #expect(result.items.filter(\.isFile).count == 520)
        #expect(result.items.count > 500)

        let fileItems = result.items.filter(\.isFile)
        let summedBytes = fileItems.reduce(Int64(0)) { $0 + $1.allocatedSize }
        #expect(result.totalBytes == summedBytes)
        #expect(summedBytes > 0)

        let bulk = try macScanItem(result, relativePath: "Bulk")
        #expect(bulk.isDirectory)
        #expect(bulk.allocatedSize == summedBytes)
    }

    @Test func categoriesUseTopLevelComponentsAndAggregateAllocatedBytes() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        try fixture.write("Users/lex/a.txt", byteCount: 100)
        try fixture.write("Applications/Tool.app/Contents/run", byteCount: 200)
        try fixture.write("System/Library/cache.bin", byteCount: 50)
        try fixture.write("usr/local/share/data", byteCount: 25)
        try fixture.write("private/var/log/system.log", byteCount: 10)
        try fixture.write("root-level-file.txt", byteCount: 5)

        let result = await MacScanService(
            home: fixture.home,
            rootOverride: fixture.container
        ).scan()

        #expect(result.status == .complete)
        let byName = Dictionary(uniqueKeysWithValues: result.categories.map { ($0.name, $0) })
        #expect(Set(byName.keys) == [
            "Users", "Applications", "System", "usr", "private", "Other",
        ])

        for (name, expectedFiles) in [
            ("Users", 1), ("Applications", 1), ("System", 1),
            ("usr", 1), ("private", 1), ("Other", 1),
        ] {
            let category = try #require(byName[name])
            let files = result.items.filter { $0.isFile && $0.category == name }
            #expect(files.count == expectedFiles)
            #expect(category.itemCount == expectedFiles)
            #expect(category.bytes == files.reduce(Int64(0)) { $0 + $1.allocatedSize })
        }

        #expect(result.categories.reduce(Int64(0)) { $0 + $1.bytes } == result.totalBytes)
        #expect(result.categories.reduce(0) { $0 + $1.itemCount } == result.totalFiles)
        #expect(try macScanItem(result, relativePath: "Applications/Tool.app").isPackage)
    }

    @Test func protectedHiddenPackageAndCleanupTargetsAreClassified() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        try fixture.writeHome("Documents/doc.txt")
        try fixture.writeHome("Library/cache.bin")
        try fixture.writeHome("Notes/plain.txt")
        try fixture.writeHome("Downloads/keep.bin")
        try fixture.writeHome("Downloads/Cleanup/temp.bin")
        try fixture.writeHome(".hidden/secret.txt")
        try fixture.writeHome("Project.app/Contents/inner.txt")
        try fixture.write("Applications/Outside.txt")

        let policy = ProtectionPolicy(
            neverTouch: ["Documents"],
            exploreProtectedRoots: ["Library"]
        )
        let service = MacScanService(
            home: fixture.home,
            policy: policy,
            cleanupTargetPaths: ["Downloads/Cleanup"],
            rootOverride: fixture.container
        )
        let result = await service.scan()
        #expect(result.status == .complete)

        let doc = try macScanItem(result, relativePath: "home/Documents/doc.txt")
        #expect(doc.isProtected)
        #expect(doc.protectionReason?.contains("never-touch") == true)
        #expect(!doc.isEligiblePersonal)
        #expect(doc.isInHome)

        let cache = try macScanItem(result, relativePath: "home/Library/cache.bin")
        #expect(cache.isProtected)
        #expect(cache.protectionReason?.contains("protected in Explore") == true)
        #expect(!cache.isEligiblePersonal)

        let plain = try macScanItem(result, relativePath: "home/Notes/plain.txt")
        #expect(!plain.isProtected)
        #expect(plain.isEligiblePersonal)
        #expect(plain.isInHome)
        #expect(plain.isFile)
        #expect(plain.identity != nil)

        let keep = try macScanItem(result, relativePath: "home/Downloads/keep.bin")
        #expect(keep.isEligiblePersonal)

        let cleanupTarget = try macScanItem(
            result,
            relativePath: "home/Downloads/Cleanup/temp.bin"
        )
        #expect(!cleanupTarget.isEligiblePersonal)

        let hiddenSecret = try macScanItem(result, relativePath: "home/.hidden/secret.txt")
        #expect(!hiddenSecret.isHidden)
        #expect(hiddenSecret.isInsideHidden)
        #expect(!hiddenSecret.isEligiblePersonal)

        let hiddenDirectory = try macScanItem(result, relativePath: "home/.hidden")
        #expect(hiddenDirectory.isHidden)
        #expect(hiddenDirectory.isDirectory)
        #expect(hiddenDirectory.identity == nil)
        #expect(!hiddenDirectory.isEligiblePersonal)

        let app = try macScanItem(result, relativePath: "home/Project.app")
        #expect(app.isPackage)
        #expect(app.isDirectory)
        #expect(!app.isEligiblePersonal)

        let inner = try macScanItem(result, relativePath: "home/Project.app/Contents/inner.txt")
        #expect(inner.isInsidePackage)
        #expect(!inner.isEligiblePersonal)

        let outside = try macScanItem(result, relativePath: "Applications/Outside.txt")
        #expect(!outside.isInHome)
        #expect(!outside.isProtected)
        #expect(!outside.isEligiblePersonal)

        #expect(result.items.filter(\.isDirectory).allSatisfy { !$0.isEligiblePersonal })
    }

    @Test func missingRootReturnsPartialWithoutThrowing() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        let missing = fixture.url("missing-root")
        let result = await MacScanService(
            home: fixture.home,
            rootOverride: missing
        ).scan()

        #expect(result.status == .partial)
        #expect(result.items.isEmpty)
        #expect(result.totalFiles == 0)
        #expect(result.totalBytes == 0)
        #expect(result.inaccessible.count == 1)
        #expect(result.inaccessible[0].path == missing.standardizedFileURL.path)
        #expect(result.root.path == missing.standardizedFileURL.path)
        #expect(!result.coverageNote.isEmpty)
    }

    @Test @MainActor func scanningFromMainActorRunsProgressOffMain() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        for index in 0..<4 {
            try fixture.write("off-main/file-\(index).txt", byteCount: 8)
        }
        let recorder = MacScanProgressRecorder()

        let result = await MacScanService(
            home: fixture.home,
            rootOverride: fixture.container,
            progressInterval: 1
        ).scan { progress in
            recorder.record(progress)
        }

        #expect(result.status == .complete)
        #expect(!recorder.values.isEmpty)
        #expect(!recorder.sawMainThreadCallback)
    }

    @Test func progressReportsMonotonicEntriesAndBytes() async throws {
        let fixture = try MacScanTempFixture()
        defer { fixture.cleanup() }

        for index in 0..<6 {
            try fixture.write("progress/file-\(index).txt", byteCount: 16)
        }
        let recorder = MacScanProgressRecorder()

        let result = await MacScanService(
            home: fixture.home,
            rootOverride: fixture.container,
            progressInterval: 2
        ).scan { progress in
            recorder.record(progress)
        }

        let samples = recorder.values
        #expect(!samples.isEmpty)
        #expect(samples.last?.entries == samples.map(\.entries).max())
        #expect(samples.last?.bytes == result.totalBytes)

        for (earlier, later) in zip(samples, samples.dropFirst()) {
            #expect(earlier.entries <= later.entries)
            #expect(earlier.bytes <= later.bytes)
            #expect(!earlier.currentPath.isEmpty)
        }

        #expect(samples.count >= 2)
        #expect(samples.contains { $0.entries % 2 == 0 && $0.entries > 0 })
    }
}
