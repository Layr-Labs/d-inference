/// Binds MLX's default Metal library to bytes this process read and hashed.

import DarkbloomProcessHardening
import Foundation
import MLX
import os

private let bindingLogger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "security")

public struct RuntimeMetallibBindingInfo: Sendable, Equatable {
    /// The file the library was read from, with symbolic links resolved.
    public let sourceURL: URL
    /// SHA-256 of the bytes MLX creates the default library from.
    public let digest: String
}

/// Reads the selected `mlx.metallib` once into read-only memory
/// (`ProcessMetallibImage`), hashes those bytes, and gives the same bytes to
/// MLX before the first GPU operation. The reported digest is therefore the
/// digest of the library Metal creates; a later change to the file cannot
/// change it. The binder keeps no copy: MLX holds the bytes for as long as
/// Metal uses them.
final class RuntimeMetallibBinder: @unchecked Sendable {
    private let lock = NSLock()
    private let locateDefault: @Sendable () -> URL?
    private let install: @Sendable (NSData) throws -> Void
    private var bound: RuntimeMetallibBindingInfo?

    init(
        locateDefault: @escaping @Sendable () -> URL?,
        install: @escaping @Sendable (NSData) throws -> Void
    ) {
        self.locateDefault = locateDefault
        self.install = install
    }

    func bind(from explicitURL: URL?) -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard let requestedURL = explicitURL ?? locateDefault() else {
            return nil
        }
        let sourceURL = requestedURL.standardizedFileURL.resolvingSymlinksInPath()

        if let bound {
            guard bound.sourceURL == sourceURL else {
                bindingLogger.error(
                    "Refusing conflicting runtime metallib source: bound=\(bound.sourceURL.path, privacy: .public) requested=\(sourceURL.path, privacy: .public)"
                )
                return nil
            }
            // MLX keeps the bytes it got; a rebind only proves the file still
            // holds them. Hashing in chunks keeps no second copy resident.
            guard hashFile(atPath: sourceURL.path) == bound.digest else {
                bindingLogger.error(
                    "Refusing changed runtime metallib bytes at \(sourceURL.path, privacy: .public)"
                )
                return nil
            }
            return bound.digest
        }

        do {
            let image = try ProcessMetallibImage.read(sourceURL)
            try install(image.bytes)
            let info = RuntimeMetallibBindingInfo(sourceURL: image.sourceURL, digest: image.sha256)
            bound = info
            return info.digest
        } catch {
            bindingLogger.error(
                "Failed to bind runtime metallib at \(sourceURL.path, privacy: .public): \(error)"
            )
            return nil
        }
    }

    func bindingInfo() -> RuntimeMetallibBindingInfo? {
        lock.lock()
        defer { lock.unlock() }
        return bound
    }
}

private let runtimeMetallibBinder = RuntimeMetallibBinder(
    locateDefault: { locateRuntimeMetallib() },
    install: { try GPU.setDefaultLibrary($0) }
)

/// Give MLX the selected metallib's bytes before the first GPU diagnostic or
/// operation. Passing `nil` selects the production colocated metallib.
/// Rebinding is idempotent only when the canonical source matches and the file
/// still holds the bound bytes; a different source or changed bytes fail
/// closed without changing MLX state. A first bind after MLX has already
/// created its default library fails, because those bytes are unknown.
///
/// The returned digest describes the bytes Metal creates the library from.
public func bindRuntimeMetallibForMLX(from explicitURL: URL? = nil) -> String? {
    runtimeMetallibBinder.bind(from: explicitURL)
}

/// The source and digest of the library bytes bound to MLX.
public func runtimeMetallibBindingInfo() -> RuntimeMetallibBindingInfo? {
    runtimeMetallibBinder.bindingInfo()
}

/// SHA-256 of the bytes MLX creates its default library from. Returns nil
/// until binding succeeds.
public func metallibHash() -> String? {
    runtimeMetallibBinder.bindingInfo()?.digest
}
