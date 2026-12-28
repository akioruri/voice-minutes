import Foundation
import Security

enum CloudEntitlements {
    /// CloudKit selects the database environment from the signed app, never a user preference.
    static func supportsSync(in environment: String) -> Bool {
        environment == "Development" || environment == "Production"
    }

    /// Debug and TestFlight share a sandbox on macOS. Never share a database or engine token.
    static let libraryEnvironment: String = {
        let key = "com.apple.developer.icloud-container-environment"
        #if os(macOS)
        if let task = SecTaskCreateFromSelf(nil),
           let value = SecTaskCopyValueForEntitlement(task, key as CFString, nil) as? String,
           supportsSync(in: value) { return value }
        #elseif !targetEnvironment(simulator)
        if let value = codeSignatureEntitlements()?[key] as? String,
           supportsSync(in: value) { return value }
        #endif
        #if DEBUG || targetEnvironment(simulator)
        return "Development"
        #else
        return "Local"
        #endif
    }()

    // A Debug build and TestFlight can see the same UserDefaults domain on Mac.
    static let syncEnabledKey = "library.\(libraryEnvironment).syncEnabled"
    static let uploadAudioKey = "library.\(libraryEnvironment).uploadAudio"
    static let autoDownloadKey = "library.\(libraryEnvironment).autoDownload"
    static let optimizeKey = "library.\(libraryEnvironment).optimize"
    static var activeAccountKey: String { "library.\(libraryEnvironment).activeAccount" }
    static var primaryAccountKey: String { "library.\(libraryEnvironment).primaryAccount" }

    /// KVS has its own entitlement and does not follow the CloudKit environment.
    /// Do not initialize the shared store for builds without that capability.
    static var hasSettingsMirror: Bool {
        let key = "com.apple.developer.ubiquity-kvstore-identifier"
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let identifier = SecTaskCopyValueForEntitlement(task, key as CFString, nil) as? String
        return identifier?.isEmpty == false
        #elseif targetEnvironment(simulator)
        return false
        #else
        return (codeSignatureEntitlements()?[key] as? String)?.isEmpty == false
        #endif
    }

    /// Gates container construction on a real entitlement check, keeping the
    /// app fully functional (sync reported unavailable) without iCloud.
    /// `CKContainer(identifier:)` traps without the entitlement, so it must
    /// never be constructed unconditionally. The trace explains exactly which
    /// step failed when a device build reports sync unavailable.
    static func probe(containerIdentifier: String) -> (containers: [String], trace: String) {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let identifiers = SecTaskCopyValueForEntitlement(
                  task,
                  "com.apple.developer.icloud-container-identifiers" as CFString,
                  nil
              ) as? [String] else {
            return ([], "SecTask entitlement read failed")
        }
        return (identifiers, "SecTask ok")
        #elseif targetEnvironment(simulator)
        // Simulator builds carry no provisioning profile; the iCloud
        // entitlement comes from the signing entitlements file, so trust
        // the configured container.
        return ([containerIdentifier], "simulator")
        #else
        // iOS / visionOS device: App Store / TestFlight re-signing strips
        // embedded.mobileprovision, so the authoritative entitlement source
        // is the executable's own code signature. Development builds also
        // carry a provisioning profile; keep it as a fallback.
        if let entitlements = codeSignatureEntitlements(),
           let identifiers = entitlements[
               "com.apple.developer.icloud-container-identifiers"
           ] as? [String] {
            return (identifiers, "code signature ok")
        }
        guard let url = Bundle.main.url(
                  forResource: "embedded",
                  withExtension: "mobileprovision"
              ) else {
            return ([], "no entitlements in code signature; profile missing")
        }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else {
            return ([], "profile plist payload not found")
        }
        let plistText = String(text[start.lowerBound..<end.upperBound])
        guard let plistData = plistText.data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(
                  from: plistData,
                  format: nil
              ) as? [String: Any] else {
            return ([], "profile plist parse failed")
        }
        guard let entitlements = plist["Entitlements"] as? [String: Any],
              let identifiers = entitlements[
                  "com.apple.developer.icloud-container-identifiers"
              ] as? [String] else {
            return ([], "profile lacks icloud-container-identifiers")
        }
        return (identifiers, "profile ok")
        #endif
    }

