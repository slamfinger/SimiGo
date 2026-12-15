import Foundation

/// The slice of the D-Bus wire format the Linux shell needs: enough to say
/// hello, own a well-known name, answer `org.freedesktop.DBus.Properties` for
/// a StatusNotifierItem, and serve a `com.canonical.dbusmenu` layout.
///
/// Pure encoder/decoder over `[UInt8]`: no sockets, no platform imports. The
/// alignment rules are pinned by the ordinary unit tests on every lane, so the
/// Linux adapter has nothing left to invent.
public enum DBusWire {

    public enum Endianness: UInt8, Sendable {
        case little = 108  // 'l'
        case big = 66      // 'B'
    }

    public enum MessageType: UInt8, Sendable {
        case methodCall = 1
        case methodReturn = 2
        case error = 3
        case signal = 4
    }

    public enum FieldCode {
        public static let path: UInt8 = 1
        public static let interface: UInt8 = 2
        public static let member: UInt8 = 3
        public static let errorName: UInt8 = 4
        public static let replySerial: UInt8 = 5
        public static let destination: UInt8 = 6
        public static let sender: UInt8 = 7
        public static let signature: UInt8 = 8
        public static let unixFDs: UInt8 = 9
    }

    public enum FieldValue: Equatable, Sendable {
        case string(String)
        case objectPath(String)
        case signature(String)
        case uint32(UInt32)
        case boolean(Bool)
        case other(String)
    }

    public struct Message: Sendable {
        public let endianness: Endianness
        public let type: MessageType
        public let flags: UInt8
        public let serial: UInt32
        public let fields: [UInt8: FieldValue]
        public let body: [UInt8]

        public var path: String? { text(FieldCode.path) }
        public var interfaceName: String? { text(FieldCode.interface) }
        public var member: String? { text(FieldCode.member) }
        public var errorName: String? { text(FieldCode.errorName) }
        public var destination: String? { text(FieldCode.destination) }
        public var sender: String? { text(FieldCode.sender) }

        public var signature: String {
            if case .some(.signature(let value)) = fields[FieldCode.signature] { return value }
            return ""
        }

        public var replySerial: UInt32? {
            if case .some(.uint32(let value)) = fields[FieldCode.replySerial] { return value }
            return nil
        }

        private func text(_ code: UInt8) -> String? {
            switch fields[code] {
            case .some(.string(let value)), .some(.objectPath(let value)),
                 .some(.signature(let value)):
                return value
            default:
                return nil
            }
        }
    }

    // MARK: - Encoding

    public struct Encoder: Sendable {
        public private(set) var bytes: [UInt8] = []
        public let endianness: Endianness

        public init(endianness: Endianness = .little) {
            self.endianness = endianness
        }

        public mutating func align(_ alignment: Int) {
            let remainder = bytes.count % alignment
            if remainder != 0 {
                bytes.append(contentsOf: [UInt8](repeating: 0, count: alignment - remainder))
            }
        }

        public mutating func writeByte(_ value: UInt8) {
            bytes.append(value)
        }

        public mutating func writeBytes(_ values: [UInt8]) {
            bytes.append(contentsOf: values)
        }

        public mutating func writeBool(_ value: Bool) {
            writeUInt32(value ? 1 : 0)
        }

        public mutating func writeInt16(_ value: Int16) {
            writeUInt16(UInt16(bitPattern: value))
        }

        public mutating func writeUInt16(_ value: UInt16) {
            align(2)
            appendFixed(value)
        }

        public mutating func writeInt32(_ value: Int32) {
            writeUInt32(UInt32(bitPattern: value))
        }

        public mutating func writeUInt32(_ value: UInt32) {
            align(4)
            appendFixed(value)
        }

        public mutating func writeUInt64(_ value: UInt64) {
            align(8)
            appendFixed(value)
        }

        public mutating func writeString(_ value: String) {
            let utf8 = Array(value.utf8)
            writeUInt32(UInt32(utf8.count))
            bytes.append(contentsOf: utf8)
            bytes.append(0)
        }

