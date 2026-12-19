import AppKit
import ObjectiveC

func debugLog(_ message: String) {}

private final class UpdateResponses: URLProtocol, @unchecked Sendable {
    enum FeedMode: String { case ok, status503, invalidXML, timeout }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [String] = []
    nonisolated(unsafe) private static var mode: FeedMode = .ok

    static func setMode(_ newMode: FeedMode) { lock.withLock { mode = newMode } }
    static func resetRequests() { lock.withLock { requests = [] } }
    static var paths: [String] { lock.withLock { requests } }

    private static let feedPath = "/wonaren/copy-attach/releases.atom"

    private static let feedXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <entry>
        <link rel="alternate" type="text/html" href="https://github.com/wonaren/copy-attach/releases/tag/v0.111.1"/>
        <content type="html">Notes A</content>
      </entry>
      <entry>
        <link rel="alternate" type="text/html" href="https://github.com/wonaren/copy-attach/releases/tag/v0.111.2"/>
        <content type="html">   </content>
      </entry>
    </feed>
    """

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func respond(status: Int, body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func startLoading() {
        let url = request.url!
        let snapshot: (FeedMode, String, String) = Self.lock.withLock {
            Self.requests.append("\(url.host ?? "")\(url.path)")
            return (Self.mode, url.host ?? "", url.path)
        }
        guard snapshot.1 == "github.com", snapshot.2 == Self.feedPath else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        switch snapshot.0 {
        case .timeout:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        case .status503:
            respond(status: 503, body: "")
        case .invalidXML:
            respond(status: 200, body: "not xml")
        case .ok:
            respond(status: 200, body: Self.feedXML)
        }
    }

    override func stopLoading() {}
}

private extension URLSessionConfiguration {
    @objc class func testDefault() -> URLSessionConfiguration {
        let config = testDefault()
        config.protocolClasses = [UpdateResponses.self]
        config.urlCache = nil
        return config
    }

    @objc class func testEphemeral() -> URLSessionConfiguration {
        let config = testEphemeral()
        config.protocolClasses = [UpdateResponses.self]
        return config
    }
}

@main
struct UpdateNotesTest {
    @MainActor
    static func main() async throws {
        let status = try await run()
        exit(status)
    }

    @MainActor
    static func run() async throws -> Int32 {
        precondition(Bundle.main.bundleIdentifier == nil)
        let defaults = UserDefaults.standard
        let domain = ProcessInfo.processInfo.processName
        let saved = defaults.persistentDomain(forName: domain)
        defer {
            if let saved { defaults.setPersistentDomain(saved, forName: domain) }
            else { defaults.removePersistentDomain(forName: domain) }
        }
        for (original, replacement) in [
            (#selector(getter: URLSessionConfiguration.default), #selector(URLSessionConfiguration.testDefault)),
            (#selector(getter: URLSessionConfiguration.ephemeral), #selector(URLSessionConfiguration.testEphemeral))
        ] {
            method_exchangeImplementations(
                class_getClassMethod(URLSessionConfiguration.self, original)!,
                class_getClassMethod(URLSessionConfiguration.self, replacement)!
            )
        }
        defaults.removeObject(forKey: UpdateBadge.pendingVersionKey)
        defaults.removeObject(forKey: UpdateBadge.pendingNotesKey)
        let downloader = UpdateDownloader()
        var failures: [String] = []
        let cases: [(version: String, mode: UpdateResponses.FeedMode, expected: String?)] = [
            ("0.111.1", .ok, "Notes A"),
            ("0.111.2", .ok, nil),
            ("0.111.3", .ok, nil),
            ("0.111.4", .status503, nil),
            ("0.111.5", .invalidXML, nil),
            ("0.111.1", .timeout, nil),
        ]
        for testCase in cases {
            UpdateResponses.resetRequests()
            UpdateResponses.setMode(testCase.mode)
            defaults.removeObject(forKey: UpdateBadge.pendingVersionKey)
            defaults.removeObject(forKey: UpdateBadge.pendingNotesKey)
            downloader.startDownload(version: testCase.version)
            downloader.startDownload(version: "0.111.99")
            let deadline = ContinuousClock.now + .seconds(3)
            while downloader.phase.isBusy && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let paths = UpdateResponses.paths
            precondition(paths.contains("github.com/wonaren/copy-attach/releases.atom"),
                         "The real notes feed request did not reach the test transport")
            precondition(paths.count == 3,
                         "Expected feed, GitHub asset and Lanzou requests for \(testCase.version), got \(paths)")
            guard case .failed = downloader.phase else {
                preconditionFailure("Package requests must fail before installation")
            }
            let actual = defaults.string(forKey: UpdateBadge.pendingNotesKey)
            if actual != testCase.expected {
                failures.append("\(testCase.version) [\(testCase.mode.rawValue)]: expected \(String(describing: testCase.expected)), got \(String(describing: actual))")
            }
            precondition(defaults.string(forKey: UpdateBadge.pendingVersionKey) == nil)
        }
        downloader.phase = .installing
        defaults.set("Installing notes", forKey: UpdateBadge.pendingNotesKey)
        downloader.startDownload(version: "0.111.99")
        precondition(downloader.phase == .installing)
        precondition(defaults.string(forKey: UpdateBadge.pendingNotesKey) == "Installing notes")
        guard failures.isEmpty else {
            failures.forEach { print("FAIL: \($0)") }
            return 1
        }
        print("PASS: real startDownload path reads the releases.atom feed, keeps matching notes, and clears stale notes after empty, missing, HTTP, XML and timeout failures; busy downloads are preserved")
        return 0
    }
}
