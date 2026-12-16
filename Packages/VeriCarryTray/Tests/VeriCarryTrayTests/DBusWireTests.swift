import Foundation
import XCTest
import VeriCarryTray

/// The alignment rules are the part of D-Bus that a "just concatenate bytes"
/// encoder gets wrong silently: the bus parses the header, sees a field at the
/// wrong offset, and drops the connection. These tests pin each container.
final class DBusWireTests: XCTestCase {

    func testMethodCallRoundTripsEveryHeaderField() throws {
        let bytes = DBusMessageBuilder.methodCall(
            serial: 7,
            destination: "org.freedesktop.DBus",
            path: "/org/freedesktop/DBus",
            interfaceName: "org.freedesktop.DBus",
            member: "Hello")
        let message = try DBusWire.parse(bytes)

        XCTAssertEqual(message.type, .methodCall)
        XCTAssertEqual(message.serial, 7)
        XCTAssertEqual(message.path, "/org/freedesktop/DBus")
        XCTAssertEqual(message.interfaceName, "org.freedesktop.DBus")
        XCTAssertEqual(message.member, "Hello")
        XCTAssertEqual(message.destination, "org.freedesktop.DBus")
        XCTAssertEqual(message.signature, "")
        XCTAssertTrue(message.body.isEmpty)
        XCTAssertEqual(bytes.count % 8, 0)
    }

    func testBodyIsAlignedToEightAndReadsItsArguments() throws {
        let bytes = DBusMessageBuilder.methodCall(
            serial: 2,
            destination: "org.freedesktop.DBus",
            path: "/org/freedesktop/DBus",
            interfaceName: "org.freedesktop.DBus",
            member: "RequestName",
            signature: "su"
        ) { encoder in
            encoder.writeString("org.kde.StatusNotifierItem-1-1")
            encoder.writeUInt32(0)
        }
        let message = try DBusWire.parse(bytes)
        XCTAssertEqual(message.signature, "su")

        var reader = DBusWire.Reader(
            bytes: message.body, endianness: message.endianness)
        let name = try reader.readString()
        let flags = try reader.readUInt32()
        XCTAssertEqual(name, "org.kde.StatusNotifierItem-1-1")
        XCTAssertEqual(flags, 0)
        XCTAssertEqual(reader.remaining, 0)
    }

    func testArrayLengthExcludesPaddingAfterTheLengthField() throws {
        var encoder = DBusWire.Encoder()
        encoder.writeUInt32(0)
        encoder.writeUInt32(0)
        encoder.writeArray(elementAlignment: 8) { array in
            array.writeUInt64(5)
        }
        let bytes = encoder.bytes

        // Length field lands at offset 8 and counts only the 8-byte element;
        // the 4 bytes of padding before the element are outside that count.
        XCTAssertEqual(readUInt32(bytes, 8), 8)
        XCTAssertEqual(Array(bytes[12..<16]), [0, 0, 0, 0])
        XCTAssertEqual(bytes.count, 24)

        var reader = DBusWire.Reader(bytes: bytes)
        _ = try reader.readUInt32()
        _ = try reader.readUInt32()
        _ = try reader.readUInt32()     // length
        let value = try reader.readUInt64()
        XCTAssertEqual(value, 5)
        XCTAssertEqual(reader.remaining, 0)
    }

    func testVariantWithNestedStructSkipsExactlyItsBytes() throws {
        var encoder = DBusWire.Encoder()
        encoder.writeVariant(signature: "(ia{sv}av)") { variant in
            variant.writeStruct { structEncoder in
                structEncoder.writeInt32(3)
                structEncoder.writeArray(elementAlignment: 8) { map in
                    map.writeDictEntry { entry in
                        entry.writeString("label")
                        entry.writeVariant(signature: "s") { value in
                            value.writeString("复制地址")
                        }
                    }
                }
                structEncoder.writeArray(elementAlignment: 1) { children in
                    children.writeVariant(signature: "(ia{sv}av)") { child in
                        child.writeStruct { node in
                            node.writeInt32(4)
                            node.writeArray(elementAlignment: 8) { _ in }
                            node.writeArray(elementAlignment: 1) { _ in }
                        }
                    }
                }
            }
        }
        encoder.writeString("after")

        var reader = DBusWire.Reader(bytes: encoder.bytes)
        try reader.skipValue(signature: "v")
        XCTAssertEqual(try reader.readString(), "after")
        XCTAssertEqual(reader.remaining, 0)
    }

    func testBigEndianReaderMatchesBigEndianEncoder() throws {
        var encoder = DBusWire.Encoder(endianness: .big)
        encoder.writeUInt32(0x01020304)
        encoder.writeString("ok")
        XCTAssertEqual(Array(encoder.bytes.prefix(4)), [1, 2, 3, 4])

        var reader = DBusWire.Reader(bytes: encoder.bytes, endianness: .big)
        XCTAssertEqual(try reader.readUInt32(), 0x01020304)
        XCTAssertEqual(try reader.readString(), "ok")
    }

    func testMethodReturnAndErrorCarryReplySerialAndSignature() throws {
        var body = DBusWire.Encoder()
        body.writeString(":1.42")
        let returnBytes = DBusMessageBuilder.methodReturn(
            serial: 10,
            replySerial: 9,
            destination: ":1.7",
            signature: "s",
            body: body.bytes)
        let returnMessage = try DBusWire.parse(returnBytes)
        XCTAssertEqual(returnMessage.type, .methodReturn)
        XCTAssertEqual(returnMessage.replySerial, 9)
        XCTAssertEqual(returnMessage.destination, ":1.7")
        XCTAssertEqual(returnMessage.signature, "s")

        let errorBytes = DBusMessageBuilder.error(
            serial: 11,
            replySerial: 9,
            destination: ":1.7",
            name: "org.freedesktop.DBus.Error.UnknownMethod",
            message: "no such method")
        let errorMessage = try DBusWire.parse(errorBytes)
        XCTAssertEqual(errorMessage.type, .error)
        XCTAssertEqual(errorMessage.replySerial, 9)
        XCTAssertEqual(
            errorMessage.errorName, "org.freedesktop.DBus.Error.UnknownMethod")
        XCTAssertEqual(errorMessage.signature, "s")
        var reader = DBusWire.Reader(
            bytes: errorMessage.body, endianness: errorMessage.endianness)
        XCTAssertEqual(try reader.readString(), "no such method")
    }

    // MARK: - Helpers

    private func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
