import Fluent
import Foundation
import SQLKit

struct M001_Provenance: SQLMigration {
    var name: String { "M001_Provenance" }

    var tables: [String] { ["worker_state", "writer_state", "feed_state", "ingestion_run", "source"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS source (
              id       SMALLINT UNSIGNED NOT NULL PRIMARY KEY,
              code     VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL UNIQUE,
              name     VARCHAR(100) NOT NULL,
              enabled  TINYINT(1) NOT NULL DEFAULT 1
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS ingestion_run (
              id             BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
              source_id      SMALLINT UNSIGNED NOT NULL,
              feed           VARCHAR(48) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              started_at     DATETIME(6) NOT NULL,
              finished_at    DATETIME(6) NULL,
              status         VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'running',
              http_status    SMALLINT NULL,
              bytes_in       BIGINT NULL,
              items_seen     INT NULL,
              items_new      INT NULL,
              items_changed  INT NULL,
              items_ended    INT NULL,
              window_from    DATETIME(6) NULL,
              window_to      DATETIME(6) NULL,
              error          TEXT NULL,
              CONSTRAINT ck_run_status CHECK (status IN ('running','ok','not-modified','partial','failed')),
              CONSTRAINT fk_run_source FOREIGN KEY (source_id) REFERENCES source (id),
              KEY ix_run_feed (source_id, feed, started_at)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS feed_state (
              source_id             SMALLINT UNSIGNED NOT NULL,
              feed                  VARCHAR(48) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              watermark             DATETIME(6) NULL,
              etag                  VARCHAR(255) NULL,
              last_modified         DATETIME(6) NULL,
              detail                JSON NULL,
              last_ok_at            DATETIME(6) NULL,
              consecutive_failures  INT NOT NULL DEFAULT 0,
              PRIMARY KEY (source_id, feed),
              CONSTRAINT fk_feed_source FOREIGN KEY (source_id) REFERENCES source (id)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS writer_state (
              name        VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL PRIMARY KEY,
              change_seq  BIGINT UNSIGNED NOT NULL DEFAULT 0,
              updated_at  DATETIME(6) NOT NULL
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS worker_state (
              name        VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL PRIMARY KEY,
              change_seq  BIGINT UNSIGNED NOT NULL DEFAULT 0,
              updated_at  DATETIME(6) NOT NULL
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            INSERT IGNORE INTO source (id, code, name) VALUES
              (1, 'noaa-awc', 'NOAA Aviation Weather Center'),
              (2, 'noaa-tg', 'NOAA/NWS Telecommunication Gateway'),
              (3, 'faa-nms', 'NOTAM provider'),
              (4, 'blinkhub', 'blinkHub')
            """,
            "INSERT IGNORE INTO writer_state (name, change_seq, updated_at) VALUES ('products', 0, \(bind: Date()))",
        ]
    }
}