        public mutating func writeObjectPath(_ value: String) {
            writeString(value)
        }

        public mutating func writeSignature(_ value: String) {
            let utf8 = Array(value.utf8)
            bytes.append(UInt8(utf8.count))
            bytes.append(contentsOf: utf8)
            bytes.append(0)
        }

        /// `ARRAY`: a UINT32 byte count (not including the padding after it),
        /// padding to the element alignment, then the elements.
        public mutating func writeArray(
            elementAlignment: Int, _ body: (inout Encoder) -> Void
        ) {
            align(4)
            let lengthOffset = bytes.count
            appendFixed(UInt32(0))
            align(elementAlignment)
            let start = bytes.count
            body(&self)
            patchUInt32(at: lengthOffset, UInt32(bytes.count - start))
        }

        public mutating func writeStruct(_ body: (inout Encoder) -> Void) {
            align(8)
            body(&self)
        }

        public mutating func writeDictEntry(_ body: (inout Encoder) -> Void) {
            align(8)
            body(&self)
        }

        public mutating func writeVariant(
            signature: String, _ body: (inout Encoder) -> Void
        ) {
            writeSignature(signature)
            body(&self)
        }

        public mutating func patchUInt32(at offset: Int, _ value: UInt32) {
            let raw = endianness == .little ? value.littleEndian : value.bigEndian
            let patched = withUnsafeBytes(of: raw) { Array($0) }
            bytes.replaceSubrange(offset..<(offset + 4), with: patched)
        }

        private mutating func appendFixed<T: FixedWidthInteger>(_ value: T) {
            let raw = endianness == .little ? value.littleEndian : value.bigEndian
            withUnsafeBytes(of: raw) { bytes.append(contentsOf: $0) }
        }
    }

    // MARK: - Decoding

    public struct Reader: Sendable {
        public let bytes: [UInt8]
        public let endianness: Endianness
        public var offset: Int = 0

        public init(bytes: [UInt8], endianness: Endianness = .little) {
            self.bytes = bytes
            self.endianness = endianness
        }

        public var remaining: Int { bytes.count - offset }

        public mutating func align(_ alignment: Int) {
            let remainder = offset % alignment
            if remainder != 0 {
                offset += alignment - remainder
            }
        }

        private func require(_ count: Int) throws {
            guard count >= 0, offset + count <= bytes.count else {
                throw DBusWireError.truncated
            }
        }

        public mutating func readByte() throws -> UInt8 {
            try require(1)
            defer { offset += 1 }
            return bytes[offset]
        }

        public mutating func readBool() throws -> Bool {
            try readUInt32() != 0
        }

        public mutating func readInt16() throws -> Int16 {
            Int16(bitPattern: try readUInt16())
        }

