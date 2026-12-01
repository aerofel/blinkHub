import BlinkHubCore
import Crypto
import Foundation
import SwiftASN1
import Testing
import X509

@testable import blinkhub

// Test certificates, attestation objects and assertions, ported from the Offto server's tests. Nothing here is real
// except Apple's published sample at the end: every key is made fresh in memory, and the app identities are fake.

/// A test certificate authority: a root, or an intermediate issued by another `TestCA`.
struct TestCA {
    let key: Certificate.PrivateKey
    let certificate: Certificate
    var name: DistinguishedName { certificate.subject }

    static let day: TimeInterval = 86_400

    static func dn(_ commonName: String) throws -> DistinguishedName {
        try DistinguishedName {
            CommonName(commonName)
            OrganizationName("blinkHub test")
        }
    }

    static func caExtensions() throws -> Certificate.Extensions {
        try Certificate.Extensions {
            Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
            Critical(KeyUsage(keyCertSign: true, cRLSign: true))
        }
    }

    /// A self-signed root, valid from a year before `now` to ten years after.
    static func root(_ commonName: String, now: Date = AppAttestFixture.now) throws -> TestCA {
        let key = Certificate.PrivateKey(P384.Signing.PrivateKey())
        let name = try dn(commonName)
        let cert = try Certificate(version: .v3, serialNumber: .init(), publicKey: key.publicKey,
                                   notValidBefore: now - 365 * day, notValidAfter: now + 3650 * day,
                                   issuer: name, subject: name, extensions: try caExtensions(), issuerPrivateKey: key)
        return TestCA(key: key, certificate: cert)
    }

    func issueCA(_ commonName: String, now: Date = AppAttestFixture.now) throws -> TestCA {
        let key = Certificate.PrivateKey(P384.Signing.PrivateKey())
        let cert = try Certificate(version: .v3, serialNumber: .init(), publicKey: key.publicKey,
                                   notValidBefore: now - 365 * Self.day, notValidAfter: now + 1825 * Self.day,
                                   issuer: name, subject: try Self.dn(commonName), extensions: try Self.caExtensions(),
                                   issuerPrivateKey: self.key)
        return TestCA(key: key, certificate: cert)
    }

    /// An end-entity certificate signed by this CA (not a CA, digital signature).
    func issueLeaf(_ commonName: String, publicKey: Certificate.PublicKey, notBefore: Date, notAfter: Date,
                   extensions extra: [Certificate.Extension]) throws -> Certificate {
        var extensions = try Certificate.Extensions {
            Critical(BasicConstraints.notCertificateAuthority)
            Critical(KeyUsage(digitalSignature: true))
        }
        for e in extra { try extensions.append(e) }
        return try Certificate(version: .v3, serialNumber: .init(), publicKey: publicKey, notValidBefore: notBefore,
                               notValidAfter: notAfter, issuer: name, subject: try Self.dn(commonName),
                               extensions: extensions, issuerPrivateKey: key)
    }
}

func derBytes(_ certificate: Certificate) throws -> Data {
    var s = DER.Serializer()
    try s.serialize(certificate)
    return Data(s.serializedBytes)
}

/// A CBOR writer for the tests (the server only reads CBOR). Shortest heads; map keys in byte order of their encoding.
enum TestCBOR {
    static func head(_ major: UInt8, _ n: UInt64) -> [UInt8] {
        let m = major << 5
        switch n {
        case 0 ..< 24: return [m | UInt8(n)]
        case 24 ..< 0x100: return [m | 24, UInt8(n)]
        case 0x100 ..< 0x1_0000: return [m | 25] + (0 ..< 2).reversed().map { UInt8(truncatingIfNeeded: n >> (8 * $0)) }
        case 0x1_0000 ..< 0x1_0000_0000:
            return [m | 26] + (0 ..< 4).reversed().map { UInt8(truncatingIfNeeded: n >> (8 * $0)) }
        default: return [m | 27] + (0 ..< 8).reversed().map { UInt8(truncatingIfNeeded: n >> (8 * $0)) }
        }
    }

