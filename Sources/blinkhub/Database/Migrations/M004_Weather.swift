import Fluent
import SQLKit

/// `metar`, `taf`, `sigmet` (plan §5.5). Deviation: `sigmet.series` and `sigmet.cancels_series` are VARCHAR(16), not
/// VARCHAR(8): US domestic series such as `WHISKEY 1` or `NOVEMBER 12` are longer than eight characters.
struct M004_Weather: SQLMigration {
    var name: String { "M004_Weather" }

    var tables: [String] { ["sigmet", "taf", "metar"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS metar (
              product_id    BIGINT UNSIGNED NOT NULL PRIMARY KEY,
              station       VARCHAR(4) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              observed_at   DATETIME(6) NOT NULL,
              report_type   VARCHAR(5) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'METAR',
              is_corrected  TINYINT(1) NOT NULL DEFAULT 0,
              is_auto       TINYINT(1) NULL,
              visibility_m  INT NULL,
              ceiling_ft    INT NULL,
              wind_dir_deg  SMALLINT NULL,
              wind_kt       SMALLINT NULL,
              gust_kt       SMALLINT NULL,
              temp_c        FLOAT NULL,
              dewpoint_c    FLOAT NULL,
              qnh_hpa       FLOAT NULL,
              CONSTRAINT ck_metar_type CHECK (report_type IN ('METAR','SPECI')),
              CONSTRAINT fk_metar_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
              KEY ix_metar_station (station, observed_at)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS taf (
              product_id        BIGINT UNSIGNED NOT NULL PRIMARY KEY,
              station           VARCHAR(4) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              issued_at         DATETIME(6) NOT NULL,
              valid_from        DATETIME(6) NOT NULL,
              valid_to          DATETIME(6) NOT NULL,
              is_amended        TINYINT(1) NOT NULL DEFAULT 0,
              is_corrected      TINYINT(1) NOT NULL DEFAULT 0,
              is_cancelled      TINYINT(1) NOT NULL DEFAULT 0,
              min_visibility_m  INT NULL,
              min_ceiling_ft    INT NULL,
              CONSTRAINT fk_taf_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
              KEY ix_taf_station (station, issued_at)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS sigmet (
              product_id      BIGINT UNSIGNED NOT NULL PRIMARY KEY,
              wire_id         VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL UNIQUE,
              class           VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'sigmet',
              fir             VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              fir_name        VARCHAR(80) NULL,
              issuer          VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              series          VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              area_index      SMALLINT NOT NULL DEFAULT 0,
              hazard          VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              qualifier       VARCHAR(80) NULL,
              observed        TINYINT(1) NULL,
              base_fl         SMALLINT NULL,
              top_fl          SMALLINT NULL,
              move_dir        VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              move_kt         SMALLINT NULL,
              intensity       VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NULL,
              valid_from      DATETIME(6) NOT NULL,
              valid_to        DATETIME(6) NOT NULL,
              undrawn         VARCHAR(400) NULL,
              cancels_series  VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NULL,
              cancelled_at    DATETIME(6) NULL,
              CONSTRAINT ck_sigmet_class CHECK (class IN ('sigmet','airmet','gairmet')),
              CONSTRAINT fk_sigmet_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
              KEY ix_sigmet_fir (fir, series),
              KEY ix_sigmet_valid (valid_to)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
