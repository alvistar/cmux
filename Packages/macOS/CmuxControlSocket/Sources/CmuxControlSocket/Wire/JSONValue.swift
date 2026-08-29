internal import Foundation

/// A fully typed, `Sendable` JSON value used by the control-socket wire DTOs.
///
/// Replaces the `Any`-shaped payloads (`JSONSerialization` output) that the v2
/// protocol historically carried, so requests and results can cross isolation
/// boundaries as plain values. Bridging to and from Foundation objects retains
/// the decimal spelling Foundation uses for high-precision numbers, including
/// integers that do not fit `Int64`.
public enum JSONValue: Sendable, Equatable {
    /// JSON `null`.
    case null
    /// JSON `true` / `false`.
    case bool(Bool)
    /// A JSON number that is an exact integer representable in `Int64`.
    case int(Int64)
    /// Any other JSON number.
    case double(Double)
    /// A high-precision JSON number represented by its canonical decimal text.
    ///
    /// Foundation uses ``NSDecimalNumber`` for numbers that cannot be represented
    /// exactly by `Int64` or `Double`. Keeping the decimal text avoids changing
    /// the bytes of authenticated control-socket envelopes while they cross the
    /// typed request boundary.
    case decimal(String)
    /// A JSON string.
    case string(String)
    /// A JSON array.
    case array([JSONValue])
    /// A JSON object.
    case object([String: JSONValue])

    /// Bridges a Foundation JSON object (the shapes produced by
    /// `JSONSerialization` or by hand-built `[String: Any]` payloads) into a
    /// typed value.
    ///
    /// Booleans are distinguished from numbers via `CFBoolean` type identity,
    /// matching how `JSONSerialization` represents them. Returns `nil` when the
    /// object contains anything that is not valid JSON (mirroring the legacy
    /// `JSONSerialization.isValidJSONObject` encode-failure path).
    ///
    /// - Parameter foundationObject: The Foundation representation to bridge.
    public init?(foundationObject: Any) {
        guard Self.isBoundedFoundationObject(foundationObject) else { return nil }
        switch foundationObject {
        case is NSNull:
            self = .null
        case let number as NSDecimalNumber:
            self = .decimal(number.description)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if let exact = JSONValue.exactInt64(from: number) {
                self = .int(exact)
            } else if String(cString: number.objCType) == "Q" {
                self = .decimal(number.description)
            } else {
                self = .double(number.doubleValue)
            }
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            var values: [JSONValue] = []
            values.reserveCapacity(array.count)
            for element in array {
                guard let value = JSONValue(foundationObject: element) else { return nil }
                values.append(value)
            }
            self = .array(values)
        case let dictionary as [String: Any]:
            var values: [String: JSONValue] = [:]
            values.reserveCapacity(dictionary.count)
            for (key, element) in dictionary {
                guard let value = JSONValue(foundationObject: element) else { return nil }
                values[key] = value
            }
            self = .object(values)
        default:
            return nil
        }
    }

