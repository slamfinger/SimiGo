import Foundation

public enum TrayResponse: Equatable {
    case reply(signature: String, body: [UInt8])
    case error(name: String, text: String)
}

/// Answers the method calls a StatusNotifier host makes, as data. The socket
/// adapter only sends what comes back; every decision about properties, the
/// menu layout, and which click means what is pinned by unit tests.
public enum TrayResponder {

    public static func respond(
        to message: DBusWire.Message, plan: TrayPlan
    ) -> TrayResponse {
        guard message.type == .methodCall else {
            return .error(
                name: "org.freedesktop.DBus.Error.NotSupported",
                text: "reply sent to a non-call message")
        }
        let path = message.path ?? ""
        let interfaceName = message.interfaceName ?? ""
        let member = message.member ?? ""
        switch path {
        case StatusNotifier.itemPath:
            return respondItem(
                interfaceName: interfaceName, member: member,
                message: message, plan: plan)
        case StatusNotifier.menuPath:
            return respondMenu(
                interfaceName: interfaceName, member: member,
                message: message, plan: plan)
        default:
            return .error(
                name: "org.freedesktop.DBus.Error.UnknownObject",
                text: "no object at \(path)")
        }
    }

    /// The menu click, if this message is one. `Event` with `clicked` is what
    /// DBusMenu hosts send when the operator picks an item.
    public static func action(for message: DBusWire.Message) -> TrayAction? {
        guard message.type == .methodCall,
              message.path == StatusNotifier.menuPath,
              message.interfaceName == StatusNotifier.menuInterface,
              message.member == "Event"
        else { return nil }
        var reader = DBusWire.Reader(
            bytes: message.body, endianness: message.endianness)
        guard let id = try? reader.readInt32(),
              let event = try? reader.readString(), event == "clicked"
        else { return nil }
        switch id {
        case StatusNotifier.copyItemID: return .copyAddress
        case StatusNotifier.restartItemID: return .restartService
        case StatusNotifier.settingsItemID: return .settings
        case StatusNotifier.quitItemID: return .quit
        default: return nil
        }
    }

    // MARK: - Item object

    private static func respondItem(
        interfaceName: String, member: String,
        message: DBusWire.Message, plan: TrayPlan
    ) -> TrayResponse {
        let properties = StatusNotifier.properties(for: plan)
        if interfaceName == StatusNotifier.propertiesInterface {
            switch member {
            case "GetAll":
                return .reply(
                    signature: "a{sv}",
                    body: StatusNotifier.encodeProperties(properties))
            case "Get":
                var reader = DBusWire.Reader(
                    bytes: message.body, endianness: message.endianness)
                guard (try? reader.readString()) != nil,
                      let name = try? reader.readString()
                else {
                    return .error(
                        name: "org.freedesktop.DBus.Error.InvalidArgs",
                        text: "Properties.Get takes two strings")
                }
                guard let value = properties.first(where: { $0.0 == name })?.1 else {
                    return .error(
                        name: "org.freedesktop.DBus.Error.UnknownProperty",
                        text: name)
                }
                return .reply(
                    signature: "v",
                    body: StatusNotifier.encodeVariant(value))
            default:
                return .error(
                    name: "org.freedesktop.DBus.Error.UnknownMethod",
                    text: "\(interfaceName).\(member)")
            }
        }
        if interfaceName == StatusNotifier.itemInterface
            || interfaceName == StatusNotifier.legacyItemInterface
        {
            switch member {
            case "Activate", "SecondaryActivate", "ContextMenu", "Scroll",
                 "ProvideXdgActivationToken", "XAyatanaSecondaryActivate":
                return .reply(signature: "", body: [])
            default:
                return .error(
                    name: "org.freedesktop.DBus.Error.UnknownMethod",
                    text: "\(interfaceName).\(member)")
            }
        }
        if interfaceName == StatusNotifier.introspectInterface, member == "Introspect" {
            var encoder = DBusWire.Encoder()
            encoder.writeString(StatusNotifier.itemIntrospectionXML())
            return .reply(signature: "s", body: encoder.bytes)
        }
        return .error(
            name: "org.freedesktop.DBus.Error.UnknownInterface",
            text: interfaceName)
    }

    // MARK: - Menu object

