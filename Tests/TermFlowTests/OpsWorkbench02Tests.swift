import XCTest
import NIOCore
import NIOSSH
@testable import TermFlow

/// TF-OPS-WORKBENCH-02 单元测试：
/// ProxyCommand 解析/执行策略、ssh-agent 协议编解码、证书解析前置校验、
/// SOCKS5 认证口令比较、标签筛选与 schema 迁移。
final class OpsWorkbench02ProxyCommandTests: XCTestCase {

    // MARK: - 分词

    func testTokenizePlainArguments() throws {
        let tokens = try ProxyCommandSpec.tokenize("nc -X 5 -x proxy:1080 %h %p")
        XCTAssertEqual(tokens, ["nc", "-X", "5", "-x", "proxy:1080", "%h", "%p"])
    }

    func testTokenizeSingleQuotesPreserveEverything() throws {
        let tokens = try ProxyCommandSpec.tokenize("tool 'a b|c' %h")
        XCTAssertEqual(tokens, ["tool", "a b|c", "%h"])
    }

    func testTokenizeDoubleQuotesHandleEscapes() throws {
        let tokens = try ProxyCommandSpec.tokenize(#"tool "a\"b\\c\$d" %h"#)
        XCTAssertEqual(tokens, ["tool", #"a"b\c$d"#, "%h"])
    }

    func testTokenizeBackslashEscape() throws {
        let tokens = try ProxyCommandSpec.tokenize(#"tool a\ b"#)
        XCTAssertEqual(tokens, ["tool", "a b"])
    }

    func testTokenizeUnclosedQuoteThrows() {
        XCTAssertThrowsError(try ProxyCommandSpec.tokenize("tool 'unterminated"))
        XCTAssertThrowsError(try ProxyCommandSpec.tokenize("tool \"unterminated"))
        XCTAssertThrowsError(try ProxyCommandSpec.tokenize("tool trailing\\"))
    }

    // MARK: - Shell 语法检测

    func testContainsShellSyntax() {
        XCTAssertFalse(ProxyCommandSpec.containsShellSyntax("nc %h %p"))
        XCTAssertFalse(ProxyCommandSpec.containsShellSyntax("tool 'a|b'"), "引号内的元字符不算")
        XCTAssertTrue(ProxyCommandSpec.containsShellSyntax("tool %h | tee log"))
        XCTAssertTrue(ProxyCommandSpec.containsShellSyntax("tool %h && echo ok"))
        XCTAssertTrue(ProxyCommandSpec.containsShellSyntax("tool $(id) %h"))
        XCTAssertTrue(ProxyCommandSpec.containsShellSyntax("tool `id` %h"))
        XCTAssertTrue(ProxyCommandSpec.containsShellSyntax("tool %h\nsecond"))
    }

    // MARK: - 解析与占位符展开

    func testParseProducesArgvAndSubstitutesPlaceholders() throws {
        let spec = try ProxyCommandSpec.parse(template: "nc -X 5 -x p:1080 %h %p",
                                              host: "example.com", port: 2222)
        guard case .argv(let argv) = spec else {
            return XCTFail("不含 Shell 语法必须走 argv 路径")
        }
        XCTAssertEqual(argv, ["nc", "-X", "5", "-x", "p:1080", "example.com", "2222"])
    }

    /// 主机名里有空格时，必须仍然是一个 argv 元素（这是旧实现的注入点）。
    func testParseKeepsHostAsSingleArgument() throws {
        let spec = try ProxyCommandSpec.parse(template: "tool %h %p",
                                              host: "evil host; rm -rf /", port: 22)
        guard case .argv(let argv) = spec else {
            return XCTFail("应走 argv 路径")
        }
        XCTAssertEqual(argv.count, 3)
        XCTAssertEqual(argv[1], "evil host; rm -rf /")
    }

    func testParseEscapesHostInShellPath() throws {
        let spec = try ProxyCommandSpec.parse(template: "tool %h | cat", host: "a'b", port: 22)
        guard case .shell(let command) = spec else {
            return XCTFail("含管道必须走 shell 路径")
        }
        XCTAssertTrue(command.contains("'a'\\''b'"), "单引号必须闭合再转义：\(command)")
    }

    func testSubstituteTokenIsSinglePass() {
        // %h 展开结果里即使出现 "%p"，也不能被再次替换。
        let value = ProxyCommandSpec.substituteToken("%h-%p", host: "%p", port: 7)
        XCTAssertEqual(value, "%p-7")
    }

    func testParseRejectsEmptyAndNulTemplates() {
        XCTAssertThrowsError(try ProxyCommandSpec.parse(template: "   ", host: "h", port: 1))
        XCTAssertThrowsError(try ProxyCommandSpec.parse(template: "tool \u{0} %h", host: "h", port: 1))
    }

    func testRestrictedEnvironmentDropsArbitraryVariables() {
        let environment = ProxyCommandSpec.restrictedEnvironment()
        XCTAssertNotNil(environment["PATH"])
        XCTAssertNotNil(environment["HOME"])
        XCTAssertNil(environment["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(environment["TERMFLOW_TEST_SECRET"])
    }
}

// MARK: - ssh-agent

final class SSHAgentProtocolTests: XCTestCase {

    /// 构造一个 Ed25519 身份 blob：`string("ssh-ed25519") || string(32 bytes)`。
    private func ed25519Blob(seed: UInt8 = 7) -> Data {
        var blob = SSHWireString.string("ssh-ed25519")
        blob.append(SSHWireString.string(Data(repeating: seed, count: 32)))
        return blob
    }

    func testIdentityParsesAlgorithmAndKeyMaterial() {
        let blob = ed25519Blob()
        let identity = SSHAgentIdentity(blob: blob, comment: "alice@laptop")
        XCTAssertEqual(identity.algorithm, "ssh-ed25519")
        // 去掉首段算法名后剩下的是 `string(32 字节公钥)`：4 字节长度前缀 + 32 字节材料。
        // 自定义公钥的 `write(to:)` 必须原样追加这段字节，不能再包一层长度。
        XCTAssertEqual(identity.keyMaterial.count, 36)
        XCTAssertEqual(identity.keyMaterial, blob.dropFirst(4 + 11))
        XCTAssertFalse(identity.isCertificate)
        XCTAssertTrue(identity.isSupported)
        XCTAssertEqual(identity.displayName, "alice@laptop")
        XCTAssertTrue(identity.fingerprintSHA256.hasPrefix("SHA256:"))
    }

    func testIdentityRejectsRSASupportFlag() {
        var blob = SSHWireString.string("ssh-rsa")
        blob.append(SSHWireString.string(Data(repeating: 1, count: 32)))
        let identity = SSHAgentIdentity(blob: blob)
        XCTAssertEqual(identity.algorithm, "ssh-rsa")
        XCTAssertFalse(identity.isSupported, "RSA 不受支持，不能出现在可选列表里")
    }

    func testIdentityDetectsCertificate() {
        var blob = SSHWireString.string("ssh-ed25519-cert-v01@openssh.com")
        blob.append(SSHWireString.string(Data(repeating: 2, count: 64)))
        let identity = SSHAgentIdentity(blob: blob)
        XCTAssertTrue(identity.isCertificate)
        XCTAssertTrue(identity.isSupported)
    }

    func testIdentityBase64RoundTrip() {
        let blob = ed25519Blob(seed: 9)
        let encoded = SSHAgentIdentity(blob: blob).base64Blob
        let restored = SSHAgentIdentity(base64: encoded)
        XCTAssertEqual(restored?.blob, blob)
        XCTAssertNil(SSHAgentIdentity(base64: "not-base64!!"))
    }

    func testAlgorithmTagsCoverAllSupportedNames() {
        XCTAssertNotNil(SSHAgentKeyTags.tag(for: "ssh-ed25519"))
        XCTAssertNotNil(SSHAgentKeyTags.tag(for: "ecdsa-sha2-nistp256"))
        XCTAssertNotNil(SSHAgentKeyTags.tag(for: "ecdsa-sha2-nistp384"))
        XCTAssertNotNil(SSHAgentKeyTags.tag(for: "ecdsa-sha2-nistp521"))
        XCTAssertNotNil(SSHAgentKeyTags.tag(for: "ssh-ed25519-cert-v01@openssh.com"))
        XCTAssertNil(SSHAgentKeyTags.tag(for: "ssh-rsa"))
        XCTAssertNil(SSHAgentKeyTags.tag(for: "ssh-dss"))
        XCTAssertEqual(SSHAgentKeyTags.label(for: "ssh-ed25519"), "Ed25519")
    }

    /// 证书身份的签名算法必须是内层算法，而不是证书类型名。
    func testCertificateTagSignaturePrefixIsInnerAlgorithm() {
        XCTAssertEqual(SSHAgentKeyTags.Ed25519Certificate.publicKeyPrefix,
                       "ssh-ed25519-cert-v01@openssh.com")
        XCTAssertEqual(SSHAgentKeyTags.Ed25519Certificate.signaturePrefix, "ssh-ed25519")
        XCTAssertEqual(SSHAgentKeyTags.EcdsaP256Certificate.signaturePrefix,
                       "ecdsa-sha2-nistp256")
    }

    func testWireReaderRejectsTruncatedFrames() {
        var reader = SSHWireReader(data: Data([0, 0, 0, 8, 1, 2]))
        XCTAssertNil(reader.readString(), "长度超出剩余字节必须返回 nil")
    }

    func testAgentFactoryRejectsUnsupportedAlgorithm() {
        var blob = SSHWireString.string("ssh-rsa")
        blob.append(SSHWireString.string(Data(repeating: 3, count: 16)))
        XCTAssertThrowsError(try SSHAgentKeyFactory.make(identity: SSHAgentIdentity(blob: blob)))
    }

    func testSocketPathReflectsEnvironment() {
        // 不断言具体路径（CI 环境可能没有 agent），只断言类型一致性。
        XCTAssertEqual(SSHAgentClient.isAvailable, SSHAgentClient.socketPath() != nil)
    }

    /// 关键不变量：自定义公钥写出的 wire blob 必须与 agent 原始 blob **逐字节相同**。
    /// 一旦 `write(to:)` 多包或少包一层长度前缀，服务器就会认为公钥格式非法。
    func testCustomPublicKeyReproducesOriginalWireBlob() throws {
        let blob = ed25519Blob(seed: 11)
        let identity = SSHAgentIdentity(blob: blob)
        let publicKey = SSHAgentPublicKey<SSHAgentKeyTags.Ed25519>(keyMaterial: identity.keyMaterial)
        let stub = SSHAgentPrivateKey<SSHAgentKeyTags.Ed25519>(
            publicKey: publicKey,
            signer: { _ in throw SSHAgentError.agentRejected }
        )
        let nioKey = NIOSSHPrivateKey(custom: stub).publicKey
        var buffer = ByteBufferAllocator().buffer(capacity: 128)
        nioKey.write(to: &buffer)
        XCTAssertEqual(Data(buffer.readableBytesView), blob)
    }
}

// MARK: - OpenSSH 证书

final class OpenSSHCertificateTests: XCTestCase {

    func testRejectsNonCertificateText() {
        XCTAssertThrowsError(try OpenSSHCertificate.parse(text: "ssh-ed25519 AAAAC3Nza test"))
        XCTAssertThrowsError(try OpenSSHCertificate.parse(text: ""))
        XCTAssertThrowsError(try OpenSSHCertificate.parse(text: "only-one-field"))
    }

    func testRejectsInvalidBase64() {
        XCTAssertThrowsError(
            try OpenSSHCertificate.parse(text: "ssh-ed25519-cert-v01@openssh.com !!!notbase64!!!")
        )
    }

    func testRejectsBlobWithoutCertificatePrefix() {
        var blob = SSHWireString.string("ssh-ed25519")
        blob.append(SSHWireString.string(Data(repeating: 4, count: 32)))
        XCTAssertThrowsError(try OpenSSHCertificate.parse(blob: blob))
    }
}

// MARK: - SOCKS5 口令比较

final class SocksCredentialComparisonTests: XCTestCase {

    func testConstantTimeEqualsMatchesOnlyIdenticalStrings() {
        XCTAssertTrue(TunnelSession.constantTimeEquals("p@ssw0rd", "p@ssw0rd"))
        XCTAssertTrue(TunnelSession.constantTimeEquals("", ""))
        XCTAssertFalse(TunnelSession.constantTimeEquals("p@ssw0rd", "p@ssw0rD"))
        XCTAssertFalse(TunnelSession.constantTimeEquals("abc", "abcd"))
        XCTAssertFalse(TunnelSession.constantTimeEquals("", "a"))
        XCTAssertFalse(TunnelSession.constantTimeEquals("中文口令", "中文口今"))
    }

    func testConstantTimeEqualsHandlesUnicodeByteLengths() {
        // "é" 是 2 字节 UTF-8；字符数相同但字节数不同必须判不等。
        XCTAssertFalse(TunnelSession.constantTimeEquals("é", "e"))
        XCTAssertTrue(TunnelSession.constantTimeEquals("é", "é"))
    }
}
