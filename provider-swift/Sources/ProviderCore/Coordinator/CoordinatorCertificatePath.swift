import CryptoKit
import Foundation
import Security

/// Checks a coordinator's certificate chain against the pinned authority keys
/// inside this process.
///
/// The system's evaluation (`SecTrustEvaluateWithError`) runs in `trustd`,
/// another process, even with `SecTrustSetAnchorCertificatesOnly`
/// (Security `SecTrust.c`, `handle_trust_evaluate_xpc_async`). Its answer and
/// the chain it returns are therefore taken as advice. The decision rests on
/// what this check reads itself:
/// - the presented leaf is the certificate carrying the key the TLS handshake
///   proved (`SecTrustCopyKey`, which reads the input leaf locally);
/// - that leaf names the host and permits TLS server signing;
/// - each certificate on the path is within its validity and carries no
///   critical extension this check does not read (a name-constrained
///   authority, for example);
/// - each signature on the path verifies under the next key, with every
///   issuer a certificate authority within its key usage, purpose and path length
///   constraints, until one of the
///   pinned keys verifies a signature. Signatures are checked with public
///   `SecKey`s, which verify in this process (corecrypto: Security
///   `SecECKey.m` `SecECPublicKeyCopyOperationResult`, `SecRSAKey.c`).
///
/// Certificates offered as issuers can come from anywhere, the system's chain
/// included: only verified signatures connect them.
enum CoordinatorCertificatePath {
    /// Why a chain does not reach a pinned key. Raw values are the fixed words
    /// logs, the daemon state and `doctor` show.
    enum Finding: String, Sendable, Equatable, Codable {
        /// No certificate parses, or none carries the handshake's key.
        case unreadable
        /// The leaf does not name the coordinator host.
        case nameMismatch = "name_mismatch"
        /// A certificate on the path is expired or not yet valid.
        case outsideValidity = "outside_validity"
        /// A certificate on the path has a critical extension this check does not read.
        case unreadCriticalExtension = "unread_critical_extension"
        /// A leaf or issuer does not meet its usage or path constraints.
        case constraintViolation = "constraint_violation"
        /// No path of verified signatures reaches a pinned key.
        case unpinnedAuthority = "unpinned_authority"
    }

    /// Issuing certificates followed before a pinned key must verify. Today's
    /// chains need one (Let's Encrypt YE2 under Root YE).
    static let maximumIssuers = 4

    /// Nil when `certificates` (DER, any order) hold a path from the leaf
    /// carrying `peerKey` to one of `authorities`, else why not.
    static func check(certificates: [Data], peerKey: Data, host: String,
                      authorities: [SubjectPublicKey], at date: Date) -> Finding? {
        let parsed = certificates.compactMap(X509Certificate.init(der:))
        guard parsed.count == certificates.count,
              let leafIndex = parsed.firstIndex(where: { $0.publicKey.bits == peerKey }) else { return .unreadable }
        let leaf = parsed[leafIndex]
        if let finding = validityFinding(leaf, at: date) { return finding }
        guard leaf.dnsNames.contains(where: { name($0, covers: host) }) else { return .nameMismatch }
        guard !leaf.isCertificateAuthority, leaf.keyUsage?.digitalSignature == true,
              leaf.extendedKeyUsages?.contains(OID.serverAuth) == true else { return .constraintViolation }

        var current = leaf
        var used: Set<Int> = [leafIndex]
        var intermediateCount = 0
        while true {
            if authorities.contains(where: { $0.verifies(current) }) { return nil }
            guard intermediateCount < maximumIssuers else { return .unpinnedAuthority }

            var issuer: Int?
            var refusal: Finding?
            for index in parsed.indices where !used.contains(index) {
                let candidate = parsed[index]
                guard candidate.isCertificateAuthority, candidate.publicKey.verifies(current) else { continue }
                if let finding = validityFinding(candidate, at: date) {
                    refusal = refusal ?? finding
                    continue
                }
                guard candidate.keyUsage?.keyCertSign == true,
                      candidate.pathLenConstraint.map({ intermediateCount <= $0 }) ?? true,
                      candidate.extendedKeyUsages.map({
                          $0.contains(OID.serverAuth) || $0.contains(OID.anyExtendedKeyUsage)
                      }) ?? true else {
                    refusal = refusal ?? .constraintViolation
                    continue
                }
                issuer = index
                break
            }
            guard let issuer else { return refusal ?? .unpinnedAuthority }
            used.insert(issuer)
            current = parsed[issuer]
            intermediateCount += 1
        }
    }

