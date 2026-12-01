import Fluent
import SQLKit

struct M003_Product: SQLMigration {
    var name: String { "M003_Product" }

    var tables: [String] { ["product_payload", "product"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS product (
              id             BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
              kind           VARCHAR(16)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              source_id      SMALLINT UNSIGNED NOT NULL,
              natural_key    VARCHAR(160) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              location_icao  VARCHAR(4)   CHARACTER SET ascii COLLATE ascii_bin NULL,
              raw            MEDIUMTEXT NOT NULL,
              raw_sha256     BINARY(32) NOT NULL,
              issued_at      DATETIME(6) NULL,
              valid_from     DATETIME(6) NULL,
              valid_to       DATETIME(6) NULL,
              status         VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'active',
              ended_at       DATETIME(6) NULL,
              superseded_by  BIGINT UNSIGNED NULL,
              is_test        TINYINT(1) NOT NULL DEFAULT 0,
              attrs          JSON NOT NULL DEFAULT '{}',
              geometry       JSON NULL,
              bbox_min_lat   DOUBLE NULL,
              bbox_max_lat   DOUBLE NULL,
              bbox_min_lon   DOUBLE NULL,
              bbox_max_lon   DOUBLE NULL,
              bbox_wraps     TINYINT(1) NOT NULL DEFAULT 0,
              first_run_id   BIGINT UNSIGNED NULL,
              last_run_id    BIGINT UNSIGNED NULL,
              fetched_at     DATETIME(6) NOT NULL,
              last_seen_at   DATETIME(6) NOT NULL,
              change_seq     BIGINT UNSIGNED NOT NULL,
              CONSTRAINT ck_product_status CHECK (status IN ('active','superseded','cancelled','expired')),
              CONSTRAINT fk_product_source FOREIGN KEY (source_id) REFERENCES source (id),
              UNIQUE KEY uq_product_identity (kind, source_id, natural_key),
              UNIQUE KEY uq_product_change (change_seq),
              KEY ix_product_active (status, kind, location_icao),
              KEY ix_product_valid_to (status, valid_to),
              KEY ix_product_ended (status, ended_at)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS product_payload (
              product_id  BIGINT UNSIGNED NOT NULL,
              format      VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              body        LONGTEXT NOT NULL,
              PRIMARY KEY (product_id, format),
              CONSTRAINT fk_payload_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
