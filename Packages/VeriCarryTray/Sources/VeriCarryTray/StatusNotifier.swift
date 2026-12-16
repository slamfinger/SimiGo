import Foundation

/// What a tray menu click asks the platform shell to do. The menu is the same
/// shape as the macOS menu bar app and the Windows tray; only the adapter that
/// draws it differs.
public enum TrayAction: Equatable, Sendable {
    case copyAddress
    case restartService
    case settings
    case quit
}

public struct Pixmap: Equatable, Sendable {
    public let width: Int32
    public let height: Int32
    /// ARGB32 in network byte order, as StatusNotifierItem specifies.
    public let argb: [UInt8]

    public init(width: Int32, height: Int32, argb: [UInt8]) {
        self.width = width
        self.height = height
        self.argb = argb
    }
}

/// The D-Bus property values the item and menu expose. Each case carries the
/// signature D-Bus needs for a variant, so the output is one mapping from
/// value to wire form.
public enum PropertyValue: Equatable, Sendable {
    case string(String)
    case objectPath(String)
    case boolean(Bool)
    case int32(Int32)
    case uint32(UInt32)
    case stringArray([String])
    case pixmaps([Pixmap])

    public var signature: String {
        switch self {
        case .string: return "s"
        case .objectPath: return "o"
        case .boolean: return "b"
        case .int32: return "i"
        case .uint32: return "u"
        case .stringArray: return "as"
        case .pixmaps: return "a(iiay)"
        }
    }

    public func encode(into encoder: inout DBusWire.Encoder) {
        switch self {
        case .string(let value):
            encoder.writeString(value)
        case .objectPath(let value):
            encoder.writeObjectPath(value)
        case .boolean(let value):
            encoder.writeBool(value)
        case .int32(let value):
            encoder.writeInt32(value)
        case .uint32(let value):
            encoder.writeUInt32(value)
        case .stringArray(let values):
            encoder.writeArray(elementAlignment: 4) { array in
                for value in values {
                    array.writeString(value)
                }
            }
        case .pixmaps(let values):
            encoder.writeArray(elementAlignment: 8) { array in
                for pixmap in values {
                    array.writeStruct { item in
                        item.writeInt32(pixmap.width)
                        item.writeInt32(pixmap.height)
                        item.writeArray(elementAlignment: 1) { data in
                            data.writeBytes(pixmap.argb)
                        }
                    }
                }
            }
        }
    }
}

/// The Linux shell's StatusNotifierItem and DBusMenu payloads. This is the
/// platform-neutral half: the same `TrayPlan` the Windows tray consumes, the
/// same items, encoded once so the message loop only dispatches.
public enum StatusNotifier {
    public static let itemInterface = "org.kde.StatusNotifierItem"
    public static let legacyItemInterface = "org.freedesktop.StatusNotifierItem"
    public static let watcherName = "org.kde.StatusNotifierWatcher"
    public static let legacyWatcherName = "org.freedesktop.StatusNotifierWatcher"
    public static let watcherPath = "/StatusNotifierWatcher"
    public static let menuInterface = "com.canonical.dbusmenu"
    public static let propertiesInterface = "org.freedesktop.DBus.Properties"
    public static let introspectInterface = "org.freedesktop.DBus.Introspectable"
    public static let itemPath = "/StatusNotifierItem"
    public static let menuPath = "/MenuBar"

    public static let statusItemID: Int32 = 1
    public static let copySeparatorID: Int32 = 2
    public static let copyItemID: Int32 = 3
    public static let restartItemID: Int32 = 4
    public static let settingsItemID: Int32 = 5
    public static let quitSeparatorID: Int32 = 6
    public static let quitItemID: Int32 = 7
    public static let layoutRevision: UInt32 = 1

    public static func serviceName(pid: Int32) -> String {
        "\(itemInterface)-\(pid)-1"
    }

    // MARK: - Item properties

    public static func properties(for plan: TrayPlan) -> [(String, PropertyValue)] {
        [
            ("Category", .string("ApplicationStatus")),
            ("Id", .string("vericarry")),
            ("Title", .string("VeriCarry — \(plan.baseURL)")),
            ("Status", .string("Active")),
            ("WindowId", .int32(0)),
            ("IconName", .string("")),
            ("IconPixmap", .pixmaps([iconPixmap()])),
            ("OverlayIconName", .string("")),
            ("AttentionIconName", .string("")),
            ("AttentionMovieName", .string("")),
            ("ItemIsMenu", .boolean(true)),
            ("Menu", .objectPath(menuPath)),
        ]
    }

    public static func menuProperties() -> [(String, PropertyValue)] {
        [
            ("Version", .uint32(3)),
            ("TextDirection", .string("ltr")),
            ("Status", .string("normal")),
            ("IconThemePath", .stringArray([])),
        ]
    }

    // MARK: - Menu layout

