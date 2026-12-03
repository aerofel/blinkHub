import Fluent
import SQLKit

/// Snapshot bundles (plan §21 task 3): the snapshot JSON of one minute, compressed once with Brotli 11, kept 1 h for
/// resumable downloads. Deleted with their subscription. A new table only: the previous release ignores it.
struct M012_Bundle: SQLMigration {
    var name: String { "M012_Bundle" }

    var tables: [String] { ["bundle"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS bundle (
              id               CHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL PRIMARY KEY,
              device_id        BINARY(16) NOT NULL,
              subscription_id  BINARY(16) NOT NULL,
              plain_sha256     BINARY(32) NOT NULL,
              body_sha256      BINARY(32) NOT NULL,
              plain_size       INT UNSIGNED NOT NULL,
              last_seq         BIGINT UNSIGNED NOT NULL,
              as_of            DATETIME(6) NOT NULL,
              body             MEDIUMBLOB NOT NULL,
              created_at       DATETIME(6) NOT NULL,
              expires_at       DATETIME(6) NOT NULL,
              KEY ix_bundle_reuse (subscription_id, plain_sha256),
              KEY ix_bundle_expires (expires_at),
              CONSTRAINT fk_bundle_subscription FOREIGN KEY (subscription_id) REFERENCES subscription (id)
                ON DELETE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
