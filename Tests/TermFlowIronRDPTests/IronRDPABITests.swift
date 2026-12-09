import XCTest
import TermFlowIronRDP

/// Phase 1 ABI 冒烟测试：只验证 C 接口、结构体布局与生命周期，
/// 不做真实 Windows 连接（真机验收由用户执行）。
final class IronRDPABITests: XCTestCase {
    private func withCString<T>(_ value: String?, _ body: (UnsafeMutablePointer<CChar>?) -> T) -> T {
        guard let value, let utf8 = value.cString(using: .utf8) else {
            return body(nil)
        }
        let count = strlen(utf8) + 1
        let pointer = UnsafeMutablePointer<CChar>.allocate(capacity: count)
        pointer.initialize(from: utf8, count: count)
        defer {
            pointer.deinitialize(count: count)
            pointer.deallocate()
        }
        return body(pointer)
    }

    func testVersionStringIsExposed() {
        let version = String(cString: tfiron_version())
        XCTAssertTrue(version.contains("termflow-rdp"))
    }

    func testNullConfigIsRejected() {
        let session = tfiron_session_create(nil, nil, nil, nil, nil, nil, nil)
        XCTAssertNil(session)
    }

    func testConfigWithoutFingerprintRequiresOptIn() {
        withCString("127.0.0.1") { host in
            withCString("tester") { user in
                withCString("secret") { password in
                    var raw = TFIronConfig(
                        host: host,
                        port: 3389,
                        username: user,
                        domain: nil,
                        password: password,
                        fingerprint: nil,
                        width: 1280,
                        height: 720,
                        desktop_scale_percent: 100,
                        security_flags: 0,
                        allow_unverified_cert: false
                    )
                    let rejected = withUnsafePointer(to: &raw) { pointer in
                        tfiron_session_create(pointer, nil, nil, nil, nil, nil, nil)
                    }
                    XCTAssertNil(rejected)

                    raw.allow_unverified_cert = true
                    let accepted = withUnsafePointer(to: &raw) { pointer in
                        tfiron_session_create(pointer, nil, nil, nil, nil, nil, nil)
                    }
                    guard let accepted else {
                        return XCTFail("valid config should create a session")
                    }
                    // 不启动：本测试只验证结构体布局与生命周期。
                    tfiron_session_destroy(accepted)
                }
            }
        }
    }

    func testLockFrameIsEmptyBeforeConnection() {
        withCString("127.0.0.1") { host in
            withCString("tester") { user in
                withCString("secret") { password in
                    var raw = TFIronConfig(
                        host: host,
                        port: 3389,
                        username: user,
                        domain: nil,
                        password: password,
                        fingerprint: nil,
                        width: 640,
                        height: 480,
                        desktop_scale_percent: 100,
                        security_flags: 0,
                        allow_unverified_cert: true
                    )
                    let session = withUnsafePointer(to: &raw) { pointer in
                        tfiron_session_create(pointer, nil, nil, nil, nil, nil, nil)
                    }
                    guard let session else {
                        return XCTFail("session should be created")
                    }
                    defer { tfiron_session_destroy(session) }

                    var width: Int32 = 0
                    var height: Int32 = 0
                    var stride: Int32 = 0
                    var count: Int32 = 0
                    var frameID: UInt32 = 0
                    var rects = [TFIronRect](repeating: TFIronRect(x: 0, y: 0, w: 0, h: 0), count: 4)
                    let pointer = tfiron_session_lock_frame(session, &width, &height, &stride,
                                                            &rects, Int32(rects.count),
                                                            &count, &frameID)
                    XCTAssertNil(pointer)
                    XCTAssertEqual(count, 0)

                    var stats = TFIronStats()
                    tfiron_session_stats(session, &stats)
                    XCTAssertEqual(stats.frames_decoded, 0)
                    XCTAssertFalse(stats.rtt_valid)
                }
            }
        }
    }
}
