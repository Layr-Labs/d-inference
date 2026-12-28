// Copyright © 2026 Eigen Labs.

import Foundation
import Hub
import yyjson

/// `DARKBLOOM_FAST_TOKENIZER_JSON=1` (the default on an M5 Ultra only): the captured `tokenizer.json` goes from yyjson straight into
/// swift-transformers' `Config`, the same value as `Config(CapturedTokenizerJSON.object(_:))`. yyjson keeps U+FEFF, so
/// nothing has to stand in for it, and no Foundation dictionary is built and converted.
///
/// It takes ordinary files only and copies none of the other reader's rules for the rest: those go to
/// `CapturedTokenizerJSON` whole, which decides as it always did.
enum FastTokenizerJSON {
    static let environmentKey = "DARKBLOOM_FAST_TOKENIZER_JSON"
    static let enabledInProcess = ProcessInfo.processInfo.environment[environmentKey] == "1"
    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?
    static var enabled: Bool { override ?? enabledInProcess }

    /// Why a file goes to `CapturedTokenizerJSON`.
    enum HandOver: Error, Equatable {
        /// yyjson, without any option, doesn't read it.
        case unread(code: UInt32)
        case rootIsNoObject
        /// A number with a point or an exponent, or one beyond `Int`.
        case number
        case repeatedName
        case tooDeep
        /// No room for yyjson's working memory.
        case memory
    }

    /// Objects and arrays within each other. The served files have 5.
    static let deepest = 64

    /// macOS keeps it with yyjson's mapping (`VM_MEMORY_APPLICATION_SPECIFIC_1`): `vmmap` and the tests find it by that.
    static let mappingTag: UInt32 = 240

    /// The file as the `Config` the other reader gives, or nil, without reading `data`, when this is off, and nil after
    /// `handedOver` when the file isn't an ordinary one. yyjson's memory is given back either way.
    static func config(_ data: @autoclosure () throws -> Data, handedOver: (HandOver) -> Void = report) throws -> Config? {
        guard enabled else { return nil }
        let data = try data()
        do {
            return try data.withUnsafeBytes { try config($0) }
        } catch let reason as HandOver {
            handedOver(reason)
            return nil
        }
    }

    private static func config(_ bytes: UnsafeRawBufferPointer) throws -> Config {
        guard let base = bytes.baseAddress else { throw HandOver.unread(code: 0) }
        // A mapping of yyjson's own, only touched as far as it's used and unmapped before this returns: blocks of this
        // size that are only freed stay charged to the process.
        let size = yyjson_read_max_memory_usage(bytes.count, 0)
        guard let memory = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, Int32(bitPattern: mappingTag << 24), 0),
            memory != MAP_FAILED
        else { throw HandOver.memory }
        defer { munmap(memory, size) }
        var allocator = yyjson_alc()
        guard yyjson_alc_pool_init(&allocator, memory, size) else { throw HandOver.memory }
        var error = yyjson_read_err()
        // The parameter isn't const for YYJSON_READ_INSITU's sake; without that option the bytes are only read.
        let document = yyjson_read_opts(
            UnsafeMutableRawPointer(mutating: base).assumingMemoryBound(to: CChar.self), bytes.count, 0, &allocator, &error)
        guard let document else { throw HandOver.unread(code: error.code) }
        defer { yyjson_doc_free(document) }
        guard let root = yyjson_doc_get_root(document), yyjson_is_obj(root) else { throw HandOver.rootIsNoObject }
        return try value(root, depth: 1)
    }

    private static func value(_ node: UnsafeMutablePointer<yyjson_val>, depth: Int) throws -> Config {
        if yyjson_is_str(node) { return Config(text(node)) }
        if yyjson_is_uint(node), let number = Int(exactly: yyjson_get_uint(node)) { return Config(number) }
        if yyjson_is_sint(node) { return Config(Int(yyjson_get_sint(node))) }
        if yyjson_is_num(node) { throw HandOver.number }
        // The other reader's `true` and `false` arrive as an `NSNumber`, which `Config` takes for an integer.
        if yyjson_is_bool(node) { return Config(yyjson_get_bool(node) ? 1 as Int : 0) }
        if yyjson_is_null(node) { return null }
        guard depth <= deepest else { throw HandOver.tooDeep }
        if yyjson_is_arr(node) {
            var entries = [Config]()
            entries.reserveCapacity(yyjson_arr_size(node))
            var iterator = yyjson_arr_iter()
            yyjson_arr_iter_init(node, &iterator)
            while let entry = yyjson_arr_iter_next(&iterator) { entries.append(try value(entry, depth: depth + 1)) }
            return Config(entries)
        }
        var entries = [BinaryDistinctString: Config](minimumCapacity: yyjson_obj_size(node))
        var iterator = yyjson_obj_iter()
        yyjson_obj_iter_init(node, &iterator)
        while let name = yyjson_obj_iter_next(&iterator), let entry = yyjson_obj_iter_get_val(name) {
            let earlier = entries.updateValue(try value(entry, depth: depth + 1), forKey: text(name))
            guard earlier == nil else { throw HandOver.repeatedName }
        }
        return Config(entries)
    }

    /// By its length, not up to a NUL. Names stay apart by UTF-16 unit, where `String` would take composed and
    /// decomposed spellings for one.
    private static func text(_ node: UnsafeMutablePointer<yyjson_val>) -> BinaryDistinctString {
        BinaryDistinctString(
            String(decoding: UnsafeRawBufferPointer(start: yyjson_get_str(node), count: yyjson_get_len(node)), as: UTF8.self))
    }

    /// `Config`'s own initializer for null isn't public.
    private static let null = Config(["null": NSNull()] as [NSString: Any]).dictionary(or: [:])["null"] ?? Config([Config]())

    static func report(_ reason: HandOver) {
        let line = "[tokenizer] tokenizer.json goes to the ordinary reader: \(reason)\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
}
