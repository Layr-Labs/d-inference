// Copyright © 2026 Eigen Labs.

import CoreFoundation
import Crypto
import Foundation
import Jinja

/// Errors raised when the native Gemma 4 renderer meets a shape it does not
/// recognise with certainty. The bridge treats any thrown error as a reason to
/// fall back to the served template route (`LocalTokenizerBridge`).
enum Gemma4NativeChatEncoderError: Error, Equatable, CustomStringConvertible {
    case unsupported(String)

    var description: String {
        switch self {
        case .unsupported(let message): return "Gemma4 native chat encoder: \(message)"
        }
    }
}

/// The native, zero-Jinja renderer for the served Gemma 4 chat templates. It
/// reproduces the byte-for-byte output of each template compiled from
/// `normalizeSwiftJinjaTemplate(renderingToolArgumentNulls(raw))` with
/// swift-jinja's `lstripBlocks` and `trimBlocks` options, using only Swift
/// value types and string appends.
enum Gemma4NativeChatEncoder {
    /// The served Gemma 4 chat template revisions this renderer ports; each
    /// raw value is the SHA-256 of the raw `chat_template.jinja`.
    enum ServedTemplate: String, Sendable, Equatable, CaseIterable {
        /// The qat template (sha256 `94899c0f...`, pinned as
        /// `Gemma4ToolConstraintContract.pinnedTemplateSHA256`).
        case qat = "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413"
        /// The non-qat template served by the 26B / 8-bit snapshots.
        case nonQAT = "85a08664d16d8f3be4416c92427b3ac10df1024ac566cc0b4bc3bab409393f98"
    }

    static let supportedTemplateSHA256s: Set<String> = Set(ServedTemplate.allCases.map(\.rawValue))

    /// The SHA-256 of the raw served `chat_template.jinja` this renderer ports.
    static let templateSHA256 = ServedTemplate.qat.rawValue

    /// The served template revision whose raw UTF-8 source hashes to a
    /// supported `ServedTemplate`, or nil.
    static func template(for source: String) -> ServedTemplate? {
        let digest = SHA256.hash(data: Data(source.utf8))
        return ServedTemplate(rawValue: digest.map { String(format: "%02x", $0) }.joined())
    }

    static func supportsTemplate(_ template: String) -> Bool {
        Gemma4NativeChatEncoder.template(for: template) != nil
    }

    /// The maximum schema depth the template's recursive macros can reach.
    /// Requests are capped by `JSONNestingLimit`; deeper input declines.
    static let maximumDepth = 64

    /// Renders the prompt text for the served Gemma 4 template.
    ///
    /// - Parameters:
    ///   - messages: OpenAI-shaped message dictionaries, already normalized
    ///     by the production request pipeline.
    ///   - tools: Tool spec dictionaries (already normalized), or nil.
    ///   - additionalContext: Template context controls (`enable_thinking`,
    ///     `add_generation_prompt`, ...), or nil.
    ///   - bosToken: The tokenizer-config `bos_token` string injected into the
    ///     template context; nil renders as undefined (empty).
    ///   - template: The served template revision to render with.
    static func render(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?,
        bosToken: String? = nil,
        template: ServedTemplate = .qat
    ) throws -> String {
        var context: [String: GValue] = [:]
        if let additionalContext {
            context.reserveCapacity(additionalContext.count)
            for (key, value) in additionalContext {
                context[key] = try GValue(any: value)
            }
        }
        let effectiveMessages: GValue
        if let override = context["messages"] {
            guard override.isArray else {
                throw Gemma4NativeChatEncoderError.unsupported("messages is not an array")
            }
            effectiveMessages = override
        } else {
            effectiveMessages = try GValue(any: messages)
        }
        let toolsValue: GValue
        if let override = context["tools"] {
            toolsValue = override
        } else if let tools {
            toolsValue = try GValue(any: tools)
        } else {
            toolsValue = .undefined
        }
        let effectiveBos: GValue
        if let bosToken {
            effectiveBos = .string(bosToken)
        } else if let fromContext = context["bos_token"] {
            effectiveBos = fromContext
        } else {
            effectiveBos = .undefined
        }
        var renderer = Renderer(
            messages: effectiveMessages,
            tools: toolsValue,
            enableThinking: context["enable_thinking"] ?? .undefined,
            addGenerationPrompt: context["add_generation_prompt"] ?? .boolean(true),
            bosToken: effectiveBos,
            template: template)
        try renderer.render()
        return renderer.output
    }
}