    /// Bounds and cycle-checks a Foundation graph before the recursive enum
    /// conversion below. Socket input is guarded before this initializer, but
    /// response payloads and package callers also pass `Any` directly. A
    /// mutable NSArray/NSDictionary cycle would otherwise recurse forever
    /// before `ControlJSONGuard.isBounded(_:)` could inspect the result.
    private static func isBoundedFoundationObject(_ root: Any) -> Bool {
        struct Frame {
            let value: Any
            let depth: Int
            let exiting: Bool
            let collectionID: ObjectIdentifier?
        }

        var stack: [Frame] = [Frame(value: root, depth: 0, exiting: false, collectionID: nil)]
        var activeCollections = Set<ObjectIdentifier>()
        var nodeCount = 0
        var estimatedBytes = 0

        while let frame = stack.popLast() {
            if frame.exiting {
                if let collectionID = frame.collectionID {
                    activeCollections.remove(collectionID)
                }
                continue
            }

            nodeCount += 1
            guard nodeCount <= ControlJSONGuard.maximumTokens,
                  frame.depth <= ControlJSONGuard.maximumDepth else {
                return false
            }

            if frame.value is NSNull {
                continue
            }
            if let string = frame.value as? String {
                guard Self.add(string.utf8.count, to: &estimatedBytes) else { return false }
                continue
            }
            if let decimal = frame.value as? NSDecimalNumber {
                let text = decimal.description
                guard decimal != .notANumber,
                      !text.isEmpty,
                      text.utf8.count <= 4 * 1024,
                      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                      Self.add(text.utf8.count, to: &estimatedBytes) else {
                    return false
                }
                continue
            }
            if let number = frame.value as? NSNumber {
                if CFGetTypeID(number) != CFBooleanGetTypeID() {
                    guard number.doubleValue.isFinite else { return false }
                }
                guard Self.add(8, to: &estimatedBytes) else { return false }
                continue
            }
            if let array = frame.value as? NSArray {
                guard array.count <= ControlJSONGuard.maximumTokens else { return false }
                let collectionID = ObjectIdentifier(array)
                guard activeCollections.insert(collectionID).inserted else { return false }
                guard Self.add(2, to: &estimatedBytes) else { return false }
                stack.append(Frame(value: array, depth: frame.depth, exiting: true, collectionID: collectionID))
                if array.count > 0 {
                    for index in stride(from: array.count - 1, through: 0, by: -1) {
                        stack.append(Frame(value: array[index], depth: frame.depth + 1, exiting: false, collectionID: nil))
                    }
                }
                continue
            }
            if let dictionary = frame.value as? NSDictionary {
                guard dictionary.count <= ControlJSONGuard.maximumTokens else { return false }
                let collectionID = ObjectIdentifier(dictionary)
                guard activeCollections.insert(collectionID).inserted else { return false }
                guard Self.add(2, to: &estimatedBytes) else { return false }
                stack.append(Frame(value: dictionary, depth: frame.depth, exiting: true, collectionID: collectionID))
                for rawKey in dictionary.allKeys {
                    guard let key = rawKey as? String,
                          let child = dictionary.object(forKey: rawKey),
                          !key.isEmpty,
                          key.utf8.count <= 64 * 1024,
                          !key.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                          Self.add(key.utf8.count, to: &estimatedBytes) else {
                        return false
                    }
                    stack.append(Frame(value: child, depth: frame.depth + 1, exiting: false, collectionID: nil))
                }
                continue
            }

            return false
        }
        return true
    }

    private static func add(_ amount: Int, to total: inout Int) -> Bool {
        let (sum, overflow) = total.addingReportingOverflow(amount)
        guard !overflow, sum <= ControlJSONGuard.maximumBytes else { return false }
        total = sum
        return true
    }

    /// The Foundation representation of this value, in the shapes
    /// `JSONSerialization` accepts (`NSNull`, `NSNumber`, `String`, `[Any]`,
    /// `[String: Any]`).
    public var foundationObject: Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let value):
            return NSNumber(value: value)
        case .int(let value):
            return NSNumber(value: value)
        case .double(let value):
            return NSNumber(value: value)
        case .decimal(let value):
            return NSDecimalNumber(string: value, locale: Locale(identifier: "en_US_POSIX"))
        case .string(let value):
            return value
        case .array(let values):
            return values.map(\.foundationObject)
        case .object(let values):
            return values.mapValues(\.foundationObject)
        }
    }

    /// Returns the number as `Int64` only when it is stored as an integer type
    /// and fits exactly. Floating-point numbers stay floating-point even when
    /// integral, preserving the legacy `NSNumber` round-trip semantics.
    private static func exactInt64(from number: NSNumber) -> Int64? {
        switch UnicodeScalar(UInt8(number.objCType.pointee)) {
        case "c", "C", "s", "S", "i", "I", "l", "L", "q":
            return number.int64Value
        case "Q":
            let unsigned = number.uint64Value
            guard unsigned <= UInt64(Int64.max) else { return nil }
            return Int64(unsigned)
        default:
            return nil
        }
    }
}
