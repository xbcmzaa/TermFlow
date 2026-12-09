import XCTest
@testable import TermFlow

/// TF-NETCATTY-01：本地驱动器映射的路径/共享名规则 + 旧配置兼容。
final class RDPDriveMappingTests: XCTestCase {
    func testShareNameSanitizesWindowsInvalidCharacters() {
        XCTAssertEqual(RDPDriveMapping.shareName(forPath: "/Users/alice/TermFlow"),
                       "TermFlow-TermFlow")
        XCTAssertEqual(RDPDriveMapping.shareName(forPath: "/tmp/my:share?name"),
                       "TermFlow-my-share-name")
        XCTAssertEqual(RDPDriveMapping.shareName(forPath: "/tmp/a\\b/c|d"),
                       "TermFlow-c-d")
        XCTAssertEqual(RDPDriveMapping.shareName(forPath: "/tmp/My Docs"),
                       "TermFlow-My-Docs", "空格在 drive 插件侧会变 _，本地保持一致的可见名")
        XCTAssertEqual(RDPDriveMapping.sanitizedShareName("  My Docs  ", fallbackPath: "/tmp/x"),
                       "My-Docs")
    }

    func testShareNameIsBoundedAndNeverEmpty() {
        let long = String(repeating: "x", count: 200)
        let name = RDPDriveMapping.shareName(forPath: "/tmp/\(long)")
        XCTAssertLessThanOrEqual(name.count, RDPDriveMapping.shareNameMaxLength)
        XCTAssertTrue(name.hasPrefix(RDPDriveMapping.shareNamePrefix))

        let empty = RDPDriveMapping.shareName(forPath: "/")
        XCTAssertFalse(empty.isEmpty)
        XCTAssertTrue(empty.hasPrefix(RDPDriveMapping.shareNamePrefix))
    }

    func testNormalizedDirectoryPathAcceptsDirectoryOnly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-rdp-drive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let normalized = RDPDriveMapping.normalizedDirectoryPath(dir.path)
        XCTAssertEqual(normalized, (dir.path as NSString).standardizingPath)

        let file = dir.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertNil(RDPDriveMapping.normalizedDirectoryPath(file.path))