    static func encode(_ v: MiniCBOR) -> Data {
        switch v {
        case .unsigned(let n): return Data(head(0, n))
        case .negative(let n): return Data(head(1, n))
        case .bytes(let b): return Data(head(2, UInt64(b.count))) + b
        case .text(let t): return Data(head(3, UInt64(t.utf8.count))) + Data(t.utf8)
        case .array(let a): return a.reduce(Data(head(4, UInt64(a.count)))) { $0 + encode($1) }
        case .map(let m):
            let pairs = m.map { (encode($0.key), encode($0.value)) }.sorted { $0.0.lexicographicallyPrecedes($1.0) }
            return pairs.reduce(Data(head(5, UInt64(m.count)))) { $0 + $1.0 + $1.1 }
        case .bool(let b): return Data([b ? 0xf5 : 0xf4])
        case .null: return Data([0xf6])
        }
    }
}

/// A fake Apple: a test App Attest root and intermediate, and one device key in a fake Secure Enclave. It makes
/// attestation objects and assertions with the same bytes as a real iPhone, each rule open to be broken by a test.
struct AppAttestFixture {
    /// Fake app identities (not real Team IDs).
    static let teamA = "AAAAA11111", bundleA = "aero.blink.test.alpha"
    static let teamB = "BBBBB22222", bundleB = "aero.blink.test.bravo"
    static var appIDA: String { "\(teamA).\(bundleA)" }
    static var appIDB: String { "\(teamB).\(bundleB)" }
    static let now = TestClock.fixtureTime

    let root: TestCA
    let intermediate: TestCA
    let deviceKey: P256.Signing.PrivateKey  // gitleaks:allow (a type name, not a key)

    init(deviceKey: P256.Signing.PrivateKey = .init()) throws {  // gitleaks:allow
        root = try TestCA.root("Test App Attestation Root CA")
        intermediate = try root.issueCA("Test App Attestation CA 1")
        self.deviceKey = deviceKey
    }

    /// The key as the server stores it (X9.63).
    var publicKey: Data { deviceKey.publicKey.x963Representation }
    /// The key identifier the app gets from `generateKey`: SHA-256 of the X9.63 public key.
    var keyID: Data { Data(SHA256.hash(data: publicKey)) }

    static func app(_ id: UInt16, _ appID: String, allowDevelopment: Bool = false) -> AttestApp {
        AttestApp(id: id, appIDHash: Data(SHA256.hash(data: Data(appID.utf8))), allowDevelopment: allowDevelopment)
    }

    func verifier(roots: [Certificate]? = nil, allowDevelopment: Bool = false, now: Date = Self.now)
        -> AppAttestVerifier {
        AppAttestVerifier(roots: roots ?? [root.certificate], allowDevelopment: allowDevelopment, now: { now })
    }

    /// What a test may break in an attestation.
    struct Options {
        var fmt = "apple-appattest"
        var appID = AppAttestFixture.appIDA
        var counter: UInt32 = 0
        var aaguid = AuthenticatorData.productionAAGUID
        /// nil = the key identifier.
        var credentialID: Data?
        /// nil = the right nonce of this authData and clientDataHash.
        var nonce: Data?
        var leafNotBefore = AppAttestFixture.now - TestCA.day
        var leafNotAfter = AppAttestFixture.now + 2 * TestCA.day
        /// nil = the fixture's intermediate.
        var issuer: TestCA?
        /// Replaces the leaf's public key (a key that does not match the key id).
        var leafKey: P256.Signing.PrivateKey?
    }

    /// rpIdHash | flags | counter | AAGUID | credentialId length | credentialId | COSE key (as a real one).
    func authData(appID: String, counter: UInt32, aaguid: Data, credentialID: Data) -> Data {
        var d = Data(SHA256.hash(data: Data(appID.utf8)))
        d.append(0x40)  // attested credential data included
        d.append(contentsOf: withUnsafeBytes(of: counter.bigEndian, Array.init))
        d.append(aaguid)
        d.append(contentsOf: [UInt8(credentialID.count >> 8), UInt8(credentialID.count & 0xff)])
        d.append(credentialID)
        let raw = publicKey  // 0x04 | x (32) | y (32)
        d.append(TestCBOR.encode(.map([.unsigned(1): .unsigned(2), .unsigned(3): .negative(6),
                                       .negative(0): .unsigned(1), .negative(1): .bytes(raw[1 ..< 33]),
                                       .negative(2): .bytes(raw[33 ..< 65])])))
        return d
    }

