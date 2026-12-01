import Fluent
import SQLKit

/// Applications, attestation and devices (plan §5.5, §7).
struct M005_Apps: SQLMigration {
    var name: String { "M005_Apps" }

    var tables: [String] {
        ["device_token", "device", "attested_key", "attest_challenge", "apns_key", "app"]
    }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS app (
              id                 SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
              slug               VARCHAR(32)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL UNIQUE,
              team_id            VARCHAR(10)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              bundle_id          VARCHAR(155) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              app_id_sha256      BINARY(32) NOT NULL UNIQUE,
              allow_development  TINYINT(1) NOT NULL DEFAULT 0,
              apns_key_id        SMALLINT UNSIGNED NULL,
              apns_topic         VARCHAR(155) CHARACTER SET ascii COLLATE ascii_bin NULL,
              enabled            TINYINT(1) NOT NULL DEFAULT 1,
              created_at         DATETIME(6) NOT NULL,
              UNIQUE KEY uq_app_identity (team_id, bundle_id)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS apns_key (
              id               SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
              team_id          VARCHAR(10) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              key_id           VARCHAR(10) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              credential_name  VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              enabled          TINYINT(1) NOT NULL DEFAULT 1,
              created_at       DATETIME(6) NOT NULL,
              UNIQUE KEY uq_apns_key (team_id, key_id)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS attest_challenge (
              id          BINARY(16) NOT NULL PRIMARY KEY,
              challenge   BINARY(32) NOT NULL,
              purpose     VARCHAR(8) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              created_at  DATETIME(6) NOT NULL,
              expires_at  DATETIME(6) NOT NULL,
              used_at     DATETIME(6) NULL,
              KEY ix_challenge_expires (expires_at)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS attested_key (
              id               BINARY(16) NOT NULL PRIMARY KEY,
              app_id           SMALLINT UNSIGNED NOT NULL,
              key_id           BINARY(32) NOT NULL,
              public_key       VARBINARY(128) NOT NULL,
              environment      VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              counter          INT UNSIGNED NOT NULL DEFAULT 0,
              receipt          BLOB NULL,
              created_at       DATETIME(6) NOT NULL,
              last_assert_at   DATETIME(6) NULL,
              revoked_at       DATETIME(6) NULL,
              UNIQUE KEY uq_attested_key (app_id, key_id),
              CONSTRAINT ck_attested_env CHECK (environment IN ('production','development')),
              CONSTRAINT fk_attested_app FOREIGN KEY (app_id) REFERENCES app (id)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS device (
              id                   BINARY(16) NOT NULL PRIMARY KEY,
              app_id               SMALLINT UNSIGNED NOT NULL,
              attested_key_id      BINARY(16) NULL,
              platform             VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              app_version          VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NULL,
              apns_token           VARCHAR(200) CHARACTER SET ascii COLLATE ascii_bin NULL,
              apns_environment     VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NULL,
              live_activity_token  VARCHAR(200) CHARACTER SET ascii COLLATE ascii_bin NULL,
              label                VARCHAR(80) NULL,
              created_at           DATETIME(6) NOT NULL,
              updated_at           DATETIME(6) NOT NULL,
              last_seen_at         DATETIME(6) NULL,
              apns_invalid_at      DATETIME(6) NULL,
              revoked_at           DATETIME(6) NULL,
              UNIQUE KEY uq_device_key (attested_key_id),
              CONSTRAINT ck_device_platform CHECK (platform IN ('ios','macos')),
              CONSTRAINT fk_device_app FOREIGN KEY (app_id) REFERENCES app (id),
              CONSTRAINT fk_device_key FOREIGN KEY (attested_key_id) REFERENCES attested_key (id)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
            """
            CREATE TABLE IF NOT EXISTS device_token (
              id            BINARY(16) NOT NULL PRIMARY KEY,
              device_id     BINARY(16) NOT NULL,
              token_sha256  BINARY(32) NOT NULL UNIQUE,
              issued_at     DATETIME(6) NOT NULL,
              expires_at    DATETIME(6) NOT NULL,
              last_used_at  DATETIME(6) NULL,
              revoked_at    DATETIME(6) NULL,
              KEY ix_token_device (device_id),
              CONSTRAINT fk_token_device FOREIGN KEY (device_id) REFERENCES device (id) ON DELETE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
