import DarkbloomClusterProtocol
import DarkbloomProcessHardening
import Darwin
import Foundation
import MLX

/// The worker's MLX default library, bound as the provider binds its own: the
/// `mlx.metallib` beside this executable (then in `Resources/`) is read once
/// into read-only memory and its bytes go to MLX before any GPU work, so a
/// later change to the file cannot change the kernels. `sha256` is the digest
/// of those bytes. MLX keeps the bytes for as long as Metal uses them.
final class WorkerMetallibBinding: @unchecked Sendable {
    private let lock = NSLock()
    private let install: @Sendable (NSData) throws -> Void
    private var digest: String?

    init(install: @escaping @Sendable (NSData) throws -> Void = { try GPU.setDefaultLibrary($0) }) {
        self.install = install
    }

    /// The process's binding, made by `WorkerMain` before any GPU work.
    static let process = WorkerMetallibBinding()

    /// Binds the process's library from the `mlx.metallib` beside this
    /// executable and returns the digest of the bytes MLX got.
    @discardableResult
    static func bindProcess() throws -> String {
        try process.bind(executableURL: executableURL())
    }

    /// Compares the digest of the bytes MLX got with the one the launcher
    /// checked (`--metallib-sha256`) and returns the line reporting the result.
    /// A difference always refuses. The installed owner always passes the
    /// digest, so a release worker (`required`) refuses to start without one;
    /// a local build started by hand may omit it and then runs its own bound
    /// bytes, whose digest the returned line names.
    static func requireLaunchDigest(bound: String, expected: String?, required: Bool) throws -> String {
        guard let expected else {
            guard !required else {
                throw WorkerFailure.invalid("A release worker needs the metallib digest its launcher checked (\(ClusterWorkerMetallibDigest.argument))")
            }
            return "darkbloom-metallib-v1 sha256=\(bound) launcher=none"
        }
        guard expected == bound else {
            throw WorkerFailure.invalid("The worker's metallib bytes differ from the digest its launcher checked")
        }
        return "darkbloom-metallib-v1 sha256=\(bound) launcher=matched"
    }

    /// SHA-256 of the bytes MLX creates its default library from, or nil
    /// before `bind`.
    var sha256: String? { lock.withLock { digest } }

    /// Binds the library once. A second call returns the first digest.
    @discardableResult
    func bind(executableURL: URL) throws -> String {
        try lock.withLock {
            if let digest { return digest }
            guard let source = ProcessMetallibImage.locate(
                besideExecutable: executableURL,
                fileExists: { FileManager.default.fileExists(atPath: $0.path) })
            else { throw WorkerFailure.invalid("No mlx.metallib beside the worker") }
            let image: ProcessMetallibImage
            do { image = try ProcessMetallibImage.read(source) } catch {
                throw WorkerFailure.invalid("Cannot read the mlx.metallib beside the worker: \(error)")
            }
            do { try install(image.bytes) } catch {
                throw WorkerFailure.invalid("MLX refused the worker's metallib bytes: \(error)")
            }
            digest = image.sha256
            return image.sha256
        }
    }

    /// This executable, with symbolic links resolved.
    private static func executableURL() throws -> URL {
        var capacity: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &capacity)
        guard capacity > 1, capacity <= 4096 else { throw WorkerFailure.invalid("Executable path exceeds bound") }
        var bytes = [CChar](repeating: 0, count: Int(capacity))
        guard _NSGetExecutablePath(&bytes, &capacity) == 0 else { throw WorkerFailure.invalid("Cannot resolve executable") }
        let path = String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }
}
