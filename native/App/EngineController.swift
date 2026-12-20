import Foundation
import Darwin

@MainActor final class EngineController {
    let resources: URL
    let dataDirectory: URL
    private(set) var process: Process?
    private var lifecycle = 0
    private var stopping: Task<Void, Never>?
    private var output: FileHandle?
    private(set) var logURL: URL?
    var running: Bool { process?.isRunning == true }
    init(resources: URL = Bundle.main.resourceURL!, dataDirectory: URL? = nil) {
        self.resources = resources
        self.dataDirectory = dataDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Wavelength", isDirectory: true)
    }
    private func checkStartup(_ revision: Int) throws {
        try Task.checkCancellation()
        guard lifecycle == revision else { throw CancellationError() }
    }
    func start() async throws -> APIClient {
        try Task.checkCancellation()
        lifecycle += 1
        let revision = lifecycle
        await stopProcess()
        try checkStartup(revision)
        let executable = resources.appendingPathComponent("bin/bun")
        let entry = resources.appendingPathComponent("engine/src/index.ts")
        let bridge = resources.appendingPathComponent("bin/WebMusicBridge")
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.isExecutableFile(atPath: bridge.path),
              FileManager.default.fileExists(atPath: entry.path) else {
            throw AppError(message: "The app bundle is incomplete. Rebuild Wavelength and retry.")
        }
        let data = dataDirectory
        let logs = data.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let instance = UUID().uuidString
        let log = logs.appendingPathComponent("engine-\(instance).log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw AppError(message: "Cannot create the engine log in Application Support.")
        }
        let output = try FileHandle(forWritingTo: log)
        self.output = output
        logURL = log
        let process = Process()
        process.executableURL = executable
        process.arguments = [entry.path]
        process.currentDirectoryURL = resources.appendingPathComponent("engine")
        var environment = ProcessInfo.processInfo.environment
        environment["PORT"] = "0"
        environment["WAVELENGTH_INSTANCE"] = instance
        environment["WAVELENGTH_PARENT_PIPE"] = "1"
        environment["WAVELENGTH_DATA_DIR"] = data.path
        environment["WAVELENGTH_WEB_MUSIC_BRIDGE"] = bridge.path
        process.environment = environment
        // Closing the app's end of this pipe also stops the engine after a crash.
        process.standardInput = Pipe()
        process.standardOutput = output
        process.standardError = output
        self.process = process
        do {
            try checkStartup(revision)
            try process.run()
            for _ in 0..<100 {
                try checkStartup(revision)
                guard process.isRunning else {
                    if process.terminationStatus == EX_TEMPFAIL {
                        throw AppError(message: "Another Wavelength engine is using your saved data. Quit the other copy or stop the developer engine, then retry startup.")
                    }
                    throw AppError(message: "The engine stopped during startup. \(log.path)")
                }
                let handle = try FileHandle(forReadingFrom: log)
                let text = String(data: try handle.read(upToCount: 65536) ?? Data(), encoding: .utf8) ?? ""
                try handle.close()
                if let range = text.range(of: #"http://127\.0\.0\.1:[0-9]+"#, options: .regularExpression),
                   let url = URL(string: String(text[range])) {
                    let api = APIClient(baseURL: url)
                    let ready: ReadyResponse = try await api.call("/api/ready")
                    try checkStartup(revision)
                    guard ready.ready, ready.instance == instance else { throw AppError(message: "The engine readiness response did not match this app instance.") }
                    let session: SessionResponse = try await api.call("/api/session")
                    try checkStartup(revision)
                    api.token = session.token
                    return api
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw AppError(message: "The engine did not start within 10 seconds. Check \(log.path) and retry.")
        } catch {
            if self.process === process { await stopProcess() }
            throw error
        }
    }
    func stop() async {
        lifecycle += 1
        await stopProcess()
    }
    private func stopProcess() async {
        if let stopping { await stopping.value; return }
        guard let owned = process else { return }
        // Overlapping callers share cleanup, even when the startup task was cancelled.
        let cleanup = Task {
            defer {
                process = nil
                try? output?.close()
                output = nil
                stopping = nil
            }
            guard owned.isRunning else { return }
            owned.terminate()
            for _ in 0..<40 {
                if !owned.isRunning { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if owned.isRunning { kill(owned.processIdentifier, SIGKILL) }
        }
        stopping = cleanup
        await cleanup.value
    }
}
