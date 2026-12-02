import Fluent
import SQLKit

/// `subscription` and `subscription_event` (plan §5.5, §19 task 4). Changes from the reviewed DDL: `airports` and `firs`
/// are JSON lists (the matcher holds the live subscriptions in memory, so `subscription_location` is not needed); the
/// corridor is kept as an encoded polyline; `purged_seq` is the highest purged event (older positions answer 410);
/// `expired_at` records that the `subscription.expired` event was written. New tables only: the previous release
/// runs unchanged on the migrated schema.
struct M009_Subscription: SQLMigration {
    var name: String { "M009_Subscription" }

    var tables: [String] { ["subscription_event", "subscription"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS subscription (
              id                  BINARY(16) NOT NULL PRIMARY KEY,
              device_id           BINARY(16) NOT NULL,
              flight_key          VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              airports            JSON NOT NULL,
              firs                JSON NOT NULL,
              corridor            TEXT CHARACTER SET ascii COLLATE ascii_bin NULL,
              half_width_nm       SMALLINT UNSIGNED NOT NULL DEFAULT 300,
              package_created_at  DATETIME(6) NULL,
              limits              JSON NULL,
              products            JSON NOT NULL,
              valid_until         DATETIME(6) NOT NULL,
              last_seq            BIGINT UNSIGNED NOT NULL DEFAULT 0,
              purged_seq          BIGINT UNSIGNED NOT NULL DEFAULT 0,
              expired_at          DATETIME(6) NULL,
              created_at          DATETIME(6) NOT NULL,
              updated_at          DATETIME(6) NOT NULL,
              UNIQUE KEY uq_subscription (device_id, flight_key),
              KEY ix_subscription_valid (valid_until),
              CONSTRAINT fk_subscription_device FOREIGN KEY (device_id) REFERENCES device (id) ON DELETE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS subscription_event (
              subscription_id  BINARY(16) NOT NULL,
              seq              BIGINT UNSIGNED NOT NULL,
              event_id         BINARY(16) NOT NULL,
              kind             VARCHAR(24) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              icao             VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              ref              VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NULL,
              action           VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              issued_at        DATETIME(6) NULL,
              created_at       DATETIME(6) NOT NULL,
              significance     VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              last_minute      TINYINT(1) NOT NULL DEFAULT 0,
              product_id       BIGINT UNSIGNED NULL,
              PRIMARY KEY (subscription_id, seq),
              KEY ix_event_created (created_at),
              CONSTRAINT ck_event_action CHECK (action IN ('new','update','replace','cancel','remove')),
              CONSTRAINT ck_event_significance CHECK (significance IN ('info','caution','critical')),
              CONSTRAINT fk_event_subscription FOREIGN KEY (subscription_id) REFERENCES subscription (id) ON DELETE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
