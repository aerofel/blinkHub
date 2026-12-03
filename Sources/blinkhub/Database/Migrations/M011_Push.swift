import Fluent
import SQLKit

/// Push state (plan §20 task 4). `device.apns_token_at`: when the APNs token was registered (compared with the
/// timestamp of an APNs `410`); an index for clearing a token held by another device of the same app.
/// `subscription.push_seq`: the last event the push dispatcher has decided; set to `last_seq` for existing rows, so the
/// first start pushes nothing old. `push_background_at` / `push_owed`: the last background push, and a background push
/// waiting for its interval. Additive and repeatable: the previous release does not read or write these columns.
struct M011_Push: SQLMigration {
    var name: String { "M011_Push" }

    var tables: [String] { [] }

    var statements: [SQLQueryString] {
        [
            """
            ALTER TABLE device
              ADD COLUMN IF NOT EXISTS apns_token_at DATETIME(6) NULL AFTER apns_environment,
              ADD KEY IF NOT EXISTS ix_device_apns (app_id, apns_token)
            """,
            """
            ALTER TABLE subscription
              ADD COLUMN IF NOT EXISTS push_seq BIGINT UNSIGNED NOT NULL DEFAULT 0 AFTER purged_seq,
              ADD COLUMN IF NOT EXISTS push_background_at DATETIME(6) NULL AFTER push_seq,
              ADD COLUMN IF NOT EXISTS push_owed TINYINT(1) NOT NULL DEFAULT 0 AFTER push_background_at
            """,
            "UPDATE subscription SET push_seq = last_seq WHERE push_seq < last_seq",
        ]
    }
}