        public mutating func readUInt16() throws -> UInt16 {
            align(2)
            try require(2)
            defer { offset += 2 }
            return endianness == .little
                ? UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                : (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
        }

        public mutating func readInt32() throws -> Int32 {
            Int32(bitPattern: try readUInt32())
        }

        public mutating func readUInt32() throws -> UInt32 {
            align(4)
            try require(4)
            defer { offset += 4 }
            let b0 = UInt32(bytes[offset])
            let b1 = UInt32(bytes[offset + 1])
            let b2 = UInt32(bytes[offset + 2])
            let b3 = UInt32(bytes[offset + 3])
            return endianness == .little
                ? b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
                : (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        }

        public mutating func readUInt64() throws -> UInt64 {
            align(8)
            try require(8)
            defer { offset += 8 }
            var value: UInt64 = 0
            if endianness == .little {
                for index in 0..<8 {
                    value |= UInt64(bytes[offset + index]) << (UInt64(index) * 8)
                }
            } else {
                for index in 0..<8 {
                    value = (value << 8) | UInt64(bytes[offset + index])
                }
            }
            return value
        }

        public mutating func readString() throws -> String {
            let length = Int(try readUInt32())
            try require(length + 1)
            let slice = bytes[offset..<(offset + length)]
            offset += length
            let terminator = bytes[offset]
            offset += 1
            guard terminator == 0 else { throw DBusWireError.missingStringTerminator }
            return String(decoding: slice, as: UTF8.self)
        }

        public mutating func readSignature() throws -> String {
            let length = Int(try readByte())
            try require(length + 1)
            let slice = bytes[offset..<(offset + length)]
            offset += length
            let terminator = bytes[offset]
            offset += 1
            guard terminator == 0 else { throw DBusWireError.missingStringTerminator }
            return String(decoding: slice, as: UTF8.self)
        }

        public mutating func skipValue(signature: String) throws {
            var index = signature.startIndex
            let type = try DBusWire.parseType(signature, &index)
            guard index == signature.endIndex else {
                throw DBusWireError.invalidSignature(signature)
            }
            try skip(type)
        }

        private mutating func skip(_ type: DBusType) throws {
            switch type {
            case .byte:
                try require(1)
                offset += 1
            case .boolean, .int32, .uint32:
                align(4)
                try require(4)
                offset += 4
            case .int16, .uint16:
                align(2)
                try require(2)
                offset += 2
            case .int64, .uint64, .double:
                align(8)
                try require(8)
                offset += 8
            case .string, .objectPath:
                let length = Int(try readUInt32())
                try require(length + 1)
                offset += length + 1
            case .signature:
                let length = Int(try readByte())
                try require(length + 1)
                offset += length + 1
            case .variant:
                let signature = try readSignature()
                try skipValue(signature: signature)
            case .array(let element):
                let length = Int(try readUInt32())
                align(DBusWire.alignment(of: element))
                let end = offset + length
                guard end <= bytes.count else { throw DBusWireError.truncated }
                while offset < end {
                    try skip(element)
                }
                guard offset == end else { throw DBusWireError.invalidArrayLength }
            case .structure(let fields):
                align(8)
                for field in fields { try skip(field) }
            case .dictEntry(let key, let value):
                align(8)
                try skip(key)
                try skip(value)
            }
        }
    }

    // MARK: - Parsing messages

    public static func parse(_ bytes: [UInt8]) throws -> Message {
        guard bytes.count >= 16 else { throw DBusWireError.truncated }
        let endianness: Endianness = bytes[0] == Endianness.big.rawValue ? .big : .little
        guard let type = MessageType(rawValue: bytes[1]) else {
            throw DBusWireError.unknownMessageType(bytes[1])
        }
        guard bytes[3] == 1 else {
            throw DBusWireError.unsupportedProtocolVersion(bytes[3])
        }
        let bodyLength = Int(readUInt32(bytes, 4, endianness))
        let serial = readUInt32(bytes, 8, endianness)
        let fieldsLength = Int(readUInt32(bytes, 12, endianness))
        let fieldsEnd = 16 + fieldsLength
        let bodyStart = alignUp(fieldsEnd, 8)
        guard fieldsEnd <= bytes.count, bodyStart + bodyLength <= bytes.count else {
            throw DBusWireError.truncated
        }

        var reader = Reader(
            bytes: Array(bytes[16..<fieldsEnd]), endianness: endianness)
        var fields: [UInt8: FieldValue] = [:]
        while reader.remaining > 0 {
            reader.align(8)
            if reader.remaining == 0 { break }
            let code = try reader.readByte()
            let signature = try reader.readSignature()
            switch signature {
            case "s":
                fields[code] = .string(try reader.readString())
            case "o":
                fields[code] = .objectPath(try reader.readString())
            case "g":
                fields[code] = .signature(try reader.readSignature())
            case "u":
                fields[code] = .uint32(try reader.readUInt32())
            case "b":
                fields[code] = .boolean(try reader.readBool())
            default:
                try reader.skipValue(signature: signature)
                fields[code] = .other(signature)
            }
        }

        let body = Array(bytes[bodyStart..<(bodyStart + bodyLength)])
        return Message(
            endianness: endianness,
            type: type,
            flags: bytes[2],
            serial: serial,
            fields: fields,
            body: body)
    }

    private static func readUInt32(
        _ bytes: [UInt8], _ offset: Int, _ endianness: Endianness
    ) -> UInt32 {
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1])
        let b2 = UInt32(bytes[offset + 2])
        let b3 = UInt32(bytes[offset + 3])
        return endianness == .little
            ? b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
            : (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    private static func alignUp(_ value: Int, _ alignment: Int) -> Int {
        let remainder = value % alignment
        return remainder == 0 ? value : value + (alignment - remainder)
    }

    // MARK: - Type signatures

    indirect enum DBusType: Equatable {
        case byte
        case boolean
        case int16
        case uint16
        case int32
        case uint32
        case int64
        case uint64
        case double
        case string
        case objectPath
        case signature
        case variant
        case array(DBusType)
        case structure([DBusType])
        case dictEntry(DBusType, DBusType)
    }

    static func parseType(
        _ signature: String, _ index: inout String.Index
    ) throws -> DBusType {
        guard index < signature.endIndex else {
            throw DBusWireError.invalidSignature(signature)
        }
        let character = signature[index]
        index = signature.index(after: index)
        switch character {
        case "y": return .byte
        case "b": return .boolean
        case "n": return .int16
        case "q": return .uint16
        case "i": return .int32
        case "u": return .uint32
        case "x": return .int64
        case "t": return .uint64
        case "d": return .double
        case "s": return .string
        case "o": return .objectPath
        case "g": return .signature
        case "v": return .variant
        case "a":
            return .array(try parseType(signature, &index))
        case "(":
            var fields: [DBusType] = []
            while index < signature.endIndex, signature[index] != ")" {
                fields.append(try parseType(signature, &index))
            }
            guard index < signature.endIndex, signature[index] == ")" else {
                throw DBusWireError.invalidSignature(signature)
            }
            index = signature.index(after: index)
            return .structure(fields)
        case "{":
            let key = try parseType(signature, &index)
            let value = try parseType(signature, &index)
            guard index < signature.endIndex, signature[index] == "}" else {
                throw DBusWireError.invalidSignature(signature)
            }
            index = signature.index(after: index)
            return .dictEntry(key, value)
        default:
            throw DBusWireError.invalidSignature(signature)
        }
    }

    static func alignment(of type: DBusType) -> Int {
        switch type {
        case .byte, .signature, .variant:
            return 1
        case .int16, .uint16:
            return 2
        case .boolean, .int32, .uint32, .string, .objectPath, .array:
            return 4
        case .int64, .uint64, .double, .structure, .dictEntry:
            return 8
        }
    }
}

public enum DBusWireError: Error, CustomStringConvertible, Equatable {
    case truncated
    case unknownMessageType(UInt8)
    case unsupportedProtocolVersion(UInt8)
    case missingStringTerminator
    case invalidSignature(String)
    case invalidArrayLength

