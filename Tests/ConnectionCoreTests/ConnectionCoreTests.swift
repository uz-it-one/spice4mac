import XCTest
@testable import ConnectionCore

final class ConnectionCoreTests: XCTestCase {
    func testPlaintextRequiresExplicitConsent() throws {
        let request = try LaunchRequest.parse(arguments: ["--host", "localhost", "--port", "5900"])
        XCTAssertThrowsError(try request.resolveConnection())
        let allowed = try LaunchRequest.parse(arguments: ["--host", "localhost", "--port", "5900", "--insecure"])
        XCTAssertTrue(try XCTUnwrap(allowed.resolveConnection()).insecure)
    }

    func testVVPreservesSecurityAndUnescapesCA() throws {
        let file = """
        [virt-viewer]
        type=spice
        host=vm.example
        port=-1
        tls-port=5901
        password=secret
        ca=one\\ntwo\\n
        host-subject=CN=vm.example
        secure-channels=all
        delete-this-file=1
        """
        let options = try ConnectionOptions.fromVV(data: Data(file.utf8))
        try options.validate()
        XCTAssertEqual(options.caPEM, "one\ntwo\n")
        XCTAssertNil(options.port)
        XCTAssertEqual(options.tlsPort, 5901)
        XCTAssertEqual(options.certificateSubject, "CN=vm.example")
        XCTAssertFalse(String(decoding: try options.redactedJSON(), as: UTF8.self).contains("secret"))
    }

    func testVVRejectsUnknownSecurityOptionsAndDuplicateKeys() {
        for extra in ["host=other", "disable-channels=main", "username=admin", "secure-channels=main", "ca=bad\\x"] {
            let file = "[virt-viewer]\ntype=spice\nhost=example\ntls-port=5901\n\(extra)\n"
            XCTAssertThrowsError(try ConnectionOptions.fromVV(data: Data(file.utf8)), extra)
        }
    }

    func testHostileFilesRejected() {
        XCTAssertThrowsError(try ConnectionOptions.fromVV(data: Data(repeating: 65, count: 1_048_577)))
        XCTAssertThrowsError(try ConnectionOptions.fromVV(data: Data([0xff])))
        XCTAssertThrowsError(try ConnectionOptions.fromVV(data: Data("[virt-viewer]\ntype=vnc\nhost=x\n".utf8)))
    }

    func testURIAndIPv6() throws {
        let request = try LaunchRequest.parse(arguments: ["spice://[::1]?tls-port=5901"])
        let options = try XCTUnwrap(request.resolveConnection())
        XCTAssertEqual(options.host, "::1")
        XCTAssertEqual(options.tlsPort, 5901)
        for uri in ["spice://user:secret@host:5900", "spice://host?password=secret", "spice://host?tls-port=5901&tls-port=5902", "spice://host/path"] {
            XCTAssertThrowsError(try ConnectionOptions.fromURI(uri))
        }
    }

    func testSecretPipeAndRoundTrip() throws {
        let request = try LaunchRequest.parse(arguments: ["--host", "example", "--tls-port", "5901", "--password-stdin"])
        let options = try XCTUnwrap(request.resolveConnection(stdin: Data("secret\r\n".utf8)))
        XCTAssertEqual(options.password, "secret")
        let child = try LaunchRequest.parse(arguments: ["--connection-stdin", "--timeout", "5", "--exit-after-connect"])
        XCTAssertEqual(try child.resolveConnection(stdin: JSONEncoder().encode(options)), options)
        XCTAssertEqual(child.forwardedArguments, ["--timeout", "5", "--exit-after-connect"])
        XCTAssertThrowsError(try child.resolveConnection(stdin: Data("{}".utf8)))
    }

    func testConflictingAndInvalidArguments() {
        for args in [["--host"], ["--host", "a", "--host", "b"], ["--host", "x", "--port", "65536"], ["--connection-stdin", "--host", "x"], ["--timeout", "nan"], ["--timeout", "-1"], ["--password", "secret"], ["--validate"]] {
            XCTAssertThrowsError(try LaunchRequest.parse(arguments: args), args.joined(separator: " "))
        }
        XCTAssertThrowsError(try ConnectionOptions(host: "x", tlsPort: 5901, insecure: true).validate())
    }

    func testProxyRejectsCredentialsAndPaths() {
        for url in ["http://user:secret@proxy:3128", "http://proxy/command", "file:///tmp/a", "http://proxy?q=a"] {
            XCTAssertThrowsError(try ConnectionOptions(host: "x", tlsPort: 5901, proxy: url).validate())
        }
    }

