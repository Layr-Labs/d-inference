import CoreFoundation
import Foundation

/// Small dependency-free JSON Schema subset validator for the checked-in
/// receipt schema. It supports the keywords the schema uses so the Swift tests
/// and CLI can validate receipts without network access or a third-party
/// package: type, const, enum, pattern, minLength, minimum, maximum, minItems,
/// items, properties, required and boolean additionalProperties.
public enum StageProofJSONSchema {
    public static func validate(instance: Any, schema: [String: Any]) -> [String] {
        var errors: [String] = []
        validateValue(instance, schema: schema, path: "$", errors: &errors)
        return errors
    }

    public static func validate(instanceData: Data, schemaData: Data) throws -> [String] {
        let instance = try JSONSerialization.jsonObject(with: instanceData, options: [.fragmentsAllowed])
        let schemaObject = try JSONSerialization.jsonObject(with: schemaData, options: [.fragmentsAllowed])
        guard let schema = schemaObject as? [String: Any] else {
            return ["schema root must be a JSON object"]
        }
        return validate(instance: instance, schema: schema)
    }

    private static func validateValue(_ value: Any, schema: [String: Any], path: String, errors: inout [String]) {
        if let expectedTypes = schema["type"] {
            let types: [String]
            if let single = expectedTypes as? String {
                types = [single]
            } else if let list = expectedTypes as? [String] {
                types = list
            } else {
                errors.append("\(path): schema type is malformed")
                types = []
            }
            if !types.isEmpty && !types.contains(where: { matchesType(value, $0) }) {
                errors.append("\(path): expected type \(types.joined(separator: "|"))")
                return
            }
        }
        if let constant = schema["const"], !jsonEqual(value, constant) {
            errors.append("\(path): value differs from required const")
        }
        if let choices = schema["enum"] as? [Any], !choices.contains(where: { jsonEqual(value, $0) }) {
            errors.append("\(path): value is not one of the allowed enum values")
        }
        if let number = numberValue(value) {
            if let minimum = schema["minimum"] as? NSNumber, number < minimum.doubleValue - 1e-9 {
                errors.append("\(path): value is below minimum")
            }
            if let maximum = schema["maximum"] as? NSNumber, number > maximum.doubleValue + 1e-9 {
                errors.append("\(path): value is above maximum")
            }
        }
        if let string = value as? String {
            if let pattern = schema["pattern"] as? String {
                let expression = try? NSRegularExpression(pattern: pattern)
                let range = NSRange(location: 0, length: (string as NSString).length)
                if expression?.firstMatch(in: string, options: [], range: range) == nil {
                    errors.append("\(path): string does not match required pattern")
                }
            }
            if let minimum = schema["minLength"] as? NSNumber, string.utf16.count < minimum.intValue {
                errors.append("\(path): string is shorter than minLength")
            }
        }
        if let array = value as? [Any] {
            if let minimum = schema["minItems"] as? NSNumber, array.count < minimum.intValue {
                errors.append("\(path): array has fewer than minItems entries")
            }
            if let itemSchema = schema["items"] as? [String: Any] {
                for (index, item) in array.enumerated() {
                    validateValue(item, schema: itemSchema, path: "\(path)[\(index)]", errors: &errors)
                }
            }
        }
        if let object = value as? [String: Any] {
            let properties = schema["properties"] as? [String: Any] ?? [:]
            if let required = schema["required"] as? [String] {
                for key in required where object[key] == nil {
                    errors.append("\(path): missing required property \(key)")
                }
            }
            if let allowAdditional = schema["additionalProperties"] as? Bool, !allowAdditional {
                for key in object.keys.sorted() where properties[key] == nil {
                    errors.append("\(path): unexpected property \(key)")
                }
            }
            for (key, propertySchema) in properties {
                guard let member = object[key], let nested = propertySchema as? [String: Any] else { continue }
                validateValue(member, schema: nested, path: "\(path).\(key)", errors: &errors)
            }
        }
    }

    private static func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func numberValue(_ value: Any) -> Double? {
        guard let number = value as? NSNumber, !isBoolean(value) else { return nil }
        return number.doubleValue
    }

    private static func matchesType(_ value: Any, _ type: String) -> Bool {
        switch type {
        case "null":
            return value is NSNull
        case "boolean":
            return isBoolean(value)
        case "number":
            return numberValue(value) != nil
        case "integer":
            guard let number = numberValue(value) else { return false }
            return number.rounded(.towardZero) == number
        case "string":
            return value is String
        case "array":
            return value is [Any]
        case "object":
            return value is [String: Any]
        default:
            return false
        }
    }

    private static func jsonEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if lhs is NSNull || rhs is NSNull {
            return lhs is NSNull && rhs is NSNull
        }
        if isBoolean(lhs) || isBoolean(rhs) {
            guard isBoolean(lhs), isBoolean(rhs),
                  let left = lhs as? NSNumber, let right = rhs as? NSNumber else { return false }
            return left.boolValue == right.boolValue
        }
        if let left = lhs as? String, let right = rhs as? String {
            return left == right
        }
        if let left = numberValue(lhs), let right = numberValue(rhs) {
            return left == right
        }
        if let left = lhs as? [Any], let right = rhs as? [Any] {
            return left.count == right.count && zip(left, right).allSatisfy { jsonEqual($0, $1) }
        }
        if let left = lhs as? [String: Any], let right = rhs as? [String: Any] {
            return left.keys == right.keys && left.keys.allSatisfy { key in
                guard let leftValue = left[key], let rightValue = right[key] else { return false }
                return jsonEqual(leftValue, rightValue)
            }
        }
        return false
    }
}