    private static func validityFinding(_ certificate: X509Certificate, at date: Date) -> Finding? {
        guard date.timeIntervalSince(certificate.notBefore) >= 0,
              date.timeIntervalSince(certificate.notAfter) <= 0 else { return .outsideValidity }
        return certificate.hasUnreadCriticalExtension ? .unreadCriticalExtension : nil
    }

    /// RFC 6125 matching: case-insensitive, a trailing dot ignored, and a
    /// wildcard only as the whole left-most label, standing for exactly one
    /// label under a name of at least two labels.
    static func name(_ pattern: String, covers host: String) -> Bool {
        let pattern = CoordinatorServerPin.normalizedHost(pattern), host = CoordinatorServerPin.normalizedHost(host)
        guard !host.isEmpty else { return false }
        if pattern == host { return true }
        guard pattern.hasPrefix("*.") else { return false }
        let parent = pattern.dropFirst(2)
        guard parent.contains("."), host.hasSuffix("." + parent) else { return false }
        let label = host.dropLast(parent.count + 1)
        return !label.isEmpty && !label.contains(".")
    }
}

/// A DER SubjectPublicKeyInfo of an EC (P-256, P-384, P-521) or RSA key.
struct SubjectPublicKey: Sendable, Equatable {
    /// The whole SubjectPublicKeyInfo element.
    let element: Data
    /// The key as `SecKeyCreateWithData` reads it: an X9.63 point or a PKCS #1
    /// RSAPublicKey (the BIT STRING's content).
    let bits: Data
    private let kind: Kind

    private enum Kind: Equatable {
        case ec(bits: Int)
        case rsa
    }

    init?(element: Data) {
        var outer = DERReader(element)
        guard let info = outer.next(tag: 0x30), outer.isAtEnd else { return nil }
        var fields = DERReader(info.content)
        guard let algorithm = fields.next(tag: 0x30), let key = fields.next(tag: 0x03), fields.isAtEnd,
              let bits = DERReader.bitString(key.content) else { return nil }
        var algorithmFields = DERReader(algorithm.content)
        guard let oid = algorithmFields.next(tag: 0x06)?.content else { return nil }
        switch oid {
        case OID.ecPublicKey:
            switch algorithmFields.next(tag: 0x06)?.content {
            case OID.p256: kind = .ec(bits: 256)
            case OID.p384: kind = .ec(bits: 384)
            case OID.p521: kind = .ec(bits: 521)
            default: return nil
            }
        case OID.rsaEncryption:
            kind = .rsa
        default:
            return nil
        }
        self.element = info.element
        self.bits = bits
    }

    /// Base64 SHA-256 of the element (the `pin-sha256` form).
    var digest: String { Data(SHA256.hash(data: element)).base64EncodedString() }

