import Foundation
import XCTest
import VeriCarryTray

/// The responder is the whole decision table of the Linux object: which
/// property a caller sees, which menu item exists, and which click maps to
/// which tray verb. The socket only ships the result.
final class TrayResponderTests: XCTestCase {

    private let plan = TrayPlan(port: 8123)

    func testPropertiesGetAllAnswersTheItemMap() throws {
        let call = try methodCall(
            path: StatusNotifier.itemPath,
            interfaceName: StatusNotifier.propertiesInterface,
            member: "GetAll",
            signature: "s"
        ) { encoder in
            encoder.writeString(StatusNotifier.itemInterface)
        }
        let response = TrayResponder.respond(to: call, plan: plan)
        guard case .reply(let signature, let body) = response else {
            return XCTFail("expected a reply, got \(response)")
        }
        XCTAssertEqual(signature, "a{sv}")
        var reader = DBusWire.Reader(bytes: body)
        let keys = try propertyKeys(&reader)
        XCTAssertTrue(keys.contains("Id"))
        XCTAssertTrue(keys.contains("Menu"))
        XCTAssertTrue(keys.contains("IconPixmap"))
    }

    func testPropertiesGetReturnsOneVariant() throws {
        let call = try methodCall(
            path: StatusNotifier.itemPath,
            interfaceName: StatusNotifier.propertiesInterface,
            member: "Get",
            signature: "ss"
        ) { encoder in
            encoder.writeString(StatusNotifier.itemInterface)
            encoder.writeString("Menu")
        }
        let response = TrayResponder.respond(to: call, plan: plan)
        guard case .reply(let signature, let body) = response else {
            return XCTFail("expected a reply, got \(response)")
        }
        XCTAssertEqual(signature, "v")
        var reader = DBusWire.Reader(bytes: body)
        XCTAssertEqual(try reader.readSignature(), "o")
        XCTAssertEqual(try reader.readString(), "/MenuBar")
    }

    func testUnknownPropertyIsAnError() throws {
        let call = try methodCall(
            path: StatusNotifier.itemPath,
            interfaceName: StatusNotifier.propertiesInterface,
            member: "Get",
            signature: "ss"
        ) { encoder in
            encoder.writeString(StatusNotifier.itemInterface)
            encoder.writeString("NotAProperty")
        }
        guard case .error(let name, _) = TrayResponder.respond(to: call, plan: plan) else {
            return XCTFail("expected an error")
        }
        XCTAssertEqual(name, "org.freedesktop.DBus.Error.UnknownProperty")
    }

    func testGetLayoutAnswersRevisionAndTheSharedMenuTree() throws {
        let call = try methodCall(
            path: StatusNotifier.menuPath,
            interfaceName: StatusNotifier.menuInterface,
            member: "GetLayout",
            signature: "iias"
        ) { encoder in
            encoder.writeInt32(0)
            encoder.writeInt32(-1)
            encoder.writeArray(elementAlignment: 4) { _ in }
        }
        let response = TrayResponder.respond(to: call, plan: plan)
        guard case .reply(let signature, let body) = response else {
            return XCTFail("expected a reply, got \(response)")
        }
        XCTAssertEqual(signature, "u(ia{sv}av)")
        var reader = DBusWire.Reader(bytes: body)
        XCTAssertEqual(try reader.readUInt32(), StatusNotifier.layoutRevision)
        reader.align(8)
        XCTAssertEqual(try reader.readInt32(), 0)
        let keys = try propertyKeys(&reader)
        XCTAssertTrue(keys.contains("children-display"))
        let children = try childIDs(&reader)
        XCTAssertEqual(children.count, 7)
        XCTAssertEqual(children.first, StatusNotifier.statusItemID)
        XCTAssertEqual(children.last, StatusNotifier.quitItemID)
    }