/// The flag and bridge-facing facade over `Gemma4NativeChatEncoder`.
enum Gemma4NativeChatEncoding {
    static let environmentKey = PromptContractIdentity.gemma4NativeEncoderEnvironmentKey
    /// Sampling interval for shadow comparisons and native verification; `0`
    /// disables sampled checks (the load-time self-check still runs for
    /// `shadow`/`on`).
    static let verifyEnvironmentKey = "DARKBLOOM_GEMMA4_NATIVE_ENCODER_VERIFY"
    static let defaultVerificationInterval = 256
    static let verifiedFirstPrompts = 4

    /// Read once at process start, like `Qwen4NativeChatEncoding`.
    static let modeInProcess = mode(environment: ProcessInfo.processInfo.environment)

    static func mode(
        environment: [String: String]
    ) -> PromptContractIdentity.Gemma4NativeEncoderMode {
        PromptContractIdentity.gemma4NativeEncoderMode(environment: environment)
    }

    /// Whether prompts are served by the native encoder (`on`; `shadow` serves
    /// swift-jinja and compares native off-path).
    static let enabledInProcess = modeInProcess == .on

    static func enabled(environment: [String: String]) -> Bool {
        mode(environment: environment) == .on
    }

    static func verificationInterval(environment: [String: String]) -> Int {
        guard let raw = environment[verifyEnvironmentKey],
            let value = Int(raw.trimmingCharacters(in: .whitespaces)), value >= 0
        else { return defaultVerificationInterval }
        return value
    }

    /// The model types whose served template is this renderer's pinned artifact.
    static let modelTypes: Set<String> = PromptContractIdentity.gemma4NativeEncoderModelTypes

    static func applies(modelType: String?, enabled: Bool = enabledInProcess) -> Bool {
        guard enabled, let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return modelTypes.contains(type)
    }

    /// The token ids for a prompt if the native renderer recognizes it, or nil
    /// to fall back to the template route. With `enabled == false` this returns
    /// nil before touching the renderer.
    static func tokens(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?, modelType: String?, template: String,
        bosToken: String?, enabled: Bool = enabledInProcess, encode: (String) -> [Int]
    ) -> [Int]? {
        guard enabled, applies(modelType: modelType, enabled: true),
            let variant = Gemma4NativeChatEncoder.template(for: template)
        else { return nil }
        guard let rendered = try? Gemma4NativeChatEncoder.render(
            messages: messages, tools: tools, additionalContext: additionalContext, bosToken: bosToken,
            template: variant)
        else { return nil }
        return encode(rendered)
    }

    /// Convenience for the benchmark/tests: the served template render with a
    /// default `<bos>` token unless the context overrides `bos_token`.
    static func render(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?,
        template: Gemma4NativeChatEncoder.ServedTemplate = .qat
    ) throws -> String {
        var bos = "<bos>"
        if let value = additionalContext?["bos_token"] {
            if let string = value as? String {
                bos = string
            } else if let jinja = value as? Value, case .string(let string) = jinja {
                bos = string
            }
        }
        return try Gemma4NativeChatEncoder.render(
            messages: messages, tools: tools, additionalContext: additionalContext, bosToken: bos,
            template: template)
    }
}

// MARK: - Value model