    #if !os(macOS) && !targetEnvironment(simulator)
    /// Reads the entitlements embedded in the executable's code signature
    /// (LC_CODE_SIGNATURE → entitlements blob). Unlike the provisioning
    /// profile, this survives App Store / TestFlight re-signing.
    private static func codeSignatureEntitlements() -> [String: Any]? {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return data.withUnsafeBytes { raw -> [String: Any]? in
            func le32(_ offset: Int) -> UInt32 {
                UInt32(
                    littleEndian: raw.loadUnaligned(
                        fromByteOffset: offset, as: UInt32.self
                    )
                )
            }
            func be32(_ offset: Int) -> UInt32 {
                UInt32(
                    bigEndian: raw.loadUnaligned(
                        fromByteOffset: offset, as: UInt32.self
                    )
                )
            }
            guard raw.count > 32 else {
                return nil
            }
            var imageStart = 0
            let magic = le32(0)
            if magic == 0xFEEDFACF { // MH_MAGIC_64
                imageStart = 0
            } else if magic == 0xBEBAFECA || magic == 0xCAFEBABE {
                // Fat binary: locate the arm64 slice.
                let count = Int(be32(4))
                var found = false
                for i in 0..<count {
                    let entry = 8 + i * 20
                    guard entry + 20 <= raw.count else {
                        break
                    }
                    if be32(entry) == 0x0100000C { // CPU_TYPE_ARM64
                        imageStart = Int(be32(entry + 8))
                        found = true
                        break
                    }
                }
                guard found, imageStart + 32 <= raw.count,
                      le32(imageStart) == 0xFEEDFACF else {
                    return nil
                }
            } else {
                return nil
            }
            // mach_header_64 is 32 bytes; walk the load commands.
            let ncmds = Int(le32(imageStart + 16))
            var cursor = imageStart + 32
            var signatureOffset: Int?
            for _ in 0..<ncmds {
                guard cursor + 8 <= raw.count else {
                    return nil
                }
                let cmd = le32(cursor)
                let cmdsize = Int(le32(cursor + 4))
                guard cmdsize >= 8 else {
                    return nil
                }
                if cmd == 0x1D { // LC_CODE_SIGNATURE
                    signatureOffset = imageStart + Int(le32(cursor + 8))
                    break
                }
                cursor += cmdsize
            }
            guard let sig = signatureOffset, sig + 12 <= raw.count,
                  be32(sig) == 0xFADE0CC0 else { // CSMAGIC_EMBEDDED_SIGNATURE
                return nil
            }
            let blobCount = Int(be32(sig + 8))
            var xmlBlob: Data?
            var derBlob: Data?
            for i in 0..<blobCount {
                let index = sig + 12 + i * 8
                guard index + 8 <= raw.count else {
                    break
                }
                let type = be32(index)
                let blob = sig + Int(be32(index + 4))
                guard blob + 8 <= raw.count else {
                    continue
                }
                let blobMagic = be32(blob)
                let blobLength = Int(be32(blob + 4))
                guard blobLength >= 8, blob + blobLength <= raw.count else {
                    continue
                }
                let payload = data.subdata(in: (blob + 8)..<(blob + blobLength))
                if type == 5, blobMagic == 0xFADE7171 {
                    xmlBlob = payload // CSSLOT_ENTITLEMENTS (XML plist)
                } else if type == 7, blobMagic == 0xFADE7172 {
                    derBlob = payload // CSSLOT_DER_ENTITLEMENTS
                }
            }
            if let xmlBlob,
               let plist = try? PropertyListSerialization.propertyList(
                   from: xmlBlob,
                   format: nil
               ) as? [String: Any] {
                return plist
            }
            if let derBlob {
                return parseDEREntitlements(derBlob)
            }
            return nil
        }
    }

    /// Minimal DER walker for the signature's DER entitlements blob. The
    /// blob is either a plain SET of SEQUENCE { key, value } pairs, or a
    /// wrapper containing a version INTEGER plus a constructed context tag
    /// holding those pairs.
    private static func parseDEREntitlements(_ data: Data) -> [String: Any]? {
        var index = 0
        guard let top = derValue(data, &index) as? [Any] else {
            return nil
        }
        var result: [String: Any] = [:]
        func addPairs(_ nodes: [Any]) -> Bool {
            var added = false
            for pair in nodes {
                guard let fields = pair as? [Any], fields.count == 2,
                      let key = fields[0] as? String else {
                    continue
                }
                result[key] = fields[1]
                added = true
            }
            return added
        }
        if !addPairs(top) {
            for node in top {
                if let children = node as? [Any] {
                    _ = addPairs(children)
                }
            }
        }
        return result.isEmpty ? nil : result
    }

    private static func derValue(_ data: Data, _ index: inout Int) -> Any? {
        guard index + 2 <= data.count else {
            return nil
        }
        let tag = data[index]
        index += 1
        var length = Int(data[index])
        index += 1
        if length & 0x80 != 0 {
            let byteCount = length & 0x7F
            guard byteCount <= 4, index + byteCount <= data.count else {
                return nil
            }
            length = 0
            for _ in 0..<byteCount {
                length = (length << 8) | Int(data[index])
                index += 1
            }
        }
        guard index + length <= data.count else {
            return nil
        }
        let content = data.subdata(in: index..<(index + length))
        index += length
        switch tag {
        case 0x0C, 0x13, 0x16: // UTF8String / PrintableString / IA5String
            return String(data: content, encoding: .utf8)
        case 0x01: // BOOLEAN
            return (content.first ?? 0) != 0
        case 0x02: // INTEGER
            var value = 0
            for byte in content {
                value = (value << 8) | Int(byte)
            }
            return value
        case 0x05: // NULL
            return NSNull()
        default:
            // Any constructed tag (SEQUENCE / SET / context wrappers) is
            // walked as a list of children.
            guard tag & 0x20 != 0 else {
                return nil
            }
            var children: [Any] = []
            var sub = 0
            while sub < content.count {
                guard let child = derValue(content, &sub) else {
                    return nil
                }
                children.append(child)
            }
            return children
        }
    }
    #endif
}
