// Copyright © 2026 Eigen Labs.
import Foundation
import ImageIO

// Test-only (`InProcessImageDecodeTests`): decodes each image file it is given
// as `MediaIngest.decodeImageData` does (index 0, cached, every sample
// realized), then prints the XPC services launchd started for this process
// (`launchctl print pid/<own pid>`), one per line after `services:`. It reads
// only its own pid domain. Exit 2 when a file does not decode or launchd's
// answer is unreadable.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

for path in CommandLine.arguments.dropFirst() {
    guard let data = FileManager.default.contents(atPath: path),
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: true] as CFDictionary),
          let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: true] as CFDictionary),
          let samples = image.dataProvider?.data, CFDataGetLength(samples) > 0
    else { fail("\(path) does not decode") }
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