/// A minimal mirror of the value shapes swift-jinja's template sees.
private enum GValue: Equatable {
    case undefined
    case null
    case boolean(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([GValue])
    case object([(String, GValue)])

    static func == (lhs: GValue, rhs: GValue) -> Bool {
        switch (lhs, rhs) {
        case (.undefined, .undefined), (.null, .null): return true
        case let (.boolean(a), .boolean(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        case let (.double(a), .double(b)): return a == b
        case let (.string(a), .string(b)): return a == b
        case let (.array(a), .array(b)): return a == b
        case let (.object(a), .object(b)):
            guard a.count == b.count else { return false }
            for index in a.indices where a[index].0 != b[index].0 || a[index].1 != b[index].1 {
                return false
            }
            return true
        default: return false
        }
    }

    init(any value: Any?) throws {
        guard let value else {
            self = .null
            return
        }
        if let jinja = value as? Value {
            switch jinja {
            case .null: self = .null
            case .undefined: self = .undefined
            case .boolean(let flag): self = .boolean(flag)
            case .int(let number): self = .int(number)
            case .double(let number): self = .double(number)
            case .string(let text): self = .string(text)
            case .array(let items): self = .array(try items.map { try GValue(jinjaValue: $0) })
            case .object(let members):
                self = .object(try members.map { ($0.key, try GValue(jinjaValue: $0.value)) })
            case .function, .macro:
                throw Gemma4NativeChatEncoderError.unsupported("callable value")
            }
            return
        }
        // Same cast order as pinned swift-jinja's `Value(any:)`: String,
        // Int, Double, Float, Bool. NSNumber numbers from JSON bridge to Int
        // first (0/1/1.0 -> .int, 0.5 -> .double); Swift Bool stays boolean
        // because it does not bridge to Int. Testing `as? Bool` before Int
        // turned production NSNumber 0/1 tool arguments into true/false.
        if let text = value as? String {
            self = .string(text)
            return
        }
        if let number = value as? Int {
            self = .int(number)
            return
        }
        if let number = value as? Double {
            self = .double(number)
            return
        }
        if let number = value as? Float {
            self = .double(Double(number))
            return
        }
        if let flag = value as? Bool {
            self = .boolean(flag)
            return
        }
        if let dictionary = value as? [String: any Sendable] {
            self = .object(try Self.sortedObject(dictionary))
            return
        }
        if let dictionary = value as? [String: Any?] {
            var pairs: [(String, GValue)] = []
            for key in dictionary.keys.sorted() {
                if let entry = dictionary[key] {
                    pairs.append((key, try GValue(any: entry)))
                } else {
                    pairs.append((key, .null))
                }
            }
            self = .object(pairs)
            return
        }
        if let dictionary = value as? NSDictionary {
            var pairs: [(String, GValue)] = []
            let keys = (dictionary.allKeys.compactMap { $0 as? String }).sorted()
            guard keys.count == dictionary.count else {
                throw Gemma4NativeChatEncoderError.unsupported("non-string dictionary key")
            }
            for key in keys {
                pairs.append((key, try GValue(any: dictionary[key])))
            }
            self = .object(pairs)
            return
        }
        if let array = value as? [any Sendable] {
            self = .array(try array.map { try GValue(any: $0) })
            return
        }
        if let array = value as? [Any?] {
            self = .array(try array.map { try GValue(any: $0) })
            return
        }
        if let array = value as? NSArray {
            self = .array(try array.map { try GValue(any: $0) })
            return
        }
        throw Gemma4NativeChatEncoderError.unsupported("unsupported value type \(type(of: value))")
    }

    init(jinjaValue value: Value) throws {
        switch value {
        case .null: self = .null
        case .undefined: self = .undefined
        case .boolean(let flag): self = .boolean(flag)
        case .int(let number): self = .int(number)
        case .double(let number): self = .double(number)
        case .string(let text): self = .string(text)
        case .array(let items): self = .array(try items.map { try GValue(jinjaValue: $0) })
        case .object(let members):
            self = .object(try members.map { ($0.key, try GValue(jinjaValue: $0.value)) })
        case .function, .macro:
            throw Gemma4NativeChatEncoderError.unsupported("callable value")
        }
    }

    private static func sortedObject(_ dictionary: [String: any Sendable]) throws -> [(String, GValue)] {
        var pairs: [(String, GValue)] = []
        pairs.reserveCapacity(dictionary.count)
        for key in dictionary.keys.sorted() {
            pairs.append((key, try GValue(any: dictionary[key])))
        }
        return pairs
    }

    // MARK: Properties

    var isString: Bool {
        if case .string = self { return true }
        return false
    }

    var isBoolean: Bool {
        if case .boolean = self { return true }
        return false
    }

    var isNumber: Bool {
        switch self {
        case .int, .double: return true
        default: return false
        }
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    var isObject: Bool {
        if case .object = self { return true }
        return false
    }

    var isArray: Bool {
        if case .array = self { return true }
        return false
    }

    var isSequence: Bool {
        switch self {
        case .array, .string: return true
        default: return false
        }
    }

    var isTruthy: Bool {
        switch self {
        case .undefined, .null: return false
        case .boolean(let flag): return flag
        case .int(let number): return number != 0
        case .double(let number): return number != 0
        case .string(let text): return !text.isEmpty
        case .array(let items): return !items.isEmpty
        case .object(let pairs): return !pairs.isEmpty
        }
    }

    var stringValue: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    var arrayValue: [GValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    var objectPairs: [(String, GValue)]? {
        if case .object(let pairs) = self { return pairs }
        return nil
    }

    /// `Value.description` in swift-jinja.
    var description: String {
        switch self {
        case .undefined, .null: return ""
        case .boolean(let flag): return flag ? "true" : "false"
        case .int(let number): return String(number)
        case .double(let number): return String(number)
        case .string(let text): return text
        case .array(let items):
            return "[" + items.map { item in
                if case .string(let text) = item { return "'\(text)'" }
                return item.description
            }.joined(separator: ", ") + "]"
        case .object(let pairs):
            return "{" + pairs.map { "\($0.0): \($0.1.description)" }.joined(separator: ", ") + "}"
        }
    }

    /// Object key lookup for `value['key']`: undefined when absent or not an object.
    func subscriptKey(_ key: String) -> GValue {
        guard case .object(let pairs) = self else { return .undefined }
        for pair in pairs where pair.0 == key { return pair.1 }
        return .undefined
    }

    /// Object `.get(key)` (default null in swift-jinja): null when absent.
    func getKey(_ key: String) -> GValue {
        guard case .object(let pairs) = self else { return .null }
        for pair in pairs where pair.0 == key { return pair.1 }
        return .null
    }

    func containsKey(_ key: String) -> Bool {
        guard case .object(let pairs) = self else { return false }
        return pairs.contains { $0.0 == key }
    }

    /// Array/string subscript for template indexing.
    func subscriptIndex(_ index: Int) -> GValue {
        switch self {
        case .array(let items):
            guard index >= 0, index < items.count else { return .undefined }
            return items[index]
        case .string(let text):
            guard index >= 0 else { return .undefined }
            let characters = Array(text)
            guard index < characters.count else { return .undefined }
            return .string(String(characters[index]))
        default:
            return .undefined
        }
    }

    func isEquivalent(to other: GValue) -> Bool {
        switch (self, other) {
        case (.undefined, .undefined), (.null, .null): return true
        case let (.boolean(a), .boolean(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        case let (.double(a), .double(b)): return a == b
        case let (.int(a), .double(b)): return Double(a) == b
        case let (.double(a), .int(b)): return a == Double(b)
        case let (.string(a), .string(b)): return a == b
        case let (.array(a), .array(b)): return a == b
        case let (.object(a), .object(b)):
            guard a.count == b.count else { return false }
            for index in a.indices where a[index].0 != b[index].0 || a[index].1 != b[index].1 {
                return false
            }
            return true
        default: return false
        }
    }

    func equalsString(_ text: String) -> Bool {
        if case .string(let value) = self { return value == text }
        return false
    }

    func isContainedIn(_ collection: GValue) -> Bool {
        switch collection {
        case .undefined, .null: return false
        case .array(let items): return items.contains { $0.isEquivalent(to: self) }
        case .string(let text):
            guard case .string(let substring) = self else { return false }
            if substring.isEmpty { return true }
            return text.contains(substring)
        case .object(let pairs):
            guard case .string(let key) = self else { return false }
            return pairs.contains { $0.0 == key }
        default: return false
        }
    }

    /// Jinja `dictsort` (default case-insensitive key ordering).
    func dictsorted() -> [(String, GValue)] {
        guard case .object(let pairs) = self else { return [] }
        return pairs.sorted { a, b in
            a.0.localizedCaseInsensitiveCompare(b.0) == .orderedAscending
        }
    }
}

// MARK: - Renderer

private struct Renderer {
    let messages: GValue
    let tools: GValue
    let enableThinking: GValue
    let addGenerationPrompt: GValue
    let bosToken: GValue
    let template: Gemma4NativeChatEncoder.ServedTemplate
    var output = ""

    private enum MessageType: Equatable {
        case none
        case think
        case tool
        case toolCall
        case toolResponse
        case image
        case audio
        case video
    }

    init(
        messages: GValue, tools: GValue, enableThinking: GValue,
        addGenerationPrompt: GValue, bosToken: GValue,
        template: Gemma4NativeChatEncoder.ServedTemplate = .qat
    ) {
        self.messages = messages
        self.tools = tools
        self.enableThinking = enableThinking
        self.addGenerationPrompt = addGenerationPrompt
        self.bosToken = bosToken
        self.template = template
    }

    mutating func render() throws {
        output.reserveCapacity(512)
        let messageList = messages.arrayValue ?? []
        let thinkingTruthy = enableThinking != .undefined && enableThinking.isTruthy
        let first = messageList.first ?? .undefined
        let firstRole = first.subscriptKey("role")
        let firstIsSystem =
            firstRole.equalsString("system") || firstRole.equalsString("developer")

        // 1. BOS.
        append(bosToken.description)

        // 2. System / tool definitions block.
        var loopMessages = messageList
        var previous: MessageType = .none
        if thinkingTruthy || tools.isTruthy || firstIsSystem {
            append("<|turn>system\n")
            if thinkingTruthy {
                append("<|think|>\n")
                previous = .think
            }
            if firstIsSystem {
                let content = first.subscriptKey("content")
                switch template {
                case .qat:
                    if content.isString {
                        append(trim(content))
                    } else if content.isSequence, let items = content.arrayValue {
                        for item in items {
                            append(trim(item.subscriptKey("text")))
                            append(" ")
                        }
                    }
                case .nonQAT:
                    append(trim(content))
                }
                if !loopMessages.isEmpty {
                    loopMessages.removeFirst()
                }
            }
            if tools.isTruthy {
                guard let toolList = tools.arrayValue else {
                    throw Gemma4NativeChatEncoderError.unsupported("tools is not an array")
                }
                for tool in toolList {
                    append("<|tool>")
                    append(try functionDeclaration(tool).trimmingCharacters(in: .whitespacesAndNewlines))
                    append("<tool|>")
                }
                previous = .tool
            }
            append("<turn|>\n")
        }

        // 3. Last user message index.
        var lastUserIndex = -1
        for (index, message) in loopMessages.enumerated() {
            if message.subscriptKey("role").equalsString("user") {
                lastUserIndex = index
            }
        }

        // 4. Message loop.
        for (index, message) in loopMessages.enumerated() {
            guard message.isObject else {
                throw Gemma4NativeChatEncoderError.unsupported("message is not an object")
            }
            let messageRole = message.subscriptKey("role")
            if messageRole.equalsString("tool") { continue }
            previous = .none
            let role: GValue =
                messageRole.equalsString("assistant") ? .string("model") : messageRole
            let roleIsModel = role.equalsString("model")

            // Continuation detection.
            var previousNonToolRole: GValue = .null
            if index > 0 {
                var j = index - 1
                while j >= 0 {
                    let candidateRole = loopMessages[j].subscriptKey("role")
                    if !candidateRole.equalsString("tool") {
                        previousNonToolRole = candidateRole
                        break
                    }
                    j -= 1
                }
            }
            let continueSameModelTurn =
                roleIsModel && previousNonToolRole.equalsString("assistant")
            if !continueSameModelTurn {
                append("<|turn>")
                append(role.description)
                append("\n")
            }

            // Reasoning / reasoning_content channel.
            let reasoning = message.getKey("reasoning")
            let thinkingText = reasoning.isTruthy ? reasoning : message.getKey("reasoning_content")
            let toolCalls = message.getKey("tool_calls")
            if thinkingText.isTruthy && index > lastUserIndex && toolCalls.isTruthy {
                append("<|channel>thought\n")
                append(thinkingText.description)
                append("\n<channel|>")
            }

            // Tool calls.
            if message.subscriptKey("tool_calls").isTruthy {
                guard let calls = message.subscriptKey("tool_calls").arrayValue else {
                    throw Gemma4NativeChatEncoderError.unsupported("tool_calls is not an array")
                }
                for call in calls {
                    let function = call.subscriptKey("function")
                    append("<|tool_call>call:")
                    append(function.subscriptKey("name").description)
                    append("{")
                    let arguments = function.subscriptKey("arguments")
                    if arguments.isObject {
                        var firstArgument = true
                        for (key, value) in arguments.dictsorted() {
                            if !firstArgument { append(",") }
                            firstArgument = false
                            append(key)
                            append(":")
                            try appendFormatArgument(value, escapeKeys: false, depth: 0)
                        }
                    } else if arguments.isString {
                        append(arguments.description)
                    }
                    append("}<tool_call|>")
                }
                previous = .toolCall
            }

            // Tool responses.
            var toolResponseEmitted = false
            if message.getKey("tool_responses").isTruthy {
                guard let responses = message.subscriptKey("tool_responses").arrayValue else {
                    throw Gemma4NativeChatEncoderError.unsupported("tool_responses is not an array")
                }
                for response in responses {
                    let rawName = response.subscriptKey("name")
                    let name: GValue = rawName == .undefined ? .string("unknown") : rawName
                    try appendToolResponseBlock(
                        toolName: name, response: response.subscriptKey("response"), depth: 0)
                    toolResponseEmitted = true
                    previous = .toolResponse
                }
            } else if message.getKey("tool_calls").isTruthy {
                guard let calls = message.subscriptKey("tool_calls").arrayValue else {
                    throw Gemma4NativeChatEncoderError.unsupported("tool_calls is not an array")
                }
                var k = index + 1
                while k < loopMessages.count {
                    let follow = loopMessages[k]
                    if !follow.subscriptKey("role").equalsString("tool") { break }
                    var toolName = follow.getKey("name")
                    if toolName == .undefined { toolName = .string("unknown") }
                    for call in calls {
                        guard call.isObject else {
                            throw Gemma4NativeChatEncoderError.unsupported(
                                "tool_calls element is not an object")
                        }
                        if call.getKey("id").isEquivalent(to: follow.getKey("tool_call_id")) {
                            toolName = call.subscriptKey("function").subscriptKey("name")
                        }
                    }
                    let toolBody = follow.getKey("content")
                    if toolBody.isString {
                        try appendToolResponseBlock(toolName: toolName, response: toolBody, depth: 0)
                    } else if toolBody.isArray, let parts = toolBody.arrayValue {
                        var text = ""
                        for part in parts {
                            guard part.isObject else {
                                throw Gemma4NativeChatEncoderError.unsupported(
                                    "tool content part is not an object")
                            }
                            if part.getKey("type").equalsString("text") {
                                let value = part.getKey("text")
                                if value != .undefined {
                                    text += value.description
                                }
                            }
                        }
                        try appendToolResponseBlock(
                            toolName: toolName, response: .string(text), depth: 0)
                    } else {
                        try appendToolResponseBlock(toolName: toolName, response: toolBody, depth: 0)
                    }
                    toolResponseEmitted = true
                    previous = .toolResponse
                    k += 1
                }
            }

            // Captured content.
            var captured = ""
            let content = message.subscriptKey("content")
            if content.isString {
                if roleIsModel {
                    captured = try stripThinking(content)
                } else {
                    captured = trim(content)
                }
            } else if content.isSequence, let items = content.arrayValue {
                for item in items {
                    let type = item.subscriptKey("type")
                    if type.equalsString("text") {
                        let text = item.subscriptKey("text")
                        if roleIsModel {
                            captured += try stripThinking(text)
                        } else {
                            captured += trim(text)
                        }
                    } else if type.equalsString("image") {
                        captured += "<|image|>"
                        previous = .image
                    } else if type.equalsString("audio") {
                        captured += "<|audio|>"
                        previous = .audio
                    } else if type.equalsString("video") {
                        captured += "<|video|>"
                        previous = .video
                    }
                }
            }
            append(captured)
            let hasContent: Bool
            switch template {
            case .qat:
                hasContent = trim(.string(captured)).count > 0
            case .nonQAT:
                hasContent = message.getKey("content").isTruthy
            }

            if previous == .toolCall && !toolResponseEmitted {
                append("<|tool_response>")
            } else if !(toolResponseEmitted && !hasContent) {
                append("<turn|>\n")
            }
        }

        // 5. Generation prompt.
        if addGenerationPrompt.isTruthy {
            if previous != .toolResponse && previous != .toolCall {
                append("<|turn>model\n")
                let thinkingEnabled = enableThinking != .undefined && enableThinking.isTruthy
                if !thinkingEnabled {
                    append("<|channel>thought\n<channel|>")
                }
            }
        }
    }

    // MARK: - Primitive operations

    private mutating func append(_ text: String) {
        output.append(text)
    }

    /// Jinja `| trim`: non-strings render as empty.
    private func trim(_ value: GValue) -> String {
        guard case .string(let text) = value else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Jinja `| upper`: requires a string.
    private func upper(_ value: GValue) throws -> String {
        guard case .string(let text) = value else {
            throw Gemma4NativeChatEncoderError.unsupported("upper filter requires string")
        }
        return text.uppercased()
    }

    private func checkDepth(_ depth: Int) throws {
        if depth > Gemma4NativeChatEncoder.maximumDepth {
            throw Gemma4NativeChatEncoderError.unsupported("schema nesting exceeds limit")
        }
    }

    /// `format_argument(argument, escape_keys)` from the normalized template
    /// (`argument is none` renders `null`).
    private mutating func appendFormatArgument(
        _ argument: GValue, escapeKeys: Bool, depth: Int
    ) throws {
        try checkDepth(depth)
        switch argument {
        case .null:
            append("null")
        case .string(let text):
            append("<|\"|>")
            append(text)
            append("<|\"|>")
        case .boolean(let flag):
            append(flag ? "true" : "false")
        case .object:
            append("{")
            var first = true
            for (key, value) in argument.dictsorted() {
                if !first { append(",") }
                first = false
                if escapeKeys {
                    append("<|\"|>")
                    append(key)
                    append("<|\"|>")
                } else {
                    append(key)
                }
                append(":")
                try appendFormatArgument(value, escapeKeys: escapeKeys, depth: depth + 1)
            }
            append("}")
        case .array(let items):
            append("[")
            var first = true
            for item in items {
                if !first { append(",") }
                first = false
                try appendFormatArgument(item, escapeKeys: escapeKeys, depth: depth + 1)
            }
            append("]")
        case .undefined, .int, .double:
            append(argument.description)
        }
    }

    private mutating func appendToolResponseBlock(
        toolName: GValue, response: GValue, depth: Int
    ) throws {
        try checkDepth(depth)
        append("<|tool_response>")
        if response.isObject {
            append("response:")
            append(toolName.description)
            append("{")
            var first = true
            for (key, value) in response.dictsorted() {
                if !first { append(",") }
                first = false
                append(key)
                append(":")
                try appendFormatArgument(value, escapeKeys: false, depth: depth + 1)
            }
            append("}")
        } else {
            append("response:")
            append(toolName.description)
            append("{value:")
            try appendFormatArgument(response, escapeKeys: false, depth: depth + 1)
            append("}")
        }
        append("<tool_response|>")
    }

    private func stripThinking(_ value: GValue) throws -> String {
        guard case .string(let text) = value else {
            throw Gemma4NativeChatEncoderError.unsupported("strip_thinking requires string")
        }
        var result = ""
        for part in text.components(separatedBy: "<channel|>") {
            if part.contains("<|channel>") {
                result += part.components(separatedBy: "<|channel>")[0]
            } else {
                result += part
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Tool declarations

    private func functionDeclaration(_ tool: GValue) throws -> String {
        var renderer = CopyRenderer(template: template)
        try renderer.appendFunctionDeclaration(tool, depth: 0)
        return renderer.output
    }
}

/// Appending helpers shared by the declaration renderer; kept in a separate
/// struct so the main renderer stays a value type with a single mutable buffer.
private struct CopyRenderer {
    let template: Gemma4NativeChatEncoder.ServedTemplate
    var output = ""

    mutating func append(_ text: String) { output.append(text) }

    mutating func appendFormatArgument(_ argument: GValue, escapeKeys: Bool, depth: Int) throws {
        try checkDepth(depth)
        switch argument {
        case .null:
            append("null")
        case .string(let text):
            append("<|\"|>")
            append(text)
            append("<|\"|>")
        case .boolean(let flag):
            append(flag ? "true" : "false")
        case .object:
            append("{")
            var first = true
            for (key, value) in argument.dictsorted() {
                if !first { append(",") }
                first = false
                if escapeKeys {
                    append("<|\"|>")
                    append(key)
                    append("<|\"|>")
                } else {
                    append(key)
                }
                append(":")
                try appendFormatArgument(value, escapeKeys: escapeKeys, depth: depth + 1)
            }
            append("}")
        case .array(let items):
            append("[")
            var first = true
            for item in items {
                if !first { append(",") }
                first = false
                try appendFormatArgument(item, escapeKeys: escapeKeys, depth: depth + 1)
            }
            append("]")
        case .undefined, .int, .double:
            append(argument.description)
        }
    }

    private func checkDepth(_ depth: Int) throws {
        if depth > Gemma4NativeChatEncoder.maximumDepth {
            throw Gemma4NativeChatEncoderError.unsupported("schema nesting exceeds limit")
        }
    }

    mutating func appendFunctionDeclaration(_ tool: GValue, depth: Int) throws {
        try checkDepth(depth)
        let function = tool.subscriptKey("function")
        append("declaration:")
        append(function.subscriptKey("name").description)
        append("{description:<|\"|>")
        append(function.subscriptKey("description").description)
        append("<|\"|>")
        let params = function.subscriptKey("parameters")
        if params.isTruthy {
            append(",parameters:{")
            if params.subscriptKey("properties").isTruthy {
                append("properties:{")
                try appendFormatParameters(
                    properties: params.subscriptKey("properties"),
                    filterKeys: false, depth: depth + 1)
                append("},")
            }
            if params.subscriptKey("required").isTruthy {
                append("required:[")
                try appendStringList(params.subscriptKey("required"), commaAfterEach: true)
                append("],")
            }
            if params.subscriptKey("type").isTruthy {
                append("type:<|\"|>")
                append(try upper(params.subscriptKey("type")))
                append("<|\"|>}")
            }
        }
        if function.containsKey("response") {
            let response = function.subscriptKey("response")
            append(",response:{")
            if response.subscriptKey("description").isTruthy {
                append("description:<|\"|>")
                append(response.subscriptKey("description").description)
                append("<|\"|>,")
            }
            if try upper(response.subscriptKey("type")) == "OBJECT" {
                append("type:<|\"|>")
                try append(upper(response.subscriptKey("type")))
                append("<|\"|>}")
            }
        }
        append("}")
    }

    private mutating func appendFormatParameters(
        properties: GValue, filterKeys: Bool, depth: Int
    ) throws {
        try checkDepth(depth)
        let standardKeys: Set<String> = ["description", "type", "properties", "required", "nullable"]
        let filtersStandardKeys = filterKeys || template == .nonQAT
        var foundFirst = false
        for (key, value) in properties.dictsorted() {
            if filtersStandardKeys && standardKeys.contains(key) { continue }
            if foundFirst { append(",") }
            foundFirst = true
            var addComma = false
            append(key)
            append(":{")
            let description = value.subscriptKey("description")
            if description.isTruthy {
                append("description:<|\"|>")
                append(description.description)
                append("<|\"|>")
                addComma = true
            }
            let upperType = try upper(value.subscriptKey("type"))
            if upperType == "STRING" {
                let enumValue = value.subscriptKey("enum")
                if enumValue.isTruthy {
                    if addComma { append(",") } else { addComma = true }
                    append("enum:")
                    try appendFormatArgument(enumValue, escapeKeys: true, depth: depth + 1)
                }
            } else if upperType == "ARRAY" {
                let items = value.subscriptKey("items")
                if items.isObject && items.isTruthy {
                    if addComma { append(",") } else { addComma = true }
                    append("items:{")
                    var foundItem = false
                    for (itemKey, itemValue) in items.dictsorted() {
                        if itemValue.isNull { continue }
                        if foundItem { append(",") }
                        foundItem = true
                        if itemKey == "properties" {
                            append("properties:{")
                            if itemValue.isObject {
                                try appendFormatParameters(
                                    properties: itemValue, filterKeys: false, depth: depth + 1)
                            }
                            append("}")
                        } else if itemKey == "required" {
                            append("required:[")
                            try appendStringList(itemValue, commaAfterEach: false)
                            append("]")
                        } else if itemKey == "type" {
                            if itemValue.isString {
                                append("type:")
                                try appendFormatArgument(
                                    .string(try upper(itemValue)), escapeKeys: true, depth: depth + 1)
                            } else {
                                append("type:")
                                let mapped = try upperMap(itemValue)
                                try appendFormatArgument(
                                    .array(mapped.map { .string($0) }), escapeKeys: true, depth: depth + 1)
                            }
                        } else {
                            append(itemKey)
                            append(":")
                            try appendFormatArgument(itemValue, escapeKeys: true, depth: depth + 1)
                        }
                    }
                    append("}")
                }
            }
            if value.subscriptKey("nullable").isTruthy {
                if addComma { append(",") } else { addComma = true }
                append("nullable:true")
            }
            if upperType == "OBJECT" {
                let propertiesValue = value.subscriptKey("properties")
                if propertiesValue != .undefined && propertiesValue.isObject {
                    if addComma { append(",") } else { addComma = true }
                    append("properties:{")
                    try appendFormatParameters(
                        properties: propertiesValue, filterKeys: false, depth: depth + 1)
                    append("}")
                } else if value.isObject {
                    if addComma { append(",") } else { addComma = true }
                    append("properties:{")
                    try appendFormatParameters(
                        properties: value, filterKeys: true, depth: depth + 1)
                    append("}")
                }
                let required = value.subscriptKey("required")
                if required.isTruthy {
                    if addComma { append(",") } else { addComma = true }
                    append("required:[")
                    try appendStringList(required, commaAfterEach: true)
                    append("]")
                }
            }
            if addComma { append(",") } else { addComma = true }
            append("type:<|\"|>")
            append(upperType)
            append("<|\"|>}")
        }
    }

    private mutating func appendStringList(_ value: GValue, commaAfterEach: Bool) throws {
        guard let items = value.arrayValue else {
            throw Gemma4NativeChatEncoderError.unsupported("expected iterable list")
        }
        for (offset, item) in items.enumerated() {
            append("<|\"|>")
            append(item.description)
            append("<|\"|>")
            if offset != items.count - 1 { append(",") }
        }
    }

    private func upperMap(_ value: GValue) throws -> [String] {
        guard let items = value.arrayValue else {
            throw Gemma4NativeChatEncoderError.unsupported("map upper requires sequence")
        }
        var result: [String] = []
        result.reserveCapacity(items.count)
        for item in items {
            guard case .string(let text) = item else {
                throw Gemma4NativeChatEncoderError.unsupported("upper filter requires string")
            }
            result.append(text.uppercased())
        }
        return result
    }

    private func upper(_ value: GValue) throws -> String {
        guard case .string(let text) = value else {
            throw Gemma4NativeChatEncoderError.unsupported("upper filter requires string")
        }
        return text.uppercased()
    }
}