    public var description: String {
        switch self {
        case .truncated: return "D-Bus message is truncated"
        case .unknownMessageType(let value): return "unknown D-Bus message type \(value)"
        case .unsupportedProtocolVersion(let value):
            return "unsupported D-Bus protocol version \(value)"
        case .missingStringTerminator: return "D-Bus string is missing its NUL terminator"
        case .invalidSignature(let signature):
            return "invalid D-Bus signature \(signature)"
        case .invalidArrayLength: return "D-Bus array length does not match its elements"
        }
    }
}

// MARK: - Building messages

public enum DBusMessageBuilder {

    public static func methodCall(
        serial: UInt32,
        destination: String?,
        path: String,
        interfaceName: String?,
        member: String,
        signature: String = "",
        body: (inout DBusWire.Encoder) -> Void = { _ in }
    ) -> [UInt8] {
        var bodyEncoder = DBusWire.Encoder()
        body(&bodyEncoder)
        return build(
            type: .methodCall,
            serial: serial,
            flags: 0,
            fields: { fields in
                addField(&fields, code: DBusWire.FieldCode.path, signature: "o") {
                    $0.writeObjectPath(path)
                }
                if let interfaceName {
                    addField(&fields, code: DBusWire.FieldCode.interface, signature: "s") {
                        $0.writeString(interfaceName)
                    }
                }
                addField(&fields, code: DBusWire.FieldCode.member, signature: "s") {
                    $0.writeString(member)
                }
                if let destination {
                    addField(&fields, code: DBusWire.FieldCode.destination, signature: "s") {
                        $0.writeString(destination)
                    }
                }
                if !signature.isEmpty {
                    addField(&fields, code: DBusWire.FieldCode.signature, signature: "g") {
                        $0.writeSignature(signature)
                    }
                }
            },
            body: bodyEncoder.bytes)
    }

