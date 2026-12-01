import BlinkHubCore
import Crypto
import Foundation
import SwiftASN1
// The fixed validation time is swift-certificates' supported way to check expiry at a given instant (the public
// `init(validationTime:)` is deprecated); it lets tests use fixtures whose certificates live three days.
@_spi(FixedExpiryValidationTime) import X509

/// An app that may attest: its row id, the SHA-256 of `<team id>.<bundle id>` (the RP ID hash) and its environment
/// policy.
struct AttestApp: Sendable, Equatable {
    var id: UInt16
    var appIDHash: Data
    var allowDevelopment: Bool
}

/// Apple App Attest verification (plan §7.3), ported from the Offto server and generalised from one hard-coded app
/// to the `app` table: the app is the one whose RP ID hash is in the authenticator data. Pure: no database, no
/// network; the caller consumes the challenge and stores the result.
struct AppAttestVerifier: Sendable {
    /// The leaf extension that carries the nonce: a SEQUENCE holding one [1] EXPLICIT OCTET STRING.
    static let nonceOID: ASN1ObjectIdentifier = [1, 2, 840, 113_635, 100, 8, 2]

    let roots: [Certificate]
    /// The instance accepts development keys (`ATTEST_ALLOW_DEVELOPMENT`); the app row must allow them too.
    let allowDevelopment: Bool
    let now: @Sendable () -> Date

    /// Which check refused. The client only ever sees "attestation refused"; the case is for logs and tests.
    enum Refusal: Error, Equatable {
        case malformed, format, chain, nonce, keyID, unknownApp, counter, aaguid, environment, credentialID
    }

    struct Attested: Sendable, Equatable {
        var appID: UInt16
        /// P-256 public key, X9.63 uncompressed, taken from the leaf certificate.
        var publicKey: Data
        var environment: String  // production | development
        var receipt: Data?
    }

    /// Checks an attestation object (`attestKey(_:clientDataHash:)`), in Apple's order.
    func verifyAttestation(object: Data, keyID: Data, clientDataHash: Data, apps: [AttestApp]) async throws(Refusal)
        -> Attested {
        guard let root = try? MiniCBOR.decode(object),
              let fmt = root["fmt"]?.textValue,
              let x5c = root["attStmt"]?["x5c"]?.arrayValue,
              let authBytes = root["authData"]?.bytesValue
        else { throw .malformed }
        // 1. The format.
        guard fmt == "apple-appattest" else { throw .format }

        // 2. x5c = [leaf (credCert), intermediate], verified to the App Attest root at `now`.
        guard x5c.count == 2,
              let leafDER = x5c[0].bytesValue, let intermediateDER = x5c[1].bytesValue,
              let leaf = try? Certificate(derEncoded: [UInt8](leafDER)),
              let intermediate = try? Certificate(derEncoded: [UInt8](intermediateDER))
        else { throw .malformed }
        let time = now()
        var verifier = Verifier(rootCertificates: CertificateStore(roots)) {
            RFC5280Policy(fixedExpiryValidationTime: time)
        }
        guard case .validCertificate = await verifier.validate(leaf: leaf,
                                                                intermediates: CertificateStore([intermediate]))
        else { throw .chain }

        // 3. nonce = SHA-256(authData ‖ clientDataHash) must be the octet string of the leaf's nonce extension.
        let nonce = Data(SHA256.hash(data: authBytes + clientDataHash))
        guard let ext = leaf.extensions[oid: Self.nonceOID],
              let certNonce = try? Self.nonceInExtension(ext.value),
              certNonce == nonce
        else { throw .nonce }

        // 4. SHA-256 of the leaf's public key (X9.62 uncompressed point) is the key identifier.
        guard let key = P256.Signing.PublicKey(leaf.publicKey) else { throw .keyID }
        let publicKey = key.x963Representation
        guard Data(SHA256.hash(data: publicKey)) == keyID else { throw .keyID }

        guard let auth = try? AuthenticatorData(attestation: authBytes) else { throw .malformed }
        // 5. The RP ID hash identifies the app among the enabled ones.
        guard let app = apps.first(where: { $0.appIDHash == auth.rpIDHash }) else { throw .unknownApp }
        // 6. A new key has never signed.
        guard auth.counter == 0 else { throw .counter }
        // 7. Production, or development where both the instance and the app allow it.
        let environment: String
        switch auth.aaguid {
        case AuthenticatorData.productionAAGUID:
            environment = "production"
        case AuthenticatorData.developmentAAGUID:
            guard allowDevelopment, app.allowDevelopment else { throw .environment }
            environment = "development"
        default:
            throw .aaguid
        }
        // 8. The credential id is the key identifier.
        guard auth.credentialID == keyID else { throw .credentialID }
        return Attested(appID: app.id, publicKey: publicKey, environment: environment,
                        receipt: root["attStmt"]?["receipt"]?.bytesValue)
    }

    enum AssertionRefusal: Error, Equatable {
        case malformed, signature, app, counter
    }

    /// Checks an assertion (`generateAssertion(_:clientDataHash:)`) with the stored key and returns its counter. The
    /// caller stores the counter only with a conditional update (`… WHERE counter < ?`), which settles races.
    func verifyAssertion(_ assertion: Data, clientDataHash: Data, publicKey: Data, appIDHash: Data,
                         lastCounter: UInt32) throws(AssertionRefusal) -> UInt32 {
        guard let map = try? MiniCBOR.decode(assertion),
              let signature = map["signature"]?.bytesValue,
              let authBytes = map["authenticatorData"]?.bytesValue,
              let auth = try? AuthenticatorData(assertion: authBytes)
        else { throw .malformed }
        // 1-2. nonce = SHA-256(authenticatorData ‖ clientDataHash); ECDSA P-256 over the nonce bytes:
        // `isValidSignature(_:for:)` hashes them once more with SHA-256, exactly as the Secure Enclave signed them.
        let nonce = Data(SHA256.hash(data: authBytes + clientDataHash))
        guard let key = try? P256.Signing.PublicKey(x963Representation: publicKey),
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(sig, for: nonce)
        else { throw .signature }
        // 3. The key's app.
        guard auth.rpIDHash == appIDHash else { throw .app }
        // 4. The counter only goes up.
        guard auth.counter > lastCounter else { throw .counter }
        return auth.counter
    }

    /// SEQUENCE { [1] EXPLICIT OCTET STRING } → the octet string; anything else throws.
    static func nonceInExtension(_ value: ArraySlice<UInt8>) throws -> Data {
        let node = try DER.parse(value)
        return try DER.sequence(node, identifier: .sequence) { nodes in
            try DER.explicitlyTagged(&nodes, tagNumber: 1, tagClass: .contextSpecific) { inner in
                Data(try ASN1OctetString(derEncoded: inner).bytes)
            }
        }
    }

    /// `SHA-256("<team id>.<bundle id>")`, the RP ID hash of an app.
    static func appIDHash(teamID: String, bundleID: String) -> Data {
        Data(SHA256.hash(data: Data("\(teamID).\(bundleID)".utf8)))
    }
}
