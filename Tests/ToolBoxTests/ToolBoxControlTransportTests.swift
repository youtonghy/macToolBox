import Darwin
import Security
import XCTest
@testable import ToolBoxCore
import ToolBoxControlProtocol

final class ToolBoxControlClientIdentityVerifierTests: XCTestCase {
    func testAcceptsSameUserProcessSatisfyingRequirement() throws {
        let verifier = try ToolBoxControlClientIdentityVerifier(
            codeSigningRequirement: try ToolBoxControlTestIdentity.ownDesignatedRequirement()
        )

        XCTAssertEqual(verifier.evaluate(try ToolBoxControlTestIdentity.ownPeer()), .accepted)
    }

    func testRejectsProcessNotSatisfyingRequirement() throws {
        let verifier = try ToolBoxControlClientIdentityVerifier(
            codeSigningRequirement: #"identifier "com.example.not-toolbox-cli""#
        )

        guard case .requirementNotSatisfied = verifier.evaluate(try ToolBoxControlTestIdentity.ownPeer()) else {
            return XCTFail("a process outside the requirement must be rejected")
        }
    }

    func testRejectsDifferentUserEvenWhenCodeMatches() throws {
        let verifier = try ToolBoxControlClientIdentityVerifier(
            codeSigningRequirement: try ToolBoxControlTestIdentity.ownDesignatedRequirement()
        )
        var peer = try ToolBoxControlTestIdentity.ownPeer()
        peer.effectiveUserIdentifier = geteuid() &+ 1

        XCTAssertEqual(verifier.evaluate(peer), .differentUser)
    }

    func testRejectsPeerWithoutAuditToken() throws {
        let verifier = try ToolBoxControlClientIdentityVerifier(
            codeSigningRequirement: try ToolBoxControlTestIdentity.ownDesignatedRequirement()
        )
        var peer = try ToolBoxControlTestIdentity.ownPeer()
        peer.auditToken = nil

        XCTAssertEqual(verifier.evaluate(peer), .missingAuditToken)
    }

    func testInvalidRequirementTextThrows() {
        XCTAssertThrowsError(
            try ToolBoxControlClientIdentityVerifier(codeSigningRequirement: "not a requirement (")
        )
    }

    /// The test host is ToolBox.app, so this is the same helper the shipped
    /// transport derives its requirement from. Its designated requirement
    /// must not be satisfied by an unrelated binary (this test process).
    func testEmbeddedHelperRequirementRejectsOtherCode() throws {
        let helperURL = ToolBoxControlTransportConfiguration.defaultExpectedHelperURL()
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "test host does not embed the toolbox helper"
        )
        let verifier = try ToolBoxControlClientIdentityVerifier(expectedHelperURL: helperURL)

        XCTAssertFalse(verifier.accepts(try ToolBoxControlTestIdentity.ownPeer()))
    }
}

@MainActor
final class ToolBoxControlTransportTests: XCTestCase {
    private var directoryURL: URL!

    override func setUp() async throws {
        // sockaddr_un paths are limited to 104 bytes; keep this short.
        directoryURL = URL(fileURLWithPath: "/tmp/tbcli-\(UUID().uuidString.prefix(8))", isDirectory: true)
    }

    override func tearDown() async throws {
        if let directoryURL {
            try? FileManager.default.removeItem(at: directoryURL)
        }
    }

    func testAcceptedPeerReceivesHandlerResponse() async throws {
        let transport = try makeTransport(
            requirement: try ToolBoxControlTestIdentity.ownDesignatedRequirement()
        )
        try transport.start()
        defer { transport.stop() }

        let request = ToolBoxControlRequestEnvelope(requestID: "accepted-1", request: .status)
        let response = try await exchange(request)

        let decoded = try ToolBoxControlJSONCodec.decodeResponse(try XCTUnwrap(response))
        XCTAssertEqual(decoded.requestID, "accepted-1")
        XCTAssertEqual(decoded.error?.message, "handled")
    }