    /// The certificate's signature verifies under this key.
    func verifies(_ certificate: X509Certificate) -> Bool {
        guard let algorithm = signatureAlgorithm(certificate.signatureAlgorithm) else { return false }
        let attributes: [CFString: Any]
        switch kind {
        case .ec(let size):
            attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPublic,
                          kSecAttrKeySizeInBits: size]
        case .rsa:
            attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        }
        guard let key = SecKeyCreateWithData(bits as CFData, attributes as CFDictionary, nil) else { return false }
        return SecKeyVerifySignature(key, algorithm, certificate.signedPart as CFData,
                                     certificate.signature as CFData, nil)
    }

    /// The algorithm for a certificate signature OID, only when it suits this kind of key.
    private func signatureAlgorithm(_ oid: Data) -> SecKeyAlgorithm? {
        switch (kind, oid) {
        case (.ec, OID.ecdsaSHA256): .ecdsaSignatureMessageX962SHA256
        case (.ec, OID.ecdsaSHA384): .ecdsaSignatureMessageX962SHA384
        case (.ec, OID.ecdsaSHA512): .ecdsaSignatureMessageX962SHA512
        case (.rsa, OID.rsaSHA256): .rsaSignatureMessagePKCS1v15SHA256
        case (.rsa, OID.rsaSHA384): .rsaSignatureMessagePKCS1v15SHA384
        case (.rsa, OID.rsaSHA512): .rsaSignatureMessagePKCS1v15SHA512
        default: nil
        }
    }
}

/// The fields of an X.509 certificate the path check reads (RFC 5280 §4.1).
struct X509Certificate {
    /// The DER TBSCertificate, which the signature covers.
    let signedPart: Data
    let signatureAlgorithm: Data
    let signature: Data
    let notBefore: Date
    let notAfter: Date
    let publicKey: SubjectPublicKey
    let isCertificateAuthority: Bool
    let pathLenConstraint: Int?
    let keyUsage: KeyUsage?
    let extendedKeyUsages: Set<Data>?
    let dnsNames: [String]
    let hasUnreadCriticalExtension: Bool

    struct KeyUsage {
        let digitalSignature: Bool
        let keyCertSign: Bool
    }

