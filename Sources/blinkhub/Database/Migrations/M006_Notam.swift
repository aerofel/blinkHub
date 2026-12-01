import Fluent
import SQLKit

/// `notam` (plan §5.5, §16 task 4). Changes from the reviewed DDL: `series` and `ref_series` are VARCHAR(4) (series of
/// one or two letters, with room); `text_e` is MEDIUMTEXT and `schedule` TEXT (recorded texts exceed 64 KB and 400
/// characters); the limits are VARCHAR(80). There is no `notam_location`: the provider gives one feature per location,
/// so the location of a row is `product.location_icao`.
struct M006_Notam: SQLMigration {
    var name: String { "M006_Notam" }

    var tables: [String] { ["notam"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS notam (
              product_id        BIGINT UNSIGNED NOT NULL PRIMARY KEY,
              upstream_id       VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NULL UNIQUE,
              classification    VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'INTERNATIONAL',
              account_id        VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              series            VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              number            INT NOT NULL,
              year              SMALLINT NOT NULL,
              type              VARCHAR(1)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              ref_series        VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              ref_number        INT NULL,
              ref_year          SMALLINT NULL,
              ref_product_id    BIGINT UNSIGNED NULL,
              location          VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              affected_fir      VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              q_code            VARCHAR(5)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              q_traffic         VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              q_purpose         VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              q_scope           VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              q_lower_fl        SMALLINT NULL,
              q_upper_fl        SMALLINT NULL,
              q_lat             DOUBLE NULL,
              q_lon             DOUBLE NULL,
              q_radius_nm       SMALLINT NULL,
              valid_from        DATETIME(6) NOT NULL,
              valid_to          DATETIME(6) NULL,
              is_permanent      TINYINT(1) NOT NULL DEFAULT 0,
              is_estimated_end  TINYINT(1) NOT NULL DEFAULT 0,
              schedule          TEXT NULL,
              lower_limit       VARCHAR(80) NULL,
              upper_limit       VARCHAR(80) NULL,
              text_e            MEDIUMTEXT NULL,
              published_at      DATETIME(6) NOT NULL,
              upstream_updated  DATETIME(6) NULL,
              cancelled_at      DATETIME(6) NULL,
              CONSTRAINT ck_notam_type CHECK (type IN ('N','R','C')),
              CONSTRAINT fk_notam_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
              KEY ix_notam_number (series, number, year, location),
              KEY ix_notam_fir (affected_fir),
              KEY ix_notam_published (published_at)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
