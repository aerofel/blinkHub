import Fluent
import SQLKit

/// `advisory` (plan §5.5, §17 task 7): VAA and TCA. Change from the reviewed DDL: `subject` is 120 characters. The
/// decoded areas and track are in `product.attrs`, their outline in `product.geometry`.
struct M007_Advisory: SQLMigration {
    var name: String { "M007_Advisory" }

    var tables: [String] { ["advisory"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS advisory (
              product_id       BIGINT UNSIGNED NOT NULL PRIMARY KEY,
              wire_id          VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL UNIQUE,
              type             VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              centre           VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              issuer           VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              wmo_header       VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              subject          VARCHAR(120) NOT NULL,
              advisory_number  VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NULL,
              issued_at        DATETIME(6) NOT NULL,
              next_at          DATETIME(6) NULL,
              is_final         TINYINT(1) NOT NULL DEFAULT 0,
              position_lat     DOUBLE NULL,
              position_lon     DOUBLE NULL,
              CONSTRAINT ck_advisory_type CHECK (type IN ('vaa','tca')),
              CONSTRAINT fk_advisory_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
              KEY ix_advisory_subject (type, issuer, subject, issued_at),
              KEY ix_advisory_header (issuer, wmo_header, issued_at)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
