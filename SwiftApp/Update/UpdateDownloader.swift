import AppKit
import Combine
import Foundation

@MainActor
final class UpdateDownloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = UpdateDownloader()

    @Published var phase: DownloadPhase = .idle

    enum DownloadPhase: Equatable {
        case idle
        case downloading(Double)
        case installing
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .downloading, .installing: return true
            case .idle, .failed: return false
            }
        }
    }

    enum UpdateError: LocalizedError, Equatable {
        case github(String)
        case lanzou(String)
        case install(String)

        var errorDescription: String? {
            switch self {
            case .github(let m), .lanzou(let m), .install(let m): return m
            }
        }
    }

    private static let lanzouShareURL: URL = {
        guard let url = URL(string: "https://wwbvw.lanzouv.com/b0341lhs5g") else {
            preconditionFailure("Invalid built-in Lanzou share URL")
        }
        return url
    }()
    private static let lanzouPassword = "1234"
    private static let lanzouFileBase = "https://wwbvw.lanzouv.com/"
    private static let nfdBase = "https://lz0.qaiu.top"

    private let dataSession: URLSession
    private var downloadSession: URLSession?
    nonisolated(unsafe) private var downloadContinuation: CheckedContinuation<URL, Error>?
    nonisolated(unsafe) private var downloadDestination: URL?

    override init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30 * 60
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36",
        ]
        dataSession = URLSession(configuration: config)
        super.init()
        downloadSession = URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    private static func normalizeVersion(_ version: String) -> String {
        var v = version.trimmingCharacters(in: .whitespacesAndNewlines)
        while v.hasPrefix("v") || v.hasPrefix("V") {
            v.removeFirst()
        }
        return v
    }

    func startDownload(version: String) {
        let cleanVersion = Self.normalizeVersion(version)
        switch phase {
        case .downloading, .installing:
            return
        case .idle, .failed:
            break
        }
        phase = .downloading(0)
        debugLog("[update] start download of v\(cleanVersion)")
        Self.cleanupLegacyArtifacts()
        Task {
            let notes = await UpdateChecker.releaseNotes(version: cleanVersion)
            UserDefaults.standard.set(notes, forKey: UpdateBadge.pendingNotesKey)
            await performDownload(version: cleanVersion)
        }
    }

    private func performDownload(version: String) async {
        let cleanVersion = Self.normalizeVersion(version)
        do {
            let package: URL
            do {
                debugLog("[update] downloading from GitHub: v\(cleanVersion)")
                package = try await downloadFromGitHub(version: cleanVersion)
            } catch {
                debugLog("[update] GitHub failed: \(error.localizedDescription); falling back to lanzou (NFD)")
                package = try await downloadFromLanzou(version: cleanVersion)
            }

            guard Self.looksLikeInstaller(package) else {
                throw UpdateError.install("下载的安装包无效（文件不完整）")
            }
            phase = .installing
            try install(package: package, version: cleanVersion)
        } catch {
            let message = (error as? UpdateError)?.errorDescription ?? error.localizedDescription
            debugLog("[update] FAILED: \(message)")
            phase = .failed(message)
        }
    }

    private func downloadFromGitHub(version: String) async throws -> URL {
        let cleanVersion = Self.normalizeVersion(version)
        let url = githubAssetURL(version: cleanVersion)
        switch await checkGitHubAssetReachable(url) {
        case .failure(let err):
            throw err
        case .success:
            break
        }
        debugLog("[update] downloading from GitHub: \(url.absoluteString)")
        return try await downloadFile(from: url, fileName: url.lastPathComponent)
    }

    #if arch(arm64)
    private static let architecture = "arm64"
    #elseif arch(x86_64)
    private static let architecture = "x86_64"
    #else
    #error("Unsupported CopyAttach architecture")
    #endif

    private static func assetName(version: String) -> String {
        "CopyAttach-\(normalizeVersion(version))-macos-\(architecture)"
    }

    private func githubAssetURL(version: String) -> URL {
        let cleanVersion = Self.normalizeVersion(version)
        let asset = Self.assetName(version: cleanVersion)
        guard let url = URL(string: "https://github.com/wonaren/copy-attach/releases/download/v\(cleanVersion)/\(asset).dmg") else {
            preconditionFailure("Invalid generated GitHub asset URL")
        }
        return url
    }

    private func checkGitHubAssetReachable(_ url: URL) async -> Result<Void, UpdateError> {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 8
        guard let (_, response) = try? await dataSession.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .failure(.github("GitHub 下载失败：无法连接"))
        }
        if http.statusCode == 404 {
            return .failure(.github("GitHub 下载失败：安装包未找到 (404)"))
        }
        guard (200..<400).contains(http.statusCode) else {
            return .failure(.github("GitHub 返回错误 (HTTP \(http.statusCode))"))
        }
        return .success(())
    }

    private func downloadFromLanzou(version: String) async throws -> URL {
        let cleanVersion = Self.normalizeVersion(version)
        guard let listURL = URL(string: "\(Self.nfdBase)/v2/getFileList?url=\(Self.urlEncode(Self.lanzouShareURL.absoluteString))&pwd=\(Self.lanzouPassword)") else {
            throw UpdateError.lanzou("蓝奏云列表地址无效")
        }
        let listJSON = try await fetchJSON(listURL)
        guard let files = listJSON["data"] as? [[String: Any]] else {
            throw UpdateError.lanzou("蓝奏云文件列表解析失败")
        }
        let fileName = Self.assetName(version: cleanVersion) + ".zip"
        guard let fileID = files.first(where: { $0["fileName"] as? String == fileName })?["fileId"] as? String,
              !fileID.isEmpty else {
            throw UpdateError.lanzou("蓝奏云上未找到安装包 \(fileName)")
        }
        debugLog("[update] lanzou (NFD) found: \(fileName)")

        let fileURL = Self.lanzouFileBase + fileID
        guard let parserURL = URL(string: "\(Self.nfdBase)/json/parser?url=\(Self.urlEncode(fileURL))&pwd=\(Self.lanzouPassword)") else {
            throw UpdateError.lanzou("蓝奏云解析地址无效")
        }
        let parserJSON = try await fetchJSON(parserURL)
        guard let data = parserJSON["data"] as? [String: Any],
              let directLink = data["directLink"] as? String,
              let directURL = URL(string: directLink) else {
            throw UpdateError.lanzou("蓝奏云直链解析失败")
        }
        debugLog("[update] lanzou direct link resolved: \(directURL.host ?? "?")")
        return try await downloadFile(from: directURL, fileName: fileName)
    }

    private func fetchJSON(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        let (data, response) = try await dataSession.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.lanzou("直链解析服务请求失败")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UpdateError.lanzou("直链解析服务响应无法解析")
        }
        guard let code = json["code"] as? Int, code == 200 else {
            let msg = json["msg"] as? String ?? "未知错误"
            throw UpdateError.lanzou("直链解析失败：\(msg)")
        }
        return json
    }

    private func downloadFile(from url: URL, fileName: String) async throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("CopyAttachUpdate", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destination = dir.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: destination)

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        guard let downloadSession else { throw UpdateError.install("下载器未就绪") }
        let task = downloadSession.downloadTask(with: request)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            downloadContinuation = cont
            downloadDestination = destination
            task.resume()
        }
    }

    private func install(package: URL, version: String) throws {
        let fm = FileManager.default
        let myPID = ProcessInfo.processInfo.processIdentifier
        let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("CopyAttachUpdate-install-\(myPID)", isDirectory: true)
        try? fm.removeItem(at: workDir)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        var dmg = package
        if package.pathExtension.lowercased() == "zip" {
            debugLog("[update] unzipping lanzou package")
            let unzipDir = workDir.appendingPathComponent("unzipped", isDirectory: true)
            try fm.createDirectory(at: unzipDir, withIntermediateDirectories: true)
            try runAndCheck("/usr/bin/ditto", ["-x", "-k", package.path, unzipDir.path], "解压安装包失败")
            let found = unzipDir.appendingPathComponent(Self.assetName(version: version) + ".dmg")
            guard fm.fileExists(atPath: found.path) else {
                throw UpdateError.install("安装包内未找到匹配的 DMG")
            }
            dmg = found
        }

        let mountPoint = workDir.appendingPathComponent("mnt", isDirectory: true)
        try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try runAndCheck("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, dmg.path], "挂载安装包失败")
        var isMounted = true
        defer {
            if isMounted {
                _ = try? runCapture("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"])
            }
        }

        let appSrc = mountPoint.appendingPathComponent("CopyAttach.app")
        guard fm.fileExists(atPath: appSrc.path) else {
            throw UpdateError.install("安装包内缺少 CopyAttach.app")
        }

        try validatePackageArchitectures(at: appSrc)

        let appDest = Bundle.main.bundleURL
        let staging = appDest.deletingLastPathComponent()
            .appendingPathComponent(".CopyAttach-update-staging-\(myPID)", isDirectory: true)
        try? fm.removeItem(at: staging)
        debugLog("[update] staging new app (\(version)) at \(staging.path)")
        try runAndCheck("/bin/cp", ["-R", appSrc.path, staging.path], "复制新版本失败")

        try runAndCheck("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet"], "卸载安装包失败")
        isMounted = false

        do {
            _ = try fm.replaceItemAt(appDest, withItemAt: staging)
        } catch {
            try? fm.removeItem(at: staging)
            throw UpdateError.install("替换应用失败：\(error.localizedDescription)")
        }
        debugLog("[update] new app installed at \(appDest.path)")
        UserDefaults.standard.set(version, forKey: UpdateBadge.pendingVersionKey)

        phase = .installing
        let downloadDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("CopyAttachUpdate", isDirectory: true)
        let scriptURL = workDir.appendingPathComponent("relaunch.sh")
        let script = """
        #!/bin/bash
        exec >> \(Self.shq(debugLogPath)) 2>&1
        echo "[update] relaunch: killing pid \(myPID)"
        kill \(myPID) 2>/dev/null || true
        for _ in $(seq 1 50); do
          kill -0 \(myPID) 2>/dev/null || break
          sleep 0.1
        done
        kill -9 \(myPID) 2>/dev/null || true
        open \(Self.shq(appDest.path))
        echo "[update] relaunch issued"
        rm -rf \(Self.shq(workDir.path)) 2>/dev/null || true
        rm -rf \(Self.shq(downloadDir.path)) 2>/dev/null || true
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try runAndCheck("/bin/bash", [scriptURL.path], "启动更新脚本失败")
    }

    func validatePackageArchitectures(at appURL: URL) throws {
        let fm = FileManager.default
        let files = [
            appURL.appendingPathComponent("Contents/MacOS/CopyAttach"),
            appURL.appendingPathComponent("Contents/Frameworks/libcopy_attach.dylib"),
        ]
        for file in files {
            guard fm.fileExists(atPath: file.path) else {
                throw UpdateError.install("安装包内缺少 \(file.lastPathComponent)")
            }
            let archs = try runCapture("/usr/bin/lipo", ["-archs", file.path], includeStandardError: false)
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            guard archs == [Self.architecture] else {
                let found = archs.isEmpty ? "未知" : archs.joined(separator: " ")
                throw UpdateError.install("安装包架构与当前应用不符（期望 \(Self.architecture)，实际 \(found)）")
            }
        }
    }

    private var debugLogPath: String { "/tmp/copyattach_debug.log" }

    @discardableResult
    private func runCapture(_ executable: String, _ arguments: [String], includeStandardError: Bool = true) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = includeStandardError ? pipe : FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw UpdateError.install("\(URL(fileURLWithPath: executable).lastPathComponent) 退出码 \(process.terminationStatus)：\(output.prefix(200))")
        }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    private func runAndCheck(_ executable: String, _ arguments: [String], _ failureMessage: String) throws {
        do {
            try runCapture(executable, arguments)
        } catch {
            throw UpdateError.install("\(failureMessage)（\(error.localizedDescription)）")
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
        Task { @MainActor in
            if case .downloading(let current) = self.phase,
               Int(current * 100) != Int(progress * 100) || progress >= 1 {
                self.phase = .downloading(progress)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let destination = downloadDestination else { return }
        let continuation = downloadContinuation
        downloadContinuation = nil
        do {
            try? FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            Task { @MainActor in
                continuation?.resume(returning: destination)
            }
        } catch {
            Task { @MainActor in
                continuation?.resume(throwing: error)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let continuation = downloadContinuation
        downloadContinuation = nil
        Task { @MainActor in
            continuation?.resume(throwing: error)
        }
    }

    static func urlEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func looksLikeInstaller(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 512 else { return false }
        handle.seek(toFileOffset: 0)
        let head = handle.readData(ofLength: 4)
        if head == Data("PK\u{03}\u{04}".utf8) { return true }
        handle.seek(toFileOffset: size - 512)
        let trailer = handle.readData(ofLength: 512)
        return trailer.contains(Data("koly".utf8))
    }

    private static func shq(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated static func cleanupLegacyArtifacts() {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let tmpPath = NSTemporaryDirectory()
            let tmpURL = URL(fileURLWithPath: tmpPath, isDirectory: true)

            detachStaleUpdateImages()

            if let items = try? fm.contentsOfDirectory(atPath: tmpPath) {
                for item in items where item.hasPrefix("CopyAttachUpdate") {
                    let itemURL = tmpURL.appendingPathComponent(item)
                    try? fm.removeItem(at: itemURL)
                }
            }
        }
    }

    nonisolated private static func detachStaleUpdateImages() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["info", "-plist"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let images = plist["images"] as? [[String: Any]] else { return }
            for image in images {
                let imagePath = (image["image-path"] as? String) ?? ""
                let entities = (image["system-entities"] as? [[String: Any]]) ?? []
                let isUpdateImage = imagePath.contains("CopyAttachUpdate")
                for entity in entities {
                    let mountPoint = (entity["mount-point"] as? String) ?? ""
                    let devEntry = (entity["dev-entry"] as? String) ?? ""
                    if isUpdateImage || mountPoint.contains("CopyAttachUpdate") {
                        let target = !mountPoint.isEmpty ? mountPoint : devEntry
                        if !target.isEmpty {
                            debugLog("[update] detaching stale mount: \(target)")
                            let detachProc = Process()
                            detachProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                            detachProc.arguments = ["detach", target, "-force", "-quiet"]
                            try? detachProc.run()
                            detachProc.waitUntilExit()
                        }
                    }
                }
            }
        } catch {
            debugLog("[update] failed to query hdiutil info: \(error.localizedDescription)")
        }
    }
}
