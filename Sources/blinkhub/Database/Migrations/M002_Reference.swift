import Fluent
import SQLKit

struct M002_Reference: SQLMigration {
    var name: String { "M002_Reference" }

    var tables: [String] { ["watch_location", "location"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS location (
              id           INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
              kind         VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              icao         VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              iata         VARCHAR(3)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              name         VARCHAR(120) NULL,
              country      VARCHAR(2)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              lat          DOUBLE NULL,
              lon          DOUBLE NULL,
              elevation_m  INT NULL,
              has_metar    TINYINT(1) NOT NULL DEFAULT 0,
              has_taf      TINYINT(1) NOT NULL DEFAULT 0,
              source_id    SMALLINT UNSIGNED NULL,
              updated_at   DATETIME(6) NOT NULL,
              UNIQUE KEY uq_location (kind, icao),
              CONSTRAINT ck_location_kind CHECK (kind IN ('aerodrome','fir','station'))
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS watch_location (
              kind        VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              icao        VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              note        VARCHAR(200) NULL,
              created_at  DATETIME(6) NOT NULL,
              PRIMARY KEY (kind, icao)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
