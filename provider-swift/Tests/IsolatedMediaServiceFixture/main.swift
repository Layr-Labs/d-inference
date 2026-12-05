// Copyright © 2026 Eigen Labs.
@preconcurrency import AVFoundation
import CoreImage
import DarkbloomMediaDecoderProtocol
import DarkbloomMediaDecoderService
import Foundation
@testable import ProviderCore

// Test-only (`IsolatedMediaDecodeTests`): decodes each HEIC/HEIF, AVIF or
// movie file it is given the way serving does (images through
// `MediaIngest.decodeImageData`, movies through the isolated helper's proxy
// movie, read with AVAssetReader and AVAssetImageGenerator), then prints the
// XPC services launchd started for this process (`launchctl print pid/<own
// pid>`), one per line after `services:`. It reads only its own pid domain.
// Exit 2 when a file does not decode or launchd's answer is unreadable.
//
// `--sandbox-status <variant>` instead enters a sandbox and writes each step
// to standard error as it happens (unbuffered, so a process killed partway
// still shows how far it got), then `<name> <true|false>` for each denial
// the helper checks. `helper` is the helper's own `MediaDecoderProcess.confine`;
// `pure-computation`, `deny-default` and `allow-default` enter that named
// profile or a one-rule profile through `sandbox_init` directly.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--sandbox-status" {
    func say(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
    typealias SandboxInit = @convention(c) (
        UnsafePointer<CChar>, UInt64, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    ) -> Int32
    func enter(_ profile: UnsafePointer<CChar>?, flags: UInt64) -> Bool {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let profile, let symbol = dlsym(defaultHandle, "sandbox_init") else { return false }
        var error: UnsafeMutablePointer<CChar>?
        let result = unsafeBitCast(symbol, to: SandboxInit.self)(profile, flags, &error)
        say("sandbox_init \(result)\(error.map { " " + String(cString: $0) } ?? "")")
        return result == 0
    }
    let variant = CommandLine.arguments[2]
    say("entering \(variant)")
    let status: SandboxStatus?
    switch variant {
    case "helper":
        status = MediaDecoderProcess.confine()
    case "pure-computation":
        let name = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "kSBXProfilePureComputation")
        status = enter(name?.assumingMemoryBound(to: CChar.self), flags: 1) ? MediaDecoderProcess.sandboxStatus() : nil
    case "deny-default":
        status = enter("(version 1)(deny default)", flags: 0) ? MediaDecoderProcess.sandboxStatus() : nil
    case "allow-default":
        status = enter("(version 1)(allow default)", flags: 0) ? MediaDecoderProcess.sandboxStatus() : nil
    default:
        fail("unknown sandbox variant \(variant)")
    }
    say("entered \(status != nil)")
    if let status {
        say("sandboxed \(status.sandboxed)")
        say("fileReadDenied \(status.fileReadDenied)")
        say("fileWriteDenied \(status.fileWriteDenied)")
        say("networkDenied \(status.networkDenied)")
        say("processExecDenied \(status.processExecDenied)")
        say("decoderServiceDenied \(status.decoderServiceDenied)")
    }
    say("exiting")
    exit(0)
}

func decodeImage(_ data: Data, path: String) {
    guard let decoded = try? MediaIngest.decodeImageData(data), case .ciImage(let image) = decoded.source else {
        fail("\(path) does not decode")
    }
    var pixel = [UInt8](repeating: 0, count: 4)
    CIContext(options: [.useSoftwareRenderer: true]).render(
        image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8,
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
}

func decodeMovie(_ data: Data, path: String) async {
    do {
        guard let proxy = try await IsolatedVideoProxy.make(data) else { fail("\(path) is not a helper codec") }
        let asset = try InMemoryVideoAsset(proxy: proxy)
        let frames = try await asset.withAsset { movie -> Int in
            guard let track = try await movie.loadTracks(withMediaType: .video).first else { return 0 }
            let reader = try AVAssetReader(asset: movie)
            let output = AVAssetReaderTrackOutput(
                track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(output)
            guard reader.startReading() else { return 0 }
            var count = 0
            while let sample = output.copyNextSampleBuffer() {
                if CMSampleBufferGetImageBuffer(sample) != nil { count += 1 }
            }
            let generator = AVAssetImageGenerator(asset: movie)
            generator.appliesPreferredTrackTransform = true
            _ = try await generator.image(at: .zero)
            return reader.status == .completed ? count : 0
        }
        guard frames == proxy.frameCount else { fail("\(path) read \(frames) of \(proxy.frameCount) frames") }
    } catch {
        fail("\(path) does not decode: \(error)")
    }
}

for path in CommandLine.arguments.dropFirst() {
    guard let data = FileManager.default.contents(atPath: path) else { fail("\(path) is unreadable") }
    switch URL(fileURLWithPath: path).pathExtension {
    case "mp4", "mov": await decodeMovie(data, path: path)
    default: decodeImage(data, path: path)
    }
}

let launchctl = Process()
launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
launchctl.arguments = ["print", "pid/\(getpid())"]
let output = Pipe()
launchctl.standardOutput = output
launchctl.standardError = FileHandle.nullDevice
do { try launchctl.run() } catch { fail("launchctl did not run") }
let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
launchctl.waitUntilExit()
guard launchctl.terminationStatus == 0 else { fail("launchctl print failed") }

// The block reads `services = {`, one `<pid> <status> <label>` line per
// service, then `}`.
let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "services = {" }),
      let end = lines[start...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "}" })
else { fail("launchctl printed no services block") }
print("services:")
for line in lines[(start + 1)..<end] {
    if let label = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).last { print(label) }
}
