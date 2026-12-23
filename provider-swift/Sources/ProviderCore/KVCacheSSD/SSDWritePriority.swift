// Copyright © 2026 Eigen Labs.

import Foundation

/// How sure a checkpoint is to be read again, which decides who may spend a
/// scarce write budget (`SSDPrefixCachePolicy.writeOrder`). Each class writes
/// only while the bucket is fuller than its level, so the first class always
/// finds what it needs and the others share what it leaves. With enough budget
/// the bucket stays full and everything is written.
///
/// Live, December 22, 35,316 Gemma files after 30 minutes: 14% had been read
/// again; of those, 78% within 5 minutes of the write.
enum SSDWritePriority: Sendable, Equatable {
    /// This Mac has seen exactly this prefix before, or it is a conversation.
    case proven
    /// Other prompts of the fleet share this prefix, or nothing is known.
    case likely
    /// The unique end of a prompt.
    case unproven

    var minimumFill: Double {
        switch self {
        case .proven: 0
        case .likely: 1.0 / 3
        case .unproven: 2.0 / 3
        }
    }
}
