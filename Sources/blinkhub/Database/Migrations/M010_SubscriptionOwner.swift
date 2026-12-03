import Fluent
import SQLKit

/// Subscription owners other than devices (plan §19): `owner_kind` (`device`, or `operator` for the operator tools'
/// watches and alert rules) and `owner_ref` (the owner's own name for it). A device subscription keeps `device_id`;
/// another owner leaves it NULL and names itself in `owner_ref`. Additive and repeatable: existing rows become
/// `device`, and the previous release keeps inserting device subscriptions through the defaults.
struct M010_SubscriptionOwner: SQLMigration {
    var name: String { "M010_SubscriptionOwner" }

    var tables: [String] { [] }

    var statements: [SQLQueryString] {
        [
            """
            ALTER TABLE subscription
              ADD COLUMN IF NOT EXISTS owner_kind VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL
                DEFAULT 'device' AFTER id,
              ADD COLUMN IF NOT EXISTS owner_ref VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NULL AFTER owner_kind,
              MODIFY device_id BINARY(16) NULL
            """,
            """
            ALTER TABLE subscription ADD UNIQUE KEY IF NOT EXISTS uq_subscription_owner (owner_kind, owner_ref, flight_key)
            """,
            """
            ALTER TABLE subscription ADD CONSTRAINT IF NOT EXISTS ck_subscription_owner CHECK (
              (owner_kind = 'device' AND device_id IS NOT NULL) OR (owner_kind <> 'device' AND owner_ref IS NOT NULL))
            """,
        ]
    }
}
