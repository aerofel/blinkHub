import Foundation

/// The authenticator data of an App Attest attestation or assertion:
/// `rpIdHash (32) | flags (1) | signCount (4, big-endian) | [AAGUID (16) | credentialId length (2) | credentialId]`.
/// Only the fixed fields up to the credential id are read. Real attestations carry extra bytes after the key without
/// the "extensions present" flag being set (a lesson from the Offto server), so nothing beyond is parsed.
public struct AuthenticatorData: Sendable, Equatable {
    public var rpIDHash: Data
    public var flags: UInt8
    public var counter: UInt32
    /// Present in an attestation, absent in an assertion.
    public var aaguid: Data?
    public var credentialID: Data?

    public enum Problem: Error, Equatable, Sendable { case tooShort }

    /// `appattest` followed by seven zero bytes.
    public static let productionAAGUID = Data("appattest".utf8) + Data(repeating: 0, count: 7)
    /// `appattestdevelop`.
    public static let developmentAAGUID = Data("appattestdevelop".utf8)

    /// Reads the header of an assertion (37 bytes at least).
    public init(assertion data: Data) throws(Problem) {
        let a = [UInt8](data)
        guard a.count >= 37 else { throw Problem.tooShort }
        rpIDHash = Data(a[0 ..< 32])
        flags = a[32]
        counter = Self.bigEndian32(a[33 ..< 37])
        aaguid = nil
        credentialID = nil
    }

    /// Reads the header of an attestation, including the AAGUID and the credential id.
    public init(attestation data: Data) throws(Problem) {
        let a = [UInt8](data)
        guard a.count >= 55 else { throw Problem.tooShort }
        rpIDHash = Data(a[0 ..< 32])
        flags = a[32]
        counter = Self.bigEndian32(a[33 ..< 37])
        aaguid = Data(a[37 ..< 53])
        let idLength = Int(a[53]) << 8 | Int(a[54])
        guard a.count >= 55 + idLength else { throw Problem.tooShort }
        credentialID = Data(a[55 ..< 55 + idLength])
    }

    static func bigEndian32(_ b: ArraySlice<UInt8>) -> UInt32 { b.reduce(0) { $0 << 8 | UInt32($1) } }
}
