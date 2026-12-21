import Foundation

// The standalone fixtures have no published assistant artifacts. Never look
// up a model in the machine's real store during a fixture run.
enum SpecDecStore {
    static func publishedDirectory(aggregateSHA256: String) -> URL? { nil }
}
