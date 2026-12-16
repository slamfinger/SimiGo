import Foundation
import XCTest
import VeriCarryTray

/// The Linux item speaks the same TrayPlan as the Windows tray: one address,
/// one menu, the same five verbs. These tests pin the payload the bus sees.
final class StatusNotifierTests: XCTestCase {

    private let plan = TrayPlan(port: 8123)

    func testItemPropertiesExposeThePlanAddressAndMenu() throws {
        let properties = Dictionary(
            uniqueKeysWithValues: StatusNotifier.properties(for: plan))
        XCTAssertEqual(properties["Id"], .string("vericarry"))
        XCTAssertEqual(properties["Title"], .string("VeriCarry — http://127.0.0.1:8123"))
        XCTAssertEqual(properties["Status"], .string("Active"))
        XCTAssertEqual(properties["Menu"], .objectPath("/MenuBar"))
        XCTAssertEqual(properties["ItemIsMenu"], .boolean(true))
        XCTAssertEqual(properties["Category"], .string("ApplicationStatus"))

        guard case .pixmaps(let pixmaps)? = properties["IconPixmap"] else {
            return XCTFail("IconPixmap missing")
        }
        XCTAssertEqual(pixmaps.count, 1)
        XCTAssertEqual(pixmaps[0].width, 22)
        XCTAssertEqual(pixmaps[0].height, 22)
        XCTAssertEqual(pixmaps[0].argb.count, 22 * 22 * 4)
        // The pixmap is not blank: the centre carries the glyph.
        XCTAssertTrue(pixmaps[0].argb.enumerated().contains {
            $0.offset % 4 == 0 && $0.element == 255
        })
    }

    func testEncodedPropertiesDecodeBackToTheSameValues() throws {
        let bytes = StatusNotifier.encodeProperties(
            StatusNotifier.properties(for: plan))
        var reader = DBusWire.Reader(bytes: bytes)
        let properties = try readPropertyMap(&reader)
        XCTAssertEqual(reader.remaining, 0)
        XCTAssertEqual(properties["Id"], .string("vericarry"))
        XCTAssertEqual(properties["Menu"], .objectPath("/MenuBar"))
        XCTAssertEqual(properties["ItemIsMenu"], .boolean(true))
        if case .pixmaps(let count, let width, let height)? = properties["IconPixmap"] {
            XCTAssertEqual(count, 1)
            XCTAssertEqual(width, 22)
            XCTAssertEqual(height, 22)
        } else {
            XCTFail("IconPixmap did not decode as a(iiay)")
        }
    }

    func testMenuTreeMatchesTheSharedShellShape() throws {
        let tree = StatusNotifier.menuTree(for: plan)
        XCTAssertEqual(tree.id, 0)
        XCTAssertEqual(tree.childrenDisplay, "submenu")
        XCTAssertEqual(
            tree.children.map(\.id),
            [
                StatusNotifier.statusItemID,
                StatusNotifier.copySeparatorID,
                StatusNotifier.copyItemID,
                StatusNotifier.restartItemID,
                StatusNotifier.settingsItemID,
                StatusNotifier.quitSeparatorID,
                StatusNotifier.quitItemID,
            ])
        XCTAssertEqual(tree.children[0].label, "VeriCarry — http://127.0.0.1:8123")
        XCTAssertFalse(tree.children[0].enabled)
        XCTAssertEqual(tree.children[2].label, "复制地址")
        XCTAssertEqual(tree.children[3].label, "重启服务")
        XCTAssertEqual(tree.children[4].label, "设置…")
        XCTAssertEqual(tree.children[6].label, "退出")
        XCTAssertEqual(tree.children[1].kind, .separator)
        XCTAssertEqual(tree.children[5].kind, .separator)
    }

    func testEncodedLayoutRoundTripsAsNestedVariants() throws {
        let tree = StatusNotifier.menuTree(for: plan)
        var encoder = DBusWire.Encoder()
        StatusNotifier.encodeLayout(into: &encoder, node: tree)

        var reader = DBusWire.Reader(bytes: encoder.bytes)
        let decoded = try readLayout(&reader)
        XCTAssertEqual(reader.remaining, 0)
        XCTAssertEqual(decoded.id, 0)
        XCTAssertEqual(decoded.children.count, 7)
        XCTAssertEqual(decoded.children.map(\.id), tree.children.map(\.id))
        XCTAssertEqual(decoded.children[0].label, "VeriCarry — http://127.0.0.1:8123")
        XCTAssertEqual(decoded.children[2].label, "复制地址")
        XCTAssertEqual(decoded.children[4].label, "设置…")
    }

    // MARK: - Decoders

    private enum TestValue: Equatable {
        case string(String)
        case objectPath(String)
        case boolean(Bool)
        case int32(Int32)
        case uint32(UInt32)
        case stringArray([String])
        case pixmaps(Int, Int32, Int32)
    }

    private struct DecodedLayout {
        var id: Int32
        var label: String
        var children: [DecodedLayout]
    }

    private func readPropertyMap(
        _ reader: inout DBusWire.Reader
    ) throws -> [String: TestValue] {
        let length = Int(try reader.readUInt32())
        reader.align(8)
        let end = reader.offset + length
        var properties: [String: TestValue] = [:]
        while reader.offset < end {
            reader.align(8)
            if reader.offset >= end { break }
            let key = try reader.readString()
            let signature = try reader.readSignature()
            switch signature {
            case "s":
                properties[key] = .string(try reader.readString())
            case "o":
                properties[key] = .objectPath(try reader.readString())
            case "b":
                properties[key] = .boolean(try reader.readBool())
            case "i":
                properties[key] = .int32(try reader.readInt32())
            case "u":
                properties[key] = .uint32(try reader.readUInt32())
            case "as":
                let arrayLength = Int(try reader.readUInt32())
                reader.align(4)
                let arrayEnd = reader.offset + arrayLength
                var values: [String] = []
                while reader.offset < arrayEnd {
                    values.append(try reader.readString())
                }
                properties[key] = .stringArray(values)
            case "a(iiay)":
                let arrayLength = Int(try reader.readUInt32())
                reader.align(8)
                let arrayEnd = reader.offset + arrayLength
                var count = 0
                var width: Int32 = 0
                var height: Int32 = 0
                while reader.offset < arrayEnd {
                    reader.align(8)
                    width = try reader.readInt32()
                    height = try reader.readInt32()
                    let dataLength = Int(try reader.readUInt32())
                    reader.offset += dataLength
                    count += 1
                }
                properties[key] = .pixmaps(count, width, height)
            default:
                try reader.skipValue(signature: signature)
            }
        }
        return properties
    }

    private func readLayout(
        _ reader: inout DBusWire.Reader
    ) throws -> DecodedLayout {
        reader.align(8)
        let id = try reader.readInt32()
        let properties = try readPropertyMap(&reader)
        let length = Int(try reader.readUInt32())
        reader.align(1)
        let end = reader.offset + length
        var children: [DecodedLayout] = []
        while reader.offset < end {
            let signature = try reader.readSignature()
            XCTAssertEqual(signature, "(ia{sv}av)")
            children.append(try readLayout(&reader))
        }
        let label: String
        if case .string(let value)? = properties["label"] {
            label = value
        } else {
            label = ""
        }
        return DecodedLayout(id: id, label: label, children: children)
    }
}