        XCTAssertNil(RDPDriveMapping.normalizedDirectoryPath(nil))
        XCTAssertNil(RDPDriveMapping.normalizedDirectoryPath("   "))
        XCTAssertNil(RDPDriveMapping.normalizedDirectoryPath("/definitely/not/here"))
    }

    func testLegacyProtocolSettingsJSONWithoutDrivePathDecodes() throws {
        var settings = ProtocolSettings()
        settings.rdpDrivePath = "/Users/alice/Shared"
        let data = try JSONEncoder().encode(settings)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        object.removeValue(forKey: "rdpDrivePath")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(ProtocolSettings.self, from: legacyData)
        XCTAssertNil(decoded.rdpDrivePath)
    }

    func testProtocolSettingsRoundTripsDrivePath() throws {
        var settings = ProtocolSettings()
        settings.rdpDrivePath = "/Users/alice/Shared"
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(ProtocolSettings.self, from: data)
        XCTAssertEqual(decoded.rdpDrivePath, "/Users/alice/Shared")
    }

    func testDriveShareReadOnlyDefaultsFalseForLegacyJSON() throws {
        let legacy = #"{"shareName":"Docs","path":"/Users/alice/Docs"}"#
        let share = try JSONDecoder().decode(RDPDriveShare.self,
                                             from: Data(legacy.utf8))
        XCTAssertFalse(share.readOnly)

        var readOnly = share
        readOnly.readOnly = true
        let data = try JSONEncoder().encode(readOnly)
        let decoded = try JSONDecoder().decode(RDPDriveShare.self, from: data)
        XCTAssertTrue(decoded.readOnly)
    }

    @MainActor
    func testEngineInitialStatesWithoutStartingConnection() {
        var config = SessionConfig()
        config.proto = .rdp
        config.host = "127.0.0.1"
        config.port = 3389

        let disabled = RDPIronSessionEngine(
            config: config, username: "u", domain: nil, password: "p", fingerprint: nil,
            initialSize: CGSize(width: 800, height: 600),
            audioEnabled: false, fileClipboardEnabled: false)
        XCTAssertEqual(disabled.audioState, .disabled)
        XCTAssertEqual(disabled.driveState, .none)
        XCTAssertFalse(disabled.hasDriveConfiguration)

        let configured = RDPIronSessionEngine(
            config: config, username: "u", domain: nil, password: "p", fingerprint: nil,
            initialSize: CGSize(width: 800, height: 600),
            audioEnabled: true, fileClipboardEnabled: false,
            driveShares: [RDPDriveShare(shareName: "TermFlow-share", path: "/Users/alice/Shared")])
        XCTAssertEqual(configured.audioState, .waiting)
        XCTAssertEqual(configured.driveState, .pending)
        XCTAssertTrue(configured.hasDriveConfiguration)

        let multi = RDPIronSessionEngine(
            config: config, username: "u", domain: nil, password: "p", fingerprint: nil,
            initialSize: CGSize(width: 800, height: 600),
            audioEnabled: false, fileClipboardEnabled: false,
            driveShares: [
                RDPDriveShare(shareName: "A", path: "/tmp"),
                RDPDriveShare(shareName: "B", path: "/var")
            ])
        XCTAssertEqual(multi.driveState, .pending)
        XCTAssertTrue(multi.hasDriveConfiguration)
        XCTAssertEqual(multi.driveShareSummary, "A, B")
        XCTAssertTrue(multi.effectiveDriveShares.isEmpty, "连接启动前不伪造已注册")
    }

    // MARK: - TF-RDP-RDPDR-02：多共享目录解析

    func testResolveSharesKeepsStableIDsAndUniquifiesNames() {
        let a = RDPDriveShare(shareName: "Docs", path: "/tmp")
        let b = RDPDriveShare(shareName: "docs", path: "/var")
        let c = RDPDriveShare(shareName: "", path: "/Users")
        let resolved = RDPDriveMapping.resolveShares([a, b, c], legacyPath: nil)

        XCTAssertEqual(resolved.count, 3)
        XCTAssertEqual(resolved[0].id, a.id)
        XCTAssertEqual(resolved[1].id, b.id)
        XCTAssertEqual(resolved[2].id, c.id)
        XCTAssertEqual(resolved[0].shareName, "Docs")
        XCTAssertEqual(resolved[1].shareName, "docs-2", "大小写不敏感重名追加后缀")
        XCTAssertTrue(resolved[2].shareName.hasPrefix(RDPDriveMapping.shareNamePrefix),
                      "空共享名按目录名派生")
        XCTAssertEqual(Set(resolved.map { $0.shareName.lowercased() }).count, 3)
    }

    func testResolveSharesMigratesLegacySinglePath() {
        let resolved = RDPDriveMapping.resolveShares([], legacyPath: "  /tmp  ")
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved[0].path, "/tmp")
        XCTAssertTrue(resolved[0].shareName.hasPrefix(RDPDriveMapping.shareNamePrefix))

        let empty = RDPDriveMapping.resolveShares([], legacyPath: "   ")
        XCTAssertTrue(empty.isEmpty, "空白旧字段不产生共享")
    }

    func testResolveSharesDropsEmptyPathsAndCapsAtMax() {
        var shares = (0..<20).map { index in
            RDPDriveShare(shareName: "S\(index)", path: "/tmp")
        }
        shares.insert(RDPDriveShare(shareName: "empty", path: "   "), at: 3)
        let resolved = RDPDriveMapping.resolveShares(shares, legacyPath: nil)
        XCTAssertEqual(resolved.count, RDPDriveMapping.maxShares)
        XCTAssertFalse(resolved.contains { $0.path.trimmingCharacters(in: .whitespaces).isEmpty })
    }

    func testResolveSharesPreservesInvalidPathForHonestFailure() {
        // 不存在/非目录路径不静默改为「未配置」：保留给引擎如实报 FAILED。
        let missing = "/definitely/not/here/\(UUID().uuidString)"
        let resolved = RDPDriveMapping.resolveShares(
            [RDPDriveShare(shareName: "Missing", path: missing)], legacyPath: nil)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved[0].path, missing)
        XCTAssertEqual(RDPDriveMapping.availability(forPath: missing), .missing)
    }

    func testAvailabilityDistinguishesFileAndDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-rdp-avail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(RDPDriveMapping.availability(forPath: dir.path), .available)

        let file = dir.appendingPathComponent("file.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertEqual(RDPDriveMapping.availability(forPath: file.path), .notDirectory)
        XCTAssertEqual(RDPDriveMapping.availability(forPath: ""), .missing)
    }

    func testPersistenceNormalizationCleansEmptyAndDuplicateNames() {
        let shares = [
            RDPDriveShare(shareName: "  Shared:Folder ", path: " /tmp "),
            RDPDriveShare(shareName: "shared-folder", path: "/var"),
            RDPDriveShare(shareName: "gone", path: "   ")
        ]
        let normalized = RDPDriveMapping.normalizedSharesForPersistence(shares)
        XCTAssertEqual(normalized.count, 2, "空路径授权不落配置")
        XCTAssertEqual(normalized[0].shareName, "Shared-Folder")
        XCTAssertEqual(normalized[0].path, "/tmp")
        XCTAssertEqual(normalized[1].shareName, "shared-folder-2")
    }

    func testResolveSharesIsSessionIsolatedUnderConcurrency() async {
        let results = await withTaskGroup(of: (Int, [String]).self) { group in
            for index in 0..<40 {
                group.addTask {
                    let shares = [
                        RDPDriveShare(shareName: "Share", path: "/tmp"),
                        RDPDriveShare(shareName: "Share", path: "/var"),
                        RDPDriveShare(shareName: "Users", path: "/Users")
                    ]
                    let resolved = RDPDriveMapping.resolveShares(
                        shares, legacyPath: nil)
                    return (index, resolved.map(\.shareName))
                }
            }
            var collected: [Int: [String]] = [:]
            for await (index, names) in group {
                collected[index] = names
            }
            return collected
        }
        XCTAssertEqual(results.count, 40)
        for names in results.values {
            XCTAssertEqual(names, ["Share", "Share-2", "Users"],
                           "每个会话独立去重，不共享全局状态")
        }
    }

    func testLegacyProtocolSettingsJSONWithoutDriveSharesDecodes() throws {
        var settings = ProtocolSettings()
        settings.rdpDrivePath = "/Users/alice/Shared"
        let data = try JSONEncoder().encode(settings)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "rdpDriveShares")
        object.removeValue(forKey: "rdpDrivePath")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(ProtocolSettings.self, from: legacyData)
        XCTAssertTrue((decoded.rdpDriveShares ?? []).isEmpty)
        XCTAssertNil(decoded.rdpDrivePath)
    }

    func testProtocolSettingsRoundTripsDriveShares() throws {
        var settings = ProtocolSettings()
        settings.rdpDriveShares = [
            RDPDriveShare(shareName: "A", path: "/tmp"),
            RDPDriveShare(shareName: "B", path: "/var")
        ]
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(ProtocolSettings.self, from: data)
        XCTAssertEqual(decoded.rdpDriveShares, settings.rdpDriveShares)
    }

    func testRDPDriveShareRoundTripsStableID() throws {
        let share = RDPDriveShare(shareName: "Docs", path: "/tmp")
        let data = try JSONEncoder().encode(share)
        let decoded = try JSONDecoder().decode(RDPDriveShare.self, from: data)
        XCTAssertEqual(decoded, share)
        XCTAssertEqual(decoded.id, share.id)
    }
}
