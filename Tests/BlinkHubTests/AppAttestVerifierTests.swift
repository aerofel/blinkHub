import BlinkHubCore
import Crypto
import Foundation
import Testing
import X509

@testable import blinkhub

struct AppAttestVerifierTests {
    let fixture: AppAttestFixture
    let clientDataHash = Data(SHA256.hash(data: Data("challenge".utf8)))
    let apps = [AppAttestFixture.app(1, AppAttestFixture.appIDA), AppAttestFixture.app(2, AppAttestFixture.appIDB)]

    init() throws {
        fixture = try AppAttestFixture()
    }

    @Test func `Apple's sample attestation validates against the real root at an injected time`() async throws {
        let s = AppleSampleAttestation.self
        let roots = try #require(AppleAppAttestRoot.certificates())
        let app = AppAttestFixture.app(7, s.appID)
        let verifier = AppAttestVerifier(roots: roots, allowDevelopment: false, now: { s.validAt })
        let result = try await verifier.verifyAttestation(object: try s.object(), keyID: s.keyID,
                                                          clientDataHash: s.clientDataHash, apps: [app])
        #expect(result.appID == 7)
        #expect(Data(SHA256.hash(data: result.publicKey)) == s.keyID)
        #expect(result.environment == "production")
        #expect(result.receipt != nil)

        // Another app, or three days later (the leaf has expired), refuses the same object.
        await #expect(throws: AppAttestVerifier.Refusal.unknownApp) {
            try await verifier.verifyAttestation(object: try s.object(), keyID: s.keyID,
                                                 clientDataHash: s.clientDataHash, apps: apps)
        }
        let late = AppAttestVerifier(roots: roots, allowDevelopment: false, now: { s.validAt + 3 * TestCA.day })
        await #expect(throws: AppAttestVerifier.Refusal.chain) {
            try await late.verifyAttestation(object: try s.object(), keyID: s.keyID,
                                             clientDataHash: s.clientDataHash, apps: [app])
        }
    }

    @Test func `A valid test attestation passes and identifies its app`() async throws {
        let object = try fixture.attestation(clientDataHash: clientDataHash)
        let result = try await fixture.verifier().verifyAttestation(object: object, keyID: fixture.keyID,
                                                                    clientDataHash: clientDataHash, apps: apps)
        #expect(result.appID == 1)
        #expect(result.publicKey == fixture.publicKey)

        var forB = AppAttestFixture.Options()
        forB.appID = AppAttestFixture.appIDB
        let objectB = try fixture.attestation(clientDataHash: clientDataHash, forB)
        let resultB = try await fixture.verifier().verifyAttestation(object: objectB, keyID: fixture.keyID,
                                                                     clientDataHash: clientDataHash, apps: apps)
        #expect(resultB.appID == 2)
    }

    @Test func `An attestation for app B is not accepted as app A`() async throws {
        var forB = AppAttestFixture.Options()
        forB.appID = AppAttestFixture.appIDB
        let objectB = try fixture.attestation(clientDataHash: clientDataHash, forB)
        await #expect(throws: AppAttestVerifier.Refusal.unknownApp) {
            try await fixture.verifier().verifyAttestation(object: objectB, keyID: fixture.keyID,
                                                           clientDataHash: clientDataHash, apps: [apps[0]])
        }
    }

    enum Tamper: String, CaseIterable, Sendable {
        case wrongChallenge, unknownApp, nonZeroCounter, developmentEnvironment, unknownAAGUID, keyIDMismatch,
             credentialIDMismatch, brokenChain, expiredCertificate, wrongFormat, notCBOR

        var expected: AppAttestVerifier.Refusal {
            switch self {
            case .wrongChallenge: .nonce
            case .unknownApp: .unknownApp
            case .nonZeroCounter: .counter
            case .developmentEnvironment: .environment
            case .unknownAAGUID: .aaguid
            case .keyIDMismatch: .keyID
            case .credentialIDMismatch: .credentialID
            case .brokenChain, .expiredCertificate: .chain
            case .wrongFormat: .format
            case .notCBOR: .malformed
            }
        }
    }

    @Test(arguments: Tamper.allCases)
    func `Every tampered attestation fails with its own refusal`(_ tamper: Tamper) async throws {
        var o = AppAttestFixture.Options()
        // The object is made for this hash; the server checks it against the hash of its own challenge.
        var madeFor = clientDataHash
        var object: Data? = nil
        switch tamper {
        case .wrongChallenge: madeFor = Data(SHA256.hash(data: Data("another".utf8)))
        case .unknownApp: o.appID = "ZZZZZ99999.aero.blink.unknown"
        case .nonZeroCounter: o.counter = 1
        case .developmentEnvironment: o.aaguid = AuthenticatorData.developmentAAGUID
        case .unknownAAGUID: o.aaguid = Data(repeating: 7, count: 16)
        case .keyIDMismatch: o.leafKey = P256.Signing.PrivateKey()
        case .credentialIDMismatch: o.credentialID = Data(repeating: 1, count: 32)
        case .brokenChain: o.issuer = try TestCA.root("Unrelated root").issueCA("Unrelated CA")
        case .expiredCertificate: o.leafNotAfter = AppAttestFixture.now - TestCA.day / 2
        case .wrongFormat: o.fmt = "packed"
        case .notCBOR: object = Data("not cbor".utf8)
        }
        let attestation = try object ?? fixture.attestation(clientDataHash: madeFor, o)
        await #expect(throws: tamper.expected) {
            try await fixture.verifier().verifyAttestation(object: attestation, keyID: fixture.keyID,
                                                           clientDataHash: clientDataHash, apps: apps)
        }
    }

    @Test func `Development keys pass only when the instance and the app allow them`() async throws {
        var o = AppAttestFixture.Options()
        o.aaguid = AuthenticatorData.developmentAAGUID
        let object = try fixture.attestation(clientDataHash: clientDataHash, o)
        let devApp = [AppAttestFixture.app(1, AppAttestFixture.appIDA, allowDevelopment: true)]
        let result = try await fixture.verifier(allowDevelopment: true)
            .verifyAttestation(object: object, keyID: fixture.keyID, clientDataHash: clientDataHash, apps: devApp)
        #expect(result.environment == "development")
        await #expect(throws: AppAttestVerifier.Refusal.environment) {
            try await fixture.verifier(allowDevelopment: false)
                .verifyAttestation(object: object, keyID: fixture.keyID, clientDataHash: clientDataHash, apps: devApp)
        }
    }

    @Test func `Assertions verify, and a replayed or foreign one is refused`() throws {
        let hash = Data(SHA256.hash(data: Data("{\"challenge\":\"x\"}".utf8)))
        let appHash = apps[0].appIDHash
        let v = fixture.verifier()
        let a1 = try fixture.assertion(clientDataHash: hash, counter: 1)
        #expect(try v.verifyAssertion(a1, clientDataHash: hash, publicKey: fixture.publicKey, appIDHash: appHash,
                                      lastCounter: 0) == 1)
        #expect(throws: AppAttestVerifier.AssertionRefusal.counter) {
            try v.verifyAssertion(a1, clientDataHash: hash, publicKey: fixture.publicKey, appIDHash: appHash,
                                  lastCounter: 1)
        }
        #expect(throws: AppAttestVerifier.AssertionRefusal.signature) {
            try v.verifyAssertion(a1, clientDataHash: Data(repeating: 0, count: 32), publicKey: fixture.publicKey,
                                  appIDHash: appHash, lastCounter: 0)
        }
        let forged = try fixture.assertion(clientDataHash: hash, counter: 2, signer: P256.Signing.PrivateKey())
        #expect(throws: AppAttestVerifier.AssertionRefusal.signature) {
            try v.verifyAssertion(forged, clientDataHash: hash, publicKey: fixture.publicKey, appIDHash: appHash,
                                  lastCounter: 0)
        }
        let otherApp = try fixture.assertion(clientDataHash: hash, counter: 3, appID: AppAttestFixture.appIDB)
        #expect(throws: AppAttestVerifier.AssertionRefusal.app) {
            try v.verifyAssertion(otherApp, clientDataHash: hash, publicKey: fixture.publicKey, appIDHash: appHash,
                                  lastCounter: 0)
        }
    }

    @Test func `Device id is derived from the key id`() {
        let keyID = Data(repeating: 0xAB, count: 32)
        let id = DeviceCredentials.deviceID(keyID: keyID)
        let expected = Array(SHA256.hash(data: Data("blinkhub-device-v1".utf8) + keyID)).prefix(16)
        #expect(withUnsafeBytes(of: id.uuid) { Array($0) } == Array(expected))
        #expect(DeviceCredentials.newToken().count == 43)
    }

    @Test(arguments: [Data([0xbf]), Data([0x9f, 0x01, 0xff]), Data([0xa2, 0x61, 0x61, 0x01, 0x61, 0x61, 0x02]),
                      Data([0x5a, 0xff, 0xff, 0xff, 0xff])])
    func `CBOR reader refuses indefinite lengths, duplicate keys and forged lengths`(_ bytes: Data) {
        #expect(throws: MiniCBOR.Problem.self) { try MiniCBOR.decode(bytes) }
    }
}
