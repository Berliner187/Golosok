import CryptoKit
import Foundation

// Independent, read-only verification using the same public key as the app.
func require(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

require(CommandLine.arguments.count == 2, "Usage: swift scripts/release/verify.swift RELEASE_DIR")
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let plist = try Data(contentsOf: root.appendingPathComponent("Info.plist"))
let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
let encodedKey = info?["SUPublicEDKey"] as? String ?? ""
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: encodedKey) ?? Data())
let settings = try String(contentsOf: root.appendingPathComponent("Version.xcconfig"), encoding: .utf8)
func setting(_ name: String) -> String {
    let line = settings.components(separatedBy: .newlines).first { $0.hasPrefix(name + " = ") } ?? ""
    return String(line.dropFirst(name.count + 3))
}
let version = setting("MARKETING_VERSION")
let build = setting("CURRENT_PROJECT_VERSION")
let data = try Data(contentsOf: output.appendingPathComponent("appcast.xml"))
guard let marker = data.range(of: Data("<!-- sparkle-signatures:".utf8), options: .backwards) else {
    require(false, "No Sparkle signature")
    exit(1)
}
let trailer = String(decoding: data[marker.upperBound...], as: UTF8.self)
func attribute(_ name: String) -> String {
    let line = trailer.components(separatedBy: .newlines).first { $0.hasPrefix(name + ": ") } ?? ""
    return String(line.dropFirst(name.count + 2))
}
let signature = Data(base64Encoded: attribute("edSignature")) ?? Data()
let signed = data.prefix(marker.lowerBound)
require(Int(attribute("length")) == signed.count && key.isValidSignature(signature, for: signed), "Invalid feed signature")
let document = try XMLDocument(data: signed, options: .nodeLoadExternalEntitiesNever)
let items = try document.nodes(forXPath: "/rss/channel/item")
require(items.count == 1, "Expected a single full release")
guard let item = items.first as? XMLElement, let enclosure = item.elements(forName: "enclosure").first else {
    exit(1)
}
func field(_ name: String) -> String? { item.elements(forName: "sparkle:" + name).first?.stringValue }
require(field("version") == build && field("shortVersionString") == version, "Version mismatch")
require(field("minimumSystemVersion") == "14.0", "Unexpected minimum macOS")
let name = "Golosok-\(version).dmg"
let url = "https://github.com/Berliner187/Golosok/releases/download/v\(version)/\(name)"
require(enclosure.attribute(forName: "url")?.stringValue == url, "Wrong GitHub URL")
let archive = try Data(contentsOf: output.appendingPathComponent(name), options: .mappedIfSafe)
let digest = Data(base64Encoded: enclosure.attribute(forName: "sparkle:edSignature")?.stringValue ?? "") ?? Data()
require(enclosure.attribute(forName: "length")?.stringValue == String(archive.count), "Wrong file size")
require(key.isValidSignature(digest, for: archive), "Invalid DMG signature")
print("Verified signed feed and \(name), build \(build), \(archive.count) bytes.")
