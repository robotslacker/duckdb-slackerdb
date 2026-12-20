# duckdb-slackerdb

A DuckDB extension that attaches a [slackerdb](https://gitee.com/RobotSlacker/slackerdb) server, a DuckDB
server speaking the PostgreSQL protocol, and reads and writes its tables: SELECT, INSERT, UPDATE, DELETE,
COPY, MERGE INTO and `slackerdb_query(...)`.

It is a fork of [duckdb-postgres](https://github.com/duckdb/duckdb-postgres) (see [UPSTREAM.md](UPSTREAM.md)).
The official extension identifies the rows of a table by the Postgres `ctid`, which a DuckDB server does not
have: UPDATE and DELETE fail whenever the statement cannot be pushed down whole. This extension identifies
them by the DuckDB `rowid` of the row in slackerdb. See [docs/DESIGN.md](docs/DESIGN.md).

Built for DuckDB v2.0.1 on linux_amd64, linux_arm64, osx_arm64 and windows_amd64.

## Usage

The build is not signed: start DuckDB with `-unsigned`, or `SET allow_unsigned_extensions = true`.

```sql
LOAD '/path/to/slackerdb.duckdb_extension';
ATTACH 'host=127.0.0.1 port=4309 dbname=mydb user=main' AS s (TYPE slackerdb);

SELECT * FROM s.main.orders;
UPDATE s.main.orders SET status = 'done' WHERE id = 42;
DELETE FROM s.main.orders WHERE status = 'cancelled';
COPY s.main.orders FROM 'orders.csv' (HEADER);
COPY s.main.orders TO 'orders.parquet';

SELECT * FROM slackerdb_query('s', 'SELECT count(*) FROM orders');
CALL slackerdb_execute('s', 'CREATE TABLE t(id INTEGER)');
```

The schema of the tables of slackerdb is `main`. The settings of the extension are named `slackerdb_*`
(`SELECT * FROM duckdb_settings() WHERE name LIKE 'slackerdb%'`), its functions `slackerdb_*`, so none of its names is one of the official postgres extension (loading
both into one process has not been tested yet).

## Limitations

- A scan is a single query on a single connection: slackerdb cannot share a snapshot between connections.
- A table with a column named `rowid` cannot be updated or deleted from unless the statement is pushed down
  whole (the column hides the rowid).
- RETURNING is not supported for UPDATE and DELETE.

## Building

```sh
git submodule update --init --recursive
VCPKG_TOOLCHAIN_PATH=<vcpkg>/scripts/buildsystems/vcpkg.cmake GEN=ninja make release
# build/release/extension/slackerdb/slackerdb.duckdb_extension
```

A local build is stamped with the DuckDB commit; to load it into the released v2.0.1 CLI build with
`OVERRIDE_GIT_DESCRIBE=v2.0.1`, or use `build/release/duckdb`.

CI: each platform has its own workflow, started by hand (Actions → "Build Linux x86-64" … → Run workflow).
The build is kept as a run artifact and validated in the official DuckDB CLI.

## Tests

The tests need a running slackerdb:

```sh
SLACKERDB_TEST_DSN='host=127.0.0.1 port=4309 dbname=mydb user=main' \
  build/release/test/unittest --test-dir . "test/sql/slackerdb/*"
```

## License

MIT, as duckdb-postgres (see LICENSE).