    public struct MenuNode: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case standard
            case separator
        }

        public let id: Int32
        public let label: String
        public let enabled: Bool
        public let kind: Kind
        public let childrenDisplay: String?
        public let children: [MenuNode]

        public init(
            id: Int32,
            label: String = "",
            enabled: Bool = true,
            kind: Kind = .standard,
            childrenDisplay: String? = nil,
            children: [MenuNode] = []
        ) {
            self.id = id
            self.label = label
            self.enabled = enabled
            self.kind = kind
            self.childrenDisplay = childrenDisplay
            self.children = children
        }
    }

    public static func menuTree(for plan: TrayPlan) -> MenuNode {
        MenuNode(
            id: 0,
            childrenDisplay: "submenu",
            children: [
                MenuNode(
                    id: statusItemID,
                    label: "VeriCarry — \(plan.baseURL)",
                    enabled: false),
                MenuNode(id: copySeparatorID, kind: .separator),
                MenuNode(id: copyItemID, label: "复制地址"),
                MenuNode(id: restartItemID, label: "重启服务"),
                MenuNode(id: settingsItemID, label: "设置…"),
                MenuNode(id: quitSeparatorID, kind: .separator),
                MenuNode(id: quitItemID, label: "退出"),
            ])
    }

    public static func nodeProperties(_ node: MenuNode) -> [(String, PropertyValue)] {
        switch node.kind {
        case .separator:
            return [
                ("type", .string("separator")),
                ("visible", .boolean(true)),
            ]
        case .standard:
            var properties: [(String, PropertyValue)] = [
                ("label", .string(node.label)),
                ("enabled", .boolean(node.enabled)),
                ("visible", .boolean(true)),
                ("type", .string("standard")),
            ]
            if let childrenDisplay = node.childrenDisplay {
                properties.append(("children-display", .string(childrenDisplay)))
            }
            return properties
        }
    }

    // MARK: - Wire encoding

    public static func encodeProperties(
        _ properties: [(String, PropertyValue)]
    ) -> [UInt8] {
        var encoder = DBusWire.Encoder()
        encodePropertyMap(properties, into: &encoder)
        return encoder.bytes
    }

    public static func encodeVariant(_ value: PropertyValue) -> [UInt8] {
        var encoder = DBusWire.Encoder()
        encoder.writeVariant(signature: value.signature) { variant in
            value.encode(into: &variant)
        }
        return encoder.bytes
    }

    public static func encodePropertyMap(
        _ properties: [(String, PropertyValue)],
        into encoder: inout DBusWire.Encoder
    ) {
        encoder.writeArray(elementAlignment: 8) { array in
            for (key, value) in properties {
                array.writeDictEntry { entry in
                    entry.writeString(key)
                    entry.writeVariant(signature: value.signature) { variant in
                        value.encode(into: &variant)
                    }
                }
            }
        }
    }

    /// A `(ia{sv}av)` layout node. Children are variants, each holding another
    /// layout node — the recursion DBusMenu expects.
    public static func encodeLayout(into encoder: inout DBusWire.Encoder, node: MenuNode) {
        encoder.writeStruct { structEncoder in
            structEncoder.writeInt32(node.id)
            encodePropertyMap(nodeProperties(node), into: &structEncoder)
            structEncoder.writeArray(elementAlignment: 1) { children in
                for child in node.children {
                    children.writeVariant(signature: "(ia{sv}av)") { variant in
                        encodeLayout(into: &variant, node: child)
                    }
                }
            }
        }
    }

    public static func findNode(id: Int32, in node: MenuNode) -> MenuNode? {
        if node.id == id { return node }
        for child in node.children {
            if let found = findNode(id: id, in: child) { return found }
        }
        return nil
    }

    public static func allNodes(_ node: MenuNode) -> [MenuNode] {
        var nodes = [node]
        for child in node.children {
            nodes.append(contentsOf: allNodes(child))
        }
        return nodes
    }

    // MARK: - Icon

    /// A 22×22 ARGB32 circle with an "S" cut into it. A real pixmap rather
    /// than an icon-theme name, so the package carries no theme files and the
    /// item still has an icon on a bare desktop.
    public static func iconPixmap(size: Int = 22) -> Pixmap {
        let glyph: [[UInt8]] = [
            [0, 1, 1, 1, 0],
            [1, 0, 0, 0, 1],
            [1, 0, 0, 0, 0],
            [0, 1, 1, 1, 0],
            [0, 0, 0, 0, 1],
            [1, 0, 0, 0, 1],
            [0, 1, 1, 1, 0],
        ]
        let glyphWidth = 5 * 2
        let glyphHeight = 7 * 2
        let glyphX = (size - glyphWidth) / 2
        let glyphY = (size - glyphHeight) / 2
        let center = Double(size - 1) / 2.0
        let radius = Double(size) / 2.0 - 0.5

        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let dx = Double(x) - center
                let dy = Double(y) - center
                var alpha: UInt8 = 0
                var red: UInt8 = 0
                var green: UInt8 = 0
                var blue: UInt8 = 0
                if dx * dx + dy * dy <= radius * radius {
                    alpha = 255
                    red = 31
                    green = 78
                    blue = 121
                }
                let gx = (x - glyphX) / 2
                let gy = (y - glyphY) / 2
                if x >= glyphX, x < glyphX + glyphWidth,
                   y >= glyphY, y < glyphY + glyphHeight,
                   glyph[gy][gx] == 1 {
                    alpha = 255
                    red = 255
                    green = 255
                    blue = 255
                }
                let offset = (y * size + x) * 4
                bytes[offset] = alpha
                bytes[offset + 1] = red
                bytes[offset + 2] = green
                bytes[offset + 3] = blue
            }
        }
        return Pixmap(width: Int32(size), height: Int32(size), argb: bytes)
    }

    // MARK: - Introspection

    public static func itemIntrospectionXML() -> String {
        """
        <!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" \
        "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
        <node>
          <interface name="\(itemInterface)">
            <property name="Category" type="s" access="read"/>
            <property name="Id" type="s" access="read"/>
            <property name="Title" type="s" access="read"/>
            <property name="Status" type="s" access="read"/>
            <property name="WindowId" type="i" access="read"/>
            <property name="IconName" type="s" access="read"/>
            <property name="IconPixmap" type="a(iiay)" access="read"/>
            <property name="ItemIsMenu" type="b" access="read"/>
            <property name="Menu" type="o" access="read"/>
            <method name="Activate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
            <method name="SecondaryActivate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
            <method name="ContextMenu"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
            <method name="Scroll"><arg name="delta" type="i" direction="in"/><arg name="orientation" type="s" direction="in"/></method>
          </interface>
          <interface name="\(propertiesInterface)">
            <method name="Get"><arg name="interface_name" type="s" direction="in"/><arg name="property_name" type="s" direction="in"/><arg name="value" type="v" direction="out"/></method>
            <method name="GetAll"><arg name="interface_name" type="s" direction="in"/><arg name="properties" type="a{sv}" direction="out"/></method>
          </interface>
          <interface name="\(introspectInterface)">
            <method name="Introspect"><arg name="xml_data" type="s" direction="out"/></method>
          </interface>
        </node>
        """
    }

    public static func menuIntrospectionXML() -> String {
        """
        <!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" \
        "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
        <node>
          <interface name="\(menuInterface)">
            <property name="Version" type="u" access="read"/>
            <property name="TextDirection" type="s" access="read"/>
            <property name="Status" type="s" access="read"/>
            <property name="IconThemePath" type="as" access="read"/>
            <method name="GetLayout">
              <arg name="parentId" type="i" direction="in"/>
              <arg name="recursionDepth" type="i" direction="in"/>
              <arg name="propertyNames" type="as" direction="in"/>
              <arg name="revision" type="u" direction="out"/>
              <arg name="layout" type="(ia{sv}av)" direction="out"/>
            </method>
            <method name="GetGroupProperties">
              <arg name="ids" type="ai" direction="in"/>
              <arg name="propertyNames" type="as" direction="in"/>
              <arg name="properties" type="a(ia{sv})" direction="out"/>
            </method>
            <method name="GetProperty">
              <arg name="id" type="i" direction="in"/>
              <arg name="name" type="s" direction="in"/>
              <arg name="value" type="v" direction="out"/>
            </method>
            <method name="Event">
              <arg name="id" type="i" direction="in"/>
              <arg name="eventId" type="s" direction="in"/>
              <arg name="data" type="v" direction="in"/>
              <arg name="timestamp" type="u" direction="in"/>
            </method>
            <method name="EventGroup">
              <arg name="events" type="a(isvu)" direction="in"/>
              <arg name="idErrors" type="ai" direction="out"/>
            </method>
            <method name="AboutToShow">
              <arg name="id" type="i" direction="in"/>
              <arg name="needUpdate" type="b" direction="out"/>
            </method>
            <method name="AboutToShowGroup">
              <arg name="ids" type="ai" direction="in"/>
              <arg name="updatesNeeded" type="ai" direction="out"/>
              <arg name="idErrors" type="ai" direction="out"/>
            </method>
          </interface>
          <interface name="\(propertiesInterface)">
            <method name="Get"><arg name="interface_name" type="s" direction="in"/><arg name="property_name" type="s" direction="in"/><arg name="value" type="v" direction="out"/></method>
            <method name="GetAll"><arg name="interface_name" type="s" direction="in"/><arg name="properties" type="a{sv}" direction="out"/></method>
          </interface>
          <interface name="\(introspectInterface)">
            <method name="Introspect"><arg name="xml_data" type="s" direction="out"/></method>
          </interface>
        </node>
        """
    }
}