    init?(der: Data) {
        var outer = DERReader(der)
        guard let certificate = outer.next(tag: 0x30), outer.isAtEnd else { return nil }
        var fields = DERReader(certificate.content)
        guard let tbs = fields.next(tag: 0x30), let outerAlgorithm = fields.next(tag: 0x30),
              let signatureValue = fields.next(tag: 0x03), fields.isAtEnd,
              let signature = DERReader.bitString(signatureValue.content) else { return nil }
        var tbsFields = DERReader(tbs.content)
        _ = tbsFields.next(tag: 0xA0) // version; absent in a v1 certificate
        guard tbsFields.next(tag: 0x02) != nil, // serialNumber
              let innerAlgorithm = tbsFields.next(tag: 0x30), innerAlgorithm.element == outerAlgorithm.element,
              tbsFields.next(tag: 0x30) != nil, // issuer
              let validity = tbsFields.next(tag: 0x30),
              tbsFields.next(tag: 0x30) != nil, // subject
              let keyInfo = tbsFields.next(tag: 0x30), let publicKey = SubjectPublicKey(element: keyInfo.element)
        else { return nil }
        _ = tbsFields.next(tag: 0x81) // issuerUniqueID
        _ = tbsFields.next(tag: 0x82) // subjectUniqueID
        let extensionsField = tbsFields.next(tag: 0xA3)
        guard tbsFields.isAtEnd else { return nil }

        var algorithmFields = DERReader(outerAlgorithm.content)
        var validityFields = DERReader(validity.content)
        guard let algorithm = algorithmFields.next(tag: 0x06)?.content,
              let notBefore = validityFields.nextTime(), let notAfter = validityFields.nextTime(), validityFields.isAtEnd
        else { return nil }

        var isAuthority = false, names: [String] = [], unread = false
        var pathLenConstraint: Int?, keyUsage: KeyUsage?, extendedKeyUsages: Set<Data>?
        if let extensionsField {
            var seenExtensions: Set<Data> = []
            var wrapper = DERReader(extensionsField.content)
            guard let list = wrapper.next(tag: 0x30), wrapper.isAtEnd else { return nil }
            var extensions = DERReader(list.content)
            while !extensions.isAtEnd {
                guard let field = extensions.next(tag: 0x30) else { return nil }
                var parts = DERReader(field.content)
                guard let oid = parts.next(tag: 0x06)?.content, !oid.isEmpty,
                      seenExtensions.insert(oid).inserted else { return nil }
                var critical = false
                if parts.nextTag == 0x01 {
                    guard let value = parts.nextBoolean() else { return nil }
                    critical = value
                }
                guard let value = parts.next(tag: 0x04)?.content, parts.isAtEnd else { return nil }
                switch oid {
                case OID.basicConstraints:
                    var constraints = DERReader(value)
                    guard let sequence = constraints.next(tag: 0x30), constraints.isAtEnd else { return nil }
                    var members = DERReader(sequence.content)
                    if members.nextTag == 0x01 {
                        guard let ca = members.nextBoolean() else { return nil }
                        isAuthority = ca
                    }
                    if members.nextTag == 0x02 {
                        guard isAuthority, let limit = members.nextNonNegativeInt() else { return nil }
                        pathLenConstraint = limit
                    }
                    guard members.isAtEnd else { return nil }
                case OID.subjectAltName:
                    var general = DERReader(value)
                    guard let sequence = general.next(tag: 0x30), general.isAtEnd else { return nil }
                    var entries = DERReader(sequence.content)
                    while let entry = entries.nextAny() {
                        // dNSName [2] IA5String; other name forms are not host names.
                        if entry.tag == 0x82 {
                            guard let name = String(data: entry.content, encoding: .ascii) else { return nil }
                            names.append(name)
                        }
                    }
                    guard entries.isAtEnd else { return nil }
                case OID.keyUsage:
                    var reader = DERReader(value)
                    guard let bits = reader.next(tag: 0x03), reader.isAtEnd,
                          let flags = DERReader.bitStringFlags(bits.content) else { return nil }
                    let first = flags.bytes.first ?? 0
                    keyUsage = KeyUsage(digitalSignature: first & 0x80 != 0, keyCertSign: first & 0x04 != 0)
                case OID.extendedKeyUsage:
                    var reader = DERReader(value)
                    guard let sequence = reader.next(tag: 0x30), reader.isAtEnd else { return nil }
                    var seq = DERReader(sequence.content), usages: Set<Data> = []
                    while !seq.isAtEnd {
                        guard let oid = seq.next(tag: 0x06)?.content, !oid.isEmpty else { return nil }
                        usages.insert(oid)
                    }
                    guard !usages.isEmpty else { return nil }
                    extendedKeyUsages = usages
                default:
                    if critical { unread = true }
                }
            }
        }
        self.signedPart = tbs.element
        self.signatureAlgorithm = algorithm
        self.signature = signature
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.publicKey = publicKey
        self.isCertificateAuthority = isAuthority
        self.pathLenConstraint = pathLenConstraint
        self.keyUsage = keyUsage
        self.extendedKeyUsages = extendedKeyUsages
        self.dnsNames = names
        self.hasUnreadCriticalExtension = unread
    }
}

/// Object identifier contents (the bytes after tag and length).
private enum OID {
    static let ecPublicKey = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
    static let rsaEncryption = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
    static let p256 = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
    static let p384 = Data([0x2B, 0x81, 0x04, 0x00, 0x22])
    static let p521 = Data([0x2B, 0x81, 0x04, 0x00, 0x23])
    static let ecdsaSHA256 = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
    static let ecdsaSHA384 = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x03])
    static let ecdsaSHA512 = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x04])
    static let rsaSHA256 = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B])
    static let rsaSHA384 = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0C])
    static let rsaSHA512 = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0D])
    static let basicConstraints = Data([0x55, 0x1D, 0x13])
    static let subjectAltName = Data([0x55, 0x1D, 0x11])
    static let keyUsage = Data([0x55, 0x1D, 0x0F])
    static let extendedKeyUsage = Data([0x55, 0x1D, 0x25])
    static let serverAuth = Data([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])
    static let anyExtendedKeyUsage = Data([0x55, 0x1D, 0x25, 0x00])
}

