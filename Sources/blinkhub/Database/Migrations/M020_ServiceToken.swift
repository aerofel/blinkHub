import Fluent
import SQLKit

/// Service tokens of the operator API (`/ops/v1`): trusted local tools, separate from device tokens. Only the SHA-256
/// of a token is stored. `name` is the consumer (several tokens may share it during a rotation; operator watches belong
/// to the name, not to one token). `scopes`: a comma-separated subset of `read`, `watch`. A new table only: the
/// previous release runs unchanged on the migrated schema. Numbered apart from the phase migrations (M0xx < M020).
struct M020_ServiceToken: SQLMigration {
    var name: String { "M020_ServiceToken" }

    var tables: [String] { ["service_token"] }

    var statements: [SQLQueryString] {
        [
            """
            CREATE TABLE IF NOT EXISTS service_token (
              id            BINARY(16) NOT NULL PRIMARY KEY,
              name          VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              token_sha256  BINARY(32) NOT NULL,
              scopes        VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
              note          VARCHAR(200) NULL,
              created_at    DATETIME(6) NOT NULL,
              expires_at    DATETIME(6) NULL,
              last_used_at  DATETIME(6) NULL,
              revoked_at    DATETIME(6) NULL,
              UNIQUE KEY uq_service_token_hash (token_sha256),
              KEY ix_service_token_name (name)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """,
        ]
    }
}