    private static func respondMenu(
        interfaceName: String, member: String,
        message: DBusWire.Message, plan: TrayPlan
    ) -> TrayResponse {
        let tree = StatusNotifier.menuTree(for: plan)
        if interfaceName == StatusNotifier.propertiesInterface {
            let properties = StatusNotifier.menuProperties()
            switch member {
            case "GetAll":
                return .reply(
                    signature: "a{sv}",
                    body: StatusNotifier.encodeProperties(properties))
            case "Get":
                var reader = DBusWire.Reader(
                    bytes: message.body, endianness: message.endianness)
                guard (try? reader.readString()) != nil,
                      let name = try? reader.readString()
                else {
                    return .error(
                        name: "org.freedesktop.DBus.Error.InvalidArgs",
                        text: "Properties.Get takes two strings")
                }
                guard let value = properties.first(where: { $0.0 == name })?.1 else {
                    return .error(
                        name: "org.freedesktop.DBus.Error.UnknownProperty",
                        text: name)
                }
                return .reply(
                    signature: "v",
                    body: StatusNotifier.encodeVariant(value))
            default:
                return .error(
                    name: "org.freedesktop.DBus.Error.UnknownMethod",
                    text: "\(interfaceName).\(member)")
            }
        }
        if interfaceName == StatusNotifier.introspectInterface, member == "Introspect" {
            var encoder = DBusWire.Encoder()
            encoder.writeString(StatusNotifier.menuIntrospectionXML())
            return .reply(signature: "s", body: encoder.bytes)
        }
        guard interfaceName == StatusNotifier.menuInterface else {
            return .error(
                name: "org.freedesktop.DBus.Error.UnknownInterface",
                text: interfaceName)
        }
        switch member {
        case "GetLayout":
            return getLayout(message: message, tree: tree)
        case "GetGroupProperties":
            return getGroupProperties(message: message, tree: tree)
        case "GetProperty":
            return getProperty(message: message, tree: tree)
        case "Event":
            // The state change is the action; the call itself has no body.
            return .reply(signature: "", body: [])
        case "EventGroup":
            var encoder = DBusWire.Encoder()
            encoder.writeArray(elementAlignment: 4) { _ in }
            return .reply(signature: "ai", body: encoder.bytes)
        case "AboutToShow":
            var encoder = DBusWire.Encoder()
            encoder.writeBool(true)
            return .reply(signature: "b", body: encoder.bytes)
        case "AboutToShowGroup":
            var encoder = DBusWire.Encoder()
            encoder.writeStruct { structEncoder in
                structEncoder.writeArray(elementAlignment: 4) { _ in }
                structEncoder.writeArray(elementAlignment: 4) { _ in }
            }
            return .reply(signature: "(aiai)", body: encoder.bytes)
        default:
            return .error(
                name: "org.freedesktop.DBus.Error.UnknownMethod",
                text: "\(interfaceName).\(member)")
        }
    }

    private static func getLayout(
        message: DBusWire.Message, tree: StatusNotifier.MenuNode
    ) -> TrayResponse {
        var reader = DBusWire.Reader(
            bytes: message.body, endianness: message.endianness)
        let parentID = (try? reader.readInt32()) ?? 0
        let selected = parentID == 0
            ? tree
            : (StatusNotifier.findNode(id: parentID, in: tree) ?? tree)
        var encoder = DBusWire.Encoder()
        encoder.writeUInt32(StatusNotifier.layoutRevision)
        StatusNotifier.encodeLayout(into: &encoder, node: selected)
        return .reply(signature: "u(ia{sv}av)", body: encoder.bytes)
    }

    private static func getGroupProperties(
        message: DBusWire.Message, tree: StatusNotifier.MenuNode
    ) -> TrayResponse {
        var reader = DBusWire.Reader(
            bytes: message.body, endianness: message.endianness)
        let ids = readInt32Array(&reader)
        let nodes: [StatusNotifier.MenuNode]
        if ids.isEmpty {
            nodes = StatusNotifier.allNodes(tree)
        } else {
            nodes = ids.compactMap { StatusNotifier.findNode(id: $0, in: tree) }
        }
        var encoder = DBusWire.Encoder()
        encoder.writeArray(elementAlignment: 8) { array in
            for node in nodes {
                array.writeStruct { item in
                    item.writeInt32(node.id)
                    StatusNotifier.encodePropertyMap(
                        StatusNotifier.nodeProperties(node), into: &item)
                }
            }
        }
        return .reply(signature: "a(ia{sv})", body: encoder.bytes)
    }

    private static func getProperty(
        message: DBusWire.Message, tree: StatusNotifier.MenuNode
    ) -> TrayResponse {
        var reader = DBusWire.Reader(
            bytes: message.body, endianness: message.endianness)
        guard let id = try? reader.readInt32(),
              let name = try? reader.readString()
        else {
            return .error(
                name: "org.freedesktop.DBus.Error.InvalidArgs",
                text: "GetProperty takes an id and a name")
        }
        guard let node = StatusNotifier.findNode(id: id, in: tree),
              let value = StatusNotifier.nodeProperties(node)
                .first(where: { $0.0 == name })?.1
        else {
            return .error(
                name: "org.freedesktop.DBus.Error.UnknownProperty",
                text: "\(id).\(name)")
        }
        return .reply(signature: "v", body: StatusNotifier.encodeVariant(value))
    }

    private static func readInt32Array(_ reader: inout DBusWire.Reader) -> [Int32] {
        guard let length = try? reader.readUInt32() else { return [] }
        reader.align(4)
        let end = reader.offset + Int(length)
        var values: [Int32] = []
        while reader.offset < end, let value = try? reader.readInt32() {
            values.append(value)
        }
        return values
    }
}
