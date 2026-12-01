import Fluent
import Foundation
import Testing
import Vapor

@testable import blinkhub

extension DatabaseTests {
    @Suite struct AdminCommandTests {
        @Test func `app add stores the SHA-256 of team dot bundle and refuses a duplicate`() async throws {
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                let a = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA,
                                               bundleID: AppAttestFixture.bundleA, allowDevelopment: false,
                                               on: app.db, now: Date())
                #expect(a.appIDSHA256.data == AppAttestVerifier.appIDHash(teamID: AppAttestFixture.teamA,
                                                                          bundleID: AppAttestFixture.bundleA))
                await #expect(throws: CommandFailure.self) {
                    try await AppAdmin.add(slug: "alpha-again", teamID: AppAttestFixture.teamA,
                                           bundleID: AppAttestFixture.bundleA, allowDevelopment: false, on: app.db,
                                           now: Date())
                }
                // A second app side by side.
                _ = try await AppAdmin.add(slug: "bravo", teamID: AppAttestFixture.teamB,
                                           bundleID: AppAttestFixture.bundleB, allowDevelopment: true, on: app.db,
                                           now: Date())
                #expect(try await AppModel.query(on: app.db).count() == 2)
                await #expect(throws: CommandFailure.self) {
                    try await AppAdmin.add(slug: "Bad Slug", teamID: "x", bundleID: "y", allowDevelopment: false,
                                           on: app.db, now: Date())
                }
            }
        }

        @Test func `device create returns a token once and stores only its hash`() async throws {
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA,
                                           bundleID: AppAttestFixture.bundleA, allowDevelopment: false,
                                           on: app.db, now: Date())
                let created = try await DeviceAdmin.create(appSlug: "alpha", label: "simulator", platform: nil,
                                                           on: app.db, now: Date())
                #expect(created.token.count == 43)
                let rows = try await DeviceTokenModel.query(on: app.db).all()
                #expect(rows.count == 1)
                #expect(rows[0].tokenSHA256.data == DeviceCredentials.hash(token: created.token))
                #expect(rows[0].deviceID == created.deviceID)
                let device = try #require(try await DeviceModel.find(created.deviceID, on: app.db))
                #expect(device.attestedKeyID == nil)
                #expect(device.label == "simulator")
            }
        }
    }
}
