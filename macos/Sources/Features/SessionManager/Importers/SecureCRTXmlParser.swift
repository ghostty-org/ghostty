import Foundation

/// Streaming parser for SecureCRT `Tools -> Export Settings...` XML files (`<VanDyke version="3.0">`).
struct SecureCRTXmlParser {
    static func parseFile(at url: URL) throws -> SecureCRTImportBundle {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SecureCRTImportError.sourceNotFound(url)
        }
        let data = try Data(contentsOf: url)
        return try parseData(data, sourceURL: url)
    }

    static func parseData(_ data: Data, sourceURL: URL = URL(fileURLWithPath: "export.xml")) throws -> SecureCRTImportBundle {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            let msg = parser.parserError?.localizedDescription ?? "Unknown XML parse error"
            throw SecureCRTImportError.invalidXML(msg)
        }

        var bundle = SecureCRTImportBundle(sourceKind: .xmlFile(sourceURL))

        if let sessionsNode = delegate.root.children.first(where: { $0.name == "Sessions" }) {
            for child in sessionsNode.children {
                if child.name.caseInsensitiveCompare("Default") == .orderedSame {
                    bundle.defaultFields = child.fields
                } else {
                    bundle.rootEntries.append(contentsOf: convert(node: child, prefix: ""))
                }
            }
        }

        if let firewallsNode = delegate.root.children.first(where: { $0.name == "Firewalls" }) {
            for child in firewallsNode.children {
                if child.name.caseInsensitiveCompare("Default") == .orderedSame { continue }
                bundle.firewalls[child.name] = child.fields
            }
        }

        return bundle
    }

    private static func convert(node: XMLKeyNode, prefix: String) -> [SecureCRTRawNode] {
        let relPath = prefix.isEmpty ? node.name : "\(prefix)/\(node.name)"
        let hasSessionMarkers = node.fields.strings["Hostname"] != nil || node.fields.strings["Protocol Name"] != nil

        if node.children.isEmpty {
            // Leaf key inside Sessions: treat as session if it has any field.
            if hasSessionMarkers || !node.fields.strings.isEmpty || !node.fields.dwords.isEmpty {
                return [.session(name: node.name, relativePath: relPath, fields: node.fields)]
            }
            return []
        } else {
            var childNodes: [SecureCRTRawNode] = []
            for child in node.children {
                childNodes.append(contentsOf: convert(node: child, prefix: relPath))
            }
            var output: [SecureCRTRawNode] = []
            if !childNodes.isEmpty {
                output.append(.folder(name: node.name, relativePath: relPath, children: childNodes))
            }
            if hasSessionMarkers {
                output.append(.session(name: node.name, relativePath: relPath, fields: node.fields))
            }
            return output
        }
    }

    private final class XMLKeyNode {
        let name: String
        var fields = SecureCRTRawFields()
        var children: [XMLKeyNode] = []

        init(name: String) {
            self.name = name
        }
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        let root = XMLKeyNode(name: "Root")
        private var keyStack: [XMLKeyNode] = []
        private var currentElement: String?
        private var currentFieldName: String?
        private var currentArrayName: String?
        private var currentArrayItems: [String] = []
        private var currentText = ""

        override init() {
            super.init()
            keyStack = [root]
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let lower = elementName.lowercased()
            currentText = ""

            if lower == "key" {
                let name = attributeDict["name"] ?? ""
                let node = XMLKeyNode(name: name)
                keyStack.last?.children.append(node)
                keyStack.append(node)
                return
            }

            if lower == "array" {
                currentArrayName = attributeDict["name"]
                currentArrayItems = []
                return
            }

            if lower == "string" || lower == "dword" || lower == "item" {
                currentElement = lower
                currentFieldName = attributeDict["name"]
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            currentText += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let lower = elementName.lowercased()

            if lower == "key" {
                if keyStack.count > 1 {
                    keyStack.removeLast()
                }
                return
            }

            if lower == "array" {
                if let arrayName = currentArrayName {
                    keyStack.last?.fields.arrays[arrayName] = currentArrayItems
                }
                currentArrayName = nil
                currentArrayItems = []
                return
            }

            if currentArrayName != nil && (lower == "string" || lower == "item") {
                let trimmed = currentText.trimmingCharacters(in: .newlines)
                if !trimmed.isEmpty {
                    currentArrayItems.append(trimmed)
                }
                currentElement = nil
                currentFieldName = nil
                currentText = ""
                return
            }

            guard let currentKey = keyStack.last, let fieldName = currentFieldName else {
                currentElement = nil
                currentText = ""
                return
            }

            switch lower {
            case "string":
                currentKey.fields.strings[fieldName] = currentText
            case "dword":
                let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.lowercased().hasPrefix("0x"),
                   let value = UInt32(trimmed.dropFirst(2), radix: 16) {
                    currentKey.fields.dwords[fieldName] = value
                } else if let value = UInt32(trimmed, radix: 10) {
                    currentKey.fields.dwords[fieldName] = value
                } else if let value = UInt32(trimmed, radix: 16) {
                    currentKey.fields.dwords[fieldName] = value
                }
            default:
                break
            }

            currentElement = nil
            currentFieldName = nil
            currentText = ""
        }
    }
}