/// Reads DER elements one after another. Only single-byte tags and definite
/// lengths of up to four length bytes are read; anything else, or another
/// tag, reads as nil and leaves the reader where it was.
struct DERReader {
    struct Element {
        let tag: UInt8
        let element: Data
        let content: Data
    }

    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var isAtEnd: Bool { offset == data.endIndex }
    var nextTag: UInt8? { isAtEnd ? nil : data[offset] }

    mutating func next(tag: UInt8) -> Element? {
        guard offset < data.endIndex, data[offset] == tag else { return nil }
        return nextAny()
    }

    mutating func nextAny() -> Element? {
        guard offset + 1 < data.endIndex, data[offset] & 0x1F != 0x1F else { return nil }
        var cursor = offset + 1
        var length = Int(data[cursor])
        cursor += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard (1...4).contains(count), count <= data.endIndex - cursor, data[cursor] != 0 else { return nil }
            length = data[cursor..<cursor + count].reduce(0) { $0 << 8 | Int($1) }
            guard length >= 0x80 else { return nil }
            cursor += count
        }
        guard length <= data.endIndex - cursor else { return nil }
        let end = cursor + length
        defer { offset = end }
        return Element(tag: data[offset], element: data[offset..<end], content: data[cursor..<end])
    }

    mutating func nextBoolean() -> Bool? {
        var reader = self
        guard let content = reader.next(tag: 0x01)?.content, content.count == 1,
              let byte = content.first, byte == 0 || byte == 0xFF else { return nil }
        self = reader
        return byte == 0xFF
    }

    mutating func nextNonNegativeInt() -> Int? {
        var reader = self
        guard let content = reader.next(tag: 0x02)?.content,
              let first = content.first, first & 0x80 == 0, content.count <= MemoryLayout<Int>.size else { return nil }
        if first == 0, let second = content.dropFirst().first, second & 0x80 == 0 { return nil }
        self = reader
        return content.reduce(0) { $0 << 8 | Int($1) }
    }

    static func bitStringFlags(_ content: Data) -> (bytes: Data, unusedBits: Int)? {
        guard let first = content.first, first <= 7 else { return nil }
        let bytes = content.dropFirst()
        let unusedBits = Int(first)
        if let last = bytes.last {
            guard last & ((1 << unusedBits) - 1) == 0 else { return nil }
        } else if unusedBits != 0 {
            return nil
        }
        return (Data(bytes), unusedBits)
    }

    /// A UTCTime or GeneralizedTime in the `Z` forms RFC 5280 §4.1.2.5 allows.
    mutating func nextTime() -> Date? {
        let start = self
        guard let field = nextAny(), let text = String(data: field.content, encoding: .ascii),
              text.hasSuffix("Z"), text.dropLast().allSatisfy(\.isASCIIDigit) else { self = start; return nil }
        let digits = Array(text.dropLast()).map { Int(String($0))! }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        let year: Int, rest: Int
        switch (field.tag, digits.count) {
        case (0x17, 12):
            let short = number(0..<2)
            year = short < 50 ? 2000 + short : 1900 + short // RFC 5280 §4.1.2.5.1
            rest = 2
        case (0x18, 14):
            year = number(0..<4)
            rest = 4
        default:
            self = start
            return nil
        }
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(identifier: "UTC")
        (components.year, components.month, components.day) = (year, number(rest..<rest + 2), number(rest + 2..<rest + 4))
        (components.hour, components.minute, components.second)
            = (number(rest + 4..<rest + 6), number(rest + 6..<rest + 8), number(rest + 8..<rest + 10))
        guard components.isValidDate, let date = components.date else { self = start; return nil }
        return date
    }

    /// A BIT STRING's bits when it holds whole bytes (unused-bits count 0).
    static func bitString(_ content: Data) -> Data? {
        guard content.first == 0 else { return nil }
        return Data(content.dropFirst())
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
