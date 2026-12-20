# Upstream

This repository started as a source snapshot of duckdb-postgres, without its history:

| | |
|---|---|
| Repository | https://github.com/duckdb/duckdb-postgres |
| Branch | `v2.0-cyanoptera` |
| Commit | `2314924bc61a5a358fa93f8ccd6077be26ed3f76` (2026-12-18) |
| DuckDB | v2.0.1 (`8d78114e90a53823803660bf821f6073ac87da8c`) |
| database-connector | `dae1bfe8a3c04fb093b2cae8dbf16ba4385b9071` |

Not taken over: upstream's `.github`, its tests (they need a real Postgres) and its helper scripts.

Every change made here is marked with a `SLACKERDB:` comment (`git grep -n SLACKERDB: src`), apart from the
renames of the extension, its functions (`postgres_*` → `slackerdb_*`), settings (`pg_*` → `slackerdb_*`),
secret, storage and catalog type (`postgres` → `slackerdb`).

## Checking upstream for fixes

The fork does not follow upstream's features. From time to time, look for security and correctness fixes:

```sh
git clone https://github.com/duckdb/duckdb-postgres /tmp/duckdb-postgres
git -C /tmp/duckdb-postgres log --oneline 2314924bc61a5a358fa93f8ccd6077be26ed3f76..origin/v2.0-cyanoptera
```

and port the ones that matter by hand. Update the commit above when the fork is brought up to a later one.
