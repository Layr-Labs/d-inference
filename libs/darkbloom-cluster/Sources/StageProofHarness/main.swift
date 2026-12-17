import DarkbloomClusterStageServingProof
import Foundation

let result = StageProofCommand.run(arguments: Array(CommandLine.arguments.dropFirst()))
if !result.stdout.isEmpty {
    FileHandle.standardOutput.write(result.stdout)
}
if !result.stderr.isEmpty {
    FileHandle.standardError.write(Data(result.stderr.utf8))
}
exit(result.exitCode)