    func testSessionDefaultsAndOptOut() throws {
        let args = ["--host", "localhost", "--port", "5900", "--insecure"]
        let request = try LaunchRequest.parse(arguments: args)
        let defaults = try XCTUnwrap(request.resolveConnection())
        XCTAssertTrue(request.wait)
        XCTAssertTrue(defaults.clipboard)
        XCTAssertTrue(defaults.audio)
        let disabled = try LaunchRequest.parse(arguments: args + ["--no-clipboard", "--no-audio", "--no-auto-resize"])
        XCTAssertFalse(try XCTUnwrap(disabled.resolveConnection()).clipboard)
        XCTAssertFalse(try XCTUnwrap(disabled.resolveConnection()).audio)
        XCTAssertEqual(disabled.forwardedArguments, ["--no-auto-resize"])
        let vv = try ConnectionOptions.fromVV(data: Data("[virt-viewer]\ntype=spice\nhost=example\ntls-port=5901\n".utf8))
        XCTAssertTrue(vv.clipboard)
        XCTAssertTrue(vv.audio)
    }

    func testBoundedReader() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 65, count: 12).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        XCTAssertThrowsError(try readLimited(file: path, limit: 10))
        XCTAssertEqual(try readLimited(file: path, limit: 12).count, 12)
    }

    func testConnectionFormBuildsValidatedOptions() throws {
        var form = ConnectionForm()
        form.host = "vm.example"; form.port = "5901"; form.ticket = "secret"; form.subject = "CN=vm.example"
        let tls = try form.connectionOptions()
        XCTAssertEqual(tls.tlsPort, 5901)
        XCTAssertNil(tls.port)
        XCTAssertFalse(tls.insecure)
        XCTAssertEqual(tls.password, "secret")
        XCTAssertNil(tls.proxy, "Empty fields must become nil, not empty strings")
        XCTAssertEqual(ConnectionForm(tls), form, "Options round-trip into the same form")

        form.tls = false
        let plain = try form.connectionOptions()
        XCTAssertEqual(plain.port, 5901)
        XCTAssertTrue(plain.insecure, "Turning TLS off in the form is the explicit plaintext consent")

        for port in ["", "0", "65536", "59a", "+5900", " 5900"] {
            form.port = port
            XCTAssertThrowsError(try form.connectionOptions(), port)
        }
    }

    func testConnectionFormPrefersCAPathOverImportedPEM() throws {
        var form = ConnectionForm(try ConnectionOptions.fromVV(data: Data("[virt-viewer]\ntype=spice\nhost=example\ntls-port=5901\nca=PEM\n".utf8)))
        XCTAssertEqual(try form.connectionOptions().caPEM, "PEM")
        form.caFile = "/path/ca.pem"
        let options = try form.connectionOptions()
        XCTAssertEqual(options.caFile, "/path/ca.pem")
        XCTAssertNil(options.caPEM, "Only one CA source may reach the session")
    }

    /// Mutation test for the untrusted-input parsers (.vv files, spice:// URIs): any input either
    /// parses or throws, and validating what parsed (as connect() does) either passes or throws;
    /// nothing traps. Seeded, so a failure reproduces.
    func testParsersSurviveMutatedInput() {
        var rng = SplitMix64(seed: 0x5EED_5B1C)
        let seeds = ["[virt-viewer]\ntype=spice\nhost=vm.example\ntls-port=5901\nca=-----BEGIN CERTIFICATE-----\\nAA==\\n-----END CERTIFICATE-----\nhost-subject=CN=vm\nproxy=http://proxy:3128\npassword=x\n",
                     "spice://[fe80::1]:5900?tls-port=5901", "spice://vm.example?port=5900&tls-port=5901"]
        let alphabet = Array("[]=\n\\%:/?&@#-_.0123456789abcxyzAZ \t\r\u{0}\u{7f}é한".utf8)
        for iteration in 0..<4000 {
            var bytes = Array(seeds[iteration % seeds.count].utf8)
            for _ in 0..<Int(rng.next() % 8 + 1) {
                let position = bytes.isEmpty ? 0 : Int(rng.next() % UInt64(bytes.count))
                switch rng.next() % 4 {
                case 0 where !bytes.isEmpty: bytes.remove(at: position)
                case 1: bytes.insert(alphabet[Int(rng.next() % UInt64(alphabet.count))], at: position)
                case 2 where !bytes.isEmpty: bytes[position] = UInt8(truncatingIfNeeded: rng.next())
                default: bytes.insert(contentsOf: bytes.prefix(Int(rng.next() % 64)), at: position)
                }
            }
            let data = Data(bytes)
            if let options = try? ConnectionOptions.fromVV(data: data) { _ = try? options.validate(); _ = try? options.redactedJSON() }
            if let text = String(data: data, encoding: .utf8), let options = try? ConnectionOptions.fromURI(text) { _ = try? options.validate() }
        }
    }
}

private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