    func testPeerOutsideRequirementIsDisconnectedWithoutResponse() async throws {
        let transport = try makeTransport(requirement: #"identifier "com.example.not-toolbox-cli""#)
        try transport.start()
        defer { transport.stop() }

        let request = ToolBoxControlRequestEnvelope(requestID: "rejected-1", request: .status)
        let response = try await exchange(request)

        XCTAssertNil(response)
    }

    func testSilentPeerIsTimedOut() async throws {
        let transport = try makeTransport(
            requirement: try ToolBoxControlTestIdentity.ownDesignatedRequirement(),
            sessionIOTimeoutSeconds: 1
        )
        try transport.start()
        defer { transport.stop() }

        let socketPath = socketURL.path
        let started = Date()
        let response = try await Task.detached {
            try ToolBoxControlTestSocket.connectAndWait(path: socketPath, clientTimeoutSeconds: 10)
        }.value

        // The server gives up after its 1 s read timeout and answers with an
        // invalid-request failure instead of pinning a thread forever.
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        let decoded = try ToolBoxControlJSONCodec.decodeResponse(try XCTUnwrap(response))
        XCTAssertEqual(decoded.error?.code, .invalidRequest)
    }

    private var socketURL: URL {
        directoryURL.appendingPathComponent("c.sock", isDirectory: false)
    }

    private func makeTransport(
        requirement: String,
        sessionIOTimeoutSeconds: Int = 15
    ) throws -> ToolBoxControlTransport {
        let configuration = ToolBoxControlTransportConfiguration(
            endpointFileURL: directoryURL.appendingPathComponent("control.json", isDirectory: false),
            socketFileURL: socketURL,
            appVersion: "test",
            sessionIOTimeoutSeconds: sessionIOTimeoutSeconds
        )
        return ToolBoxControlTransport(
            configuration: configuration,
            handler: ToolBoxControlClosureRequestHandler { request in
                .failure(
                    requestID: request.requestID,
                    error: ToolBoxControlErrorDTO(code: .unavailable, message: "handled")
                )
            },
            identityVerifier: try ToolBoxControlClientIdentityVerifier(codeSigningRequirement: requirement)
        )
    }

    private func exchange(_ request: ToolBoxControlRequestEnvelope) async throws -> Data? {
        let payload = try ToolBoxControlJSONCodec.encodeRequest(request)
        let socketPath = socketURL.path
        // Blocking socket I/O runs off the main actor, which the handler needs.
        return try await Task.detached {
            try ToolBoxControlTestSocket.exchange(path: socketPath, payload: payload)
        }.value
    }
}

private enum ToolBoxControlTestIdentity {
    static func ownDesignatedRequirement() throws -> String {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            throw XCTSkip("unable to resolve own code object")
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            throw XCTSkip("unable to resolve own static code")
        }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
              let requirement
        else {
            throw XCTSkip("test host has no designated requirement")
        }
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else {
            throw XCTSkip("unable to render own designated requirement")
        }
        return text as String
    }

    static func ownPeer() throws -> ToolBoxControlPeerIdentity {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            throw XCTSkip("unable to read own audit token")
        }
        return ToolBoxControlPeerIdentity(
            processIdentifier: getpid(),
            effectiveUserIdentifier: geteuid(),
            auditToken: token
        )
    }
}

private enum ToolBoxControlTestSocket {
    struct SocketError: Error {
        var operation: String
        var code: Int32
    }

    /// Sends one framed request and returns the framed response, or nil when
    /// the server closes the connection without answering.
    static func exchange(path: String, payload: Data) throws -> Data? {
        let descriptor = try connect(path: path, timeoutSeconds: 10)
        defer { close(descriptor) }
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        frame.append(payload)
        try frame.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                // A rejected peer may already be disconnected.
                guard written > 0 else { return }
                offset += written
            }
        }
        return try readFrame(descriptor)
    }

    /// Connects and sends nothing, returning whatever the server sends.
    static func connectAndWait(path: String, clientTimeoutSeconds: Int) throws -> Data? {
        let descriptor = try connect(path: path, timeoutSeconds: clientTimeoutSeconds)
        defer { close(descriptor) }
        return try readFrame(descriptor)
    }

    private static func connect(path: String, timeoutSeconds: Int) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw SocketError(operation: "socket", code: errno) }
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(descriptor)
            throw SocketError(operation: "connect", code: code)
        }
        return descriptor
    }

    private static func readFrame(_ descriptor: Int32) throws -> Data? {
        guard let header = try readExactly(4, from: descriptor) else { return nil }
        let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return try readExactly(Int(length), from: descriptor)
    }

    private static func readExactly(_ count: Int, from descriptor: Int32) throws -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let readCount = data.withUnsafeMutableBytes {
                read(descriptor, $0.baseAddress!.advanced(by: offset), count - offset)
            }
            if readCount < 0, errno == EINTR { continue }
            if readCount < 0, errno == ECONNRESET { return nil }
            if readCount < 0 { throw SocketError(operation: "read", code: errno) }
            if readCount == 0 { return nil }
            offset += readCount
        }
        return data
    }
}