    public static func methodReturn(
        serial: UInt32,
        replySerial: UInt32,
        destination: String?,
        signature: String = "",
        body: [UInt8] = []
    ) -> [UInt8] {
        build(
            type: .methodReturn,
            serial: serial,
            flags: 0,
            fields: { fields in
                addField(&fields, code: DBusWire.FieldCode.replySerial, signature: "u") {
                    $0.writeUInt32(replySerial)
                }
                if let destination {
                    addField(&fields, code: DBusWire.FieldCode.destination, signature: "s") {
                        $0.writeString(destination)
                    }
                }
                if !signature.isEmpty {
                    addField(&fields, code: DBusWire.FieldCode.signature, signature: "g") {
                        $0.writeSignature(signature)
                    }
                }
            },
            body: body)
    }

    public static func error(
        serial: UInt32,
        replySerial: UInt32,
        destination: String?,
        name: String,
        message: String
    ) -> [UInt8] {
        var bodyEncoder = DBusWire.Encoder()
        bodyEncoder.writeString(message)
        return build(
            type: .error,
            serial: serial,
            flags: 0,
            fields: { fields in
                addField(&fields, code: DBusWire.FieldCode.errorName, signature: "s") {
                    $0.writeString(name)
                }
                addField(&fields, code: DBusWire.FieldCode.replySerial, signature: "u") {
                    $0.writeUInt32(replySerial)
                }
                if let destination {
                    addField(&fields, code: DBusWire.FieldCode.destination, signature: "s") {
                        $0.writeString(destination)
                    }
                }
                addField(&fields, code: DBusWire.FieldCode.signature, signature: "g") {
                    $0.writeSignature("s")
                }
            },
            body: bodyEncoder.bytes)
    }

    private static func addField(
        _ fields: inout DBusWire.Encoder,
        code: UInt8,
        signature: String,
        _ write: (inout DBusWire.Encoder) -> Void
    ) {
        fields.writeStruct { encoder in
            encoder.writeByte(code)
            encoder.writeSignature(signature)
            write(&encoder)
        }
    }

    private static func build(
        type: DBusWire.MessageType,
        serial: UInt32,
        flags: UInt8,
        fields: (inout DBusWire.Encoder) -> Void,
        body: [UInt8]
    ) -> [UInt8] {
        var fieldsEncoder = DBusWire.Encoder()
        fields(&fieldsEncoder)

        var message = DBusWire.Encoder()
        message.writeByte(DBusWire.Endianness.little.rawValue)
        message.writeByte(type.rawValue)
        message.writeByte(flags)
        message.writeByte(1)
        message.writeUInt32(0)                                   // body length, patched below
        message.writeUInt32(serial)
        message.writeUInt32(UInt32(fieldsEncoder.bytes.count))   // header fields array length
        message.writeBytes(fieldsEncoder.bytes)
        message.align(8)
        let bodyStart = message.bytes.count
        message.writeBytes(body)
        message.patchUInt32(at: 4, UInt32(message.bytes.count - bodyStart))
        return message.bytes
    }
}