    func testGetGroupPropertiesAnswersRequestedIDs() throws {
        let call = try methodCall(
            path: StatusNotifier.menuPath,
            interfaceName: StatusNotifier.menuInterface,
            member: "GetGroupProperties",
            signature: "aias"
        ) { encoder in
            encoder.writeArray(elementAlignment: 4) { array in
                array.writeInt32(StatusNotifier.copyItemID)
                array.writeInt32(StatusNotifier.quitItemID)
            }
            encoder.writeArray(elementAlignment: 4) { _ in }
        }
        let response = TrayResponder.respond(to: call, plan: plan)
        guard case .reply(let signature, let body) = response else {
            return XCTFail("expected a reply, got \(response)")
        }
        XCTAssertEqual(signature, "a(ia{sv})")
        var reader = DBusWire.Reader(bytes: body)
        let length = Int(try reader.readUInt32())
        reader.align(8)
        let end = reader.offset + length
        var ids: [Int32] = []
        while reader.offset < end {
            reader.align(8)
            ids.append(try reader.readInt32())
            let keys = try propertyKeys(&reader)
            XCTAssertTrue(keys.contains("label"))
        }
        XCTAssertEqual(ids, [StatusNotifier.copyItemID, StatusNotifier.quitItemID])
    }

    func testClickEventMapsToTheSharedTrayVerbs() throws {
        let expectations: [(Int32, TrayAction)] = [
            (StatusNotifier.copyItemID, .copyAddress),
            (StatusNotifier.restartItemID, .restartService),
            (StatusNotifier.settingsItemID, .settings),
            (StatusNotifier.quitItemID, .quit),
        ]
        for (id, expected) in expectations {
            let call = try eventCall(id: id, event: "clicked")
            XCTAssertEqual(TrayResponder.action(for: call), expected)
            guard case .reply(let signature, let body) = TrayResponder.respond(to: call, plan: plan) else {
                return XCTFail("Event should have a void reply")
            }
            XCTAssertEqual(signature, "")
            XCTAssertTrue(body.isEmpty)
        }
        let opened = try eventCall(id: StatusNotifier.copyItemID, event: "opened")
        XCTAssertNil(TrayResponder.action(for: opened))
        let status = try eventCall(id: StatusNotifier.statusItemID, event: "clicked")
        XCTAssertNil(TrayResponder.action(for: status))
    }

    func testUnknownObjectFailsClosed() throws {
        let call = try methodCall(
            path: "/nope",
            interfaceName: "org.example.Thing",
            member: "Do")
        guard case .error(let name, _) = TrayResponder.respond(to: call, plan: plan) else {
            return XCTFail("expected an error")
        }
        XCTAssertEqual(name, "org.freedesktop.DBus.Error.UnknownObject")
    }

    // MARK: - Fixtures

    private func methodCall(
        path: String,
        interfaceName: String,
        member: String,
        signature: String = "",
        body: (inout DBusWire.Encoder) -> Void = { _ in }
    ) throws -> DBusWire.Message {
        let bytes = DBusMessageBuilder.methodCall(
            serial: 1,
            destination: "org.kde.StatusNotifierItem-1-1",
            path: path,
            interfaceName: interfaceName,
            member: member,
            signature: signature,
            body: body)
        return try DBusWire.parse(bytes)
    }

    private func eventCall(id: Int32, event: String) throws -> DBusWire.Message {
        try methodCall(
            path: StatusNotifier.menuPath,
            interfaceName: StatusNotifier.menuInterface,
            member: "Event",
            signature: "isvu"
        ) { encoder in
            encoder.writeInt32(id)
            encoder.writeString(event)
            encoder.writeVariant(signature: "s") { variant in
                variant.writeString("")
            }
            encoder.writeUInt32(0)
        }
    }

    private func propertyKeys(
        _ reader: inout DBusWire.Reader
    ) throws -> Set<String> {
        let length = Int(try reader.readUInt32())
        reader.align(8)
        let end = reader.offset + length
        var keys = Set<String>()
        while reader.offset < end {
            reader.align(8)
            if reader.offset >= end { break }
            keys.insert(try reader.readString())
            let signature = try reader.readSignature()
            try reader.skipValue(signature: signature)
        }
        return keys
    }

    private func childIDs(_ reader: inout DBusWire.Reader) throws -> [Int32] {
        let length = Int(try reader.readUInt32())
        reader.align(1)
        let end = reader.offset + length
        var ids: [Int32] = []
        while reader.offset < end {
            let signature = try reader.readSignature()
            XCTAssertEqual(signature, "(ia{sv}av)")
            reader.align(8)
            ids.append(try reader.readInt32())
            _ = try propertyKeys(&reader)
            let childLength = Int(try reader.readUInt32())
            reader.align(1)
            reader.offset += childLength
        }
        return ids
    }
}