    /// The nonce extension: SEQUENCE { [1] EXPLICIT OCTET STRING nonce }.
    static func nonceExtension(_ nonce: Data) throws -> Certificate.Extension {
        var s = DER.Serializer()
        try s.appendConstructedNode(identifier: .sequence) { seq in
            try seq.serialize(explicitlyTaggedWithTagNumber: 1, tagClass: .contextSpecific) { tagged in
                try tagged.serialize(ASN1OctetString(contentBytes: ArraySlice(nonce)))
            }
        }
        return Certificate.Extension(oid: AppAttestVerifier.nonceOID, critical: false, value: s.serializedBytes[...])
    }

    /// An attestation object as `attestKey(keyID, clientDataHash:)` returns it.
    func attestation(clientDataHash: Data, _ o: Options = Options()) throws -> Data {
        let auth = authData(appID: o.appID, counter: o.counter, aaguid: o.aaguid, credentialID: o.credentialID ?? keyID)
        let nonce = o.nonce ?? Data(SHA256.hash(data: auth + clientDataHash))
        let issuer = o.issuer ?? intermediate
        let leafKey = o.leafKey ?? deviceKey
        let leaf = try issuer.issueLeaf(keyID.map { String(format: "%02x", $0) }.joined(),
                                        publicKey: Certificate.PublicKey(leafKey.publicKey),
                                        notBefore: o.leafNotBefore, notAfter: o.leafNotAfter,
                                        extensions: [try Self.nonceExtension(nonce)])
        let object: MiniCBOR = .map([
            .text("fmt"): .text(o.fmt),
            .text("attStmt"): .map([
                .text("x5c"): .array([.bytes(try derBytes(leaf)), .bytes(try derBytes(issuer.certificate))]),
                .text("receipt"): .bytes(Data("not a real receipt".utf8)),
            ]),
            .text("authData"): .bytes(auth),
        ])
        return TestCBOR.encode(object)
    }

    /// An assertion as `generateAssertion(keyID, clientDataHash:)` returns it: the Secure Enclave signs
    /// nonce = SHA-256(authenticatorData ‖ clientDataHash) with ECDSA P-256 / SHA-256.
    func assertion(clientDataHash: Data, counter: UInt32, appID: String = Self.appIDA,
                   signer: P256.Signing.PrivateKey? = nil) throws -> Data {
        var auth = Data(SHA256.hash(data: Data(appID.utf8)))
        auth.append(0x00)
        auth.append(contentsOf: withUnsafeBytes(of: counter.bigEndian, Array.init))
        let nonce = Data(SHA256.hash(data: auth + clientDataHash))
        let signature = try (signer ?? deviceKey).signature(for: nonce).derRepresentation
        return TestCBOR.encode(.map([.text("signature"): .bytes(signature), .text("authenticatorData"): .bytes(auth)]))
    }
}

/// Apple's own sample from the "Attestation Object Validation Guide" (developer.apple.com): a real production
/// attestation by a real device of the example app `1234567890.com.example.myapp`, leaf valid 2026-04-20 18:13:12 to
/// 2026-04-23 18:13:12 UTC. In that guide the bytes appended to authData are the challenge itself
/// ("example_server_challenge"), not its hash, so that is the `clientDataHash` here. The object is in
/// `Tests/Fixtures/attest/apple-sample-attestation.b64`.
enum AppleSampleAttestation {
    static let appID = "1234567890.com.example.myapp"
    static let keyID = Data(base64Encoded: "zgSY9YSD+7TaDXssY6WlOPVS1K3Lmk+pFhlcSWE+ZV0=")!
    static let clientDataHash = Data("example_server_challenge".utf8)
    static let validAt = Date(timeIntervalSince1970: 1_776_772_800)  // 2026-04-21 12:00:00 UTC

    static func object() throws -> Data {
        let text = String(decoding: try Fixture.data("attest/apple-sample-attestation.b64"), as: UTF8.self)
        return try #require(Data(base64Encoded: text.filter { !$0.isWhitespace }))
    }
}
