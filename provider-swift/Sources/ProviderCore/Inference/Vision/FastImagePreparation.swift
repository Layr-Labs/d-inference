// Copyright © 2026 Eigen Labs.

import Foundation
import Metal

/// The default of the switches that move an image's GPU work: on for the GPU
/// they were measured on, an M5 Ultra, and off for every other one. The switch
/// itself decides anywhere: `1` is on, `0` is off. Deciding the default in code,
/// not by setting the variable, keeps a Mac's saved prompts.
enum ImagePreparationDefault {
    static let measuredGPU = "applegpu_g17d"
    /// Whether they are on there by default. The one value to change to have
    /// them off on every GPU; `1` still turns each of them on.
    static let onWhereMeasured = true

    static let gpu = MTLCreateSystemDefaultDevice()?.architecture.name

    static func isOn(
        _ value: String?, gpu: String? = Self.gpu, onWhereMeasured: Bool = Self.onWhereMeasured
    ) -> Bool {
        switch value {
        case "0": false
        case "1": true
        default: onWhereMeasured && gpu == measuredGPU
        }
    }
}

/// Decodes a base64 payload without whitespace from its bytes instead of
/// character by character (`MediaIngest.dataFromDataURI`). Same bytes, same cap
/// and errors; no GPU work.
enum FastBase64Media {
    /// On unless exactly `0`.
    static let environmentKey = "DARKBLOOM_FAST_BASE64_MEDIA"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[environmentKey] != "0"
    }

    static let enabledInProcess = isEnabled()
}

/// `Qwen4Exp` prepares an image or video request's media on a GPU stream of its
/// own, as Qwen 3.5-family wrappers do
/// (`EngineV2VisionPrefill.preparesOnOwnStream`).
enum FastImagePreparation {
    /// `1` turns it on, `0` off; unset, `ImagePreparationDefault` decides.
    static let environmentKey = "DARKBLOOM_FAST_IMAGE_PREPARATION"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        gpu: String? = ImagePreparationDefault.gpu
    ) -> Bool {
        ImagePreparationDefault.isOn(environment[environmentKey], gpu: gpu)
    }
}

/// Of Qwen4 requests with images that arrive together, the next one is prepared
/// once the prompt before it has been read. Preparing it meanwhile takes GPU
/// time from that prompt's first token and from the requests that write.
enum ImagePromptsInTurn {
    /// `1` turns it on, `0` off; unset, `ImagePreparationDefault` decides.
    static let environmentKey = "DARKBLOOM_IMAGE_PROMPTS_IN_TURN"
    /// Three prompt chunks. A longer prompt gives up its turn once prepared, so
    /// a short one behind it can be read beside it.
    static let longestPrompt = 6_144
    /// How long a request waits for its turn at most.
    static let longestWait = Duration.seconds(1)

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        gpu: String? = ImagePreparationDefault.gpu
    ) -> Bool {
        ImagePreparationDefault.isOn(environment[environmentKey], gpu: gpu)
    }
}

/// Hands out the turns of `ImagePromptsInTurn` in the order asked for.
final class ImagePromptTurns: @unchecked Sendable {
    static let process = ImagePromptTurns()
    private let lock = NSLock()
    private var last = 0
    private var queue: [Int] = []
    private var current: (number: Int, requestID: String?)?

    /// Ends at the request's first token (`sawFirstToken`), or when nothing
    /// holds the turn any more: the preparation failed or the request is over.
    final class Turn: Sendable {
        private let turns: ImagePromptTurns
        private let number: Int

        fileprivate init(_ turns: ImagePromptTurns, _ number: Int) {
            self.turns = turns
            self.number = number
        }

        func belongs(to requestID: String) {
            turns.lock.withLock {
                if turns.current?.number == number { turns.current?.requestID = requestID }
            }
        }

        deinit {
            turns.lock.withLock { if turns.current?.number == number { turns.current = nil } }
        }
    }

    /// Waits for the turns before this one, at most `limit`. Throws only when
    /// the request is cancelled.
    func next(waitingAtMost limit: Duration = ImagePromptsInTurn.longestWait) async throws -> Turn {
        let number = lock.withLock {
            last += 1
            queue.append(last)
            return last
        }
        let deadline = ContinuousClock.now + limit
        do {
            while !take(number, waited: ContinuousClock.now >= deadline) {
                try await Task.sleep(for: .milliseconds(2))
            }
        } catch {
            lock.withLock { queue.removeAll { $0 == number } }
            throw error
        }
        return Turn(self, number)
    }

    func sawFirstToken(of requestID: String) {
        lock.withLock { if current?.requestID == requestID { current = nil } }
    }

    private func take(_ number: Int, waited: Bool) -> Bool {
        lock.withLock {
            guard waited || (current == nil && queue.first == number) else { return false }
            queue.removeAll { $0 == number }
            current = (number, nil)
            return true
        }
    }
}

/// Gemma 4 evaluates a request's images one after another instead of in one
/// run, so a running request's next step can go in between two images instead
/// of waiting for all of them. The features are the same.
enum GemmaImageByImage {
    /// `1` turns it on, `0` evaluates every image in one run; unset,
    /// `ImagePreparationDefault` decides.
    static let environmentKey = "DARKBLOOM_GEMMA_IMAGE_BY_IMAGE"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        gpu: String? = ImagePreparationDefault.gpu
    ) -> Bool {
        ImagePreparationDefault.isOn(environment[environmentKey], gpu: gpu)
    }

    static let enabledInProcess = isEnabled()
}
