import Fluent
import SQLKit

/// `telegram_chat` and `telegram_watch` (plan §5.5, §9.3, §17 task 7).
struct M008_Telegram: SQLMigration {
    var name: String { "M008_Telegram" }

    var tables: [String] { ["telegram_watch", "telegram_chat"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS telegram_chat (
              chat_id      BIGINT NOT NULL PRIMARY KEY,
              chat_type    VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              title        VARCHAR(255) NULL,
              language     VARCHAR(8) CHARACTER SET ascii COLLATE ascii_bin NULL,
              created_at   DATETIME(6) NOT NULL,
              last_seen_at DATETIME(6) NULL,
              blocked_at   DATETIME(6) NULL
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS telegram_watch (
              chat_id     BIGINT NOT NULL,
              icao        VARCHAR(4) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              kinds       VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'metar,taf',
              created_at  DATETIME(6) NOT NULL,
              PRIMARY KEY (chat_id, icao),
              KEY ix_telegram_watch_icao (icao),
              CONSTRAINT fk_watch_chat FOREIGN KEY (chat_id) REFERENCES telegram_chat (chat_id)
                ON DELETE CASCADE ON UPDATE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
