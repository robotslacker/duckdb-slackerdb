#!/usr/bin/env bash
# Loads a built slackerdb.duckdb_extension into the official DuckDB CLI of the
# release it was built for and runs scripts/smoke.sql.
#
#   scripts/validate-artifact.sh <duckdb version> <platform> <extension file>
#
# The CLI is downloaded once into .cache/duckdb-cli/<version>/<platform>.
set -euo pipefail

version=$1
platform=$2
extension=$3
root=$(cd "$(dirname "$0")/.." && pwd)

if ! grep -qx "$version" "$root/.github/duckdb-versions"; then
    echo "DuckDB $version is not listed in .github/duckdb-versions" >&2
    exit 1
fi
[ -f "$extension" ] || { echo "no extension at $extension" >&2; exit 1; }

case "$platform" in
    windows_*) exe=duckdb.exe ;;
    *) exe=duckdb ;;
esac
dir="$root/.cache/duckdb-cli/$version/$platform"
cli="$dir/$exe"
if [ ! -x "$cli" ]; then
    mkdir -p "$dir"
    asset="duckdb-cli-${platform//_/-}.tar.gz"
    curl -fsSL --retry 3 -o "$dir/$asset" "https://github.com/duckdb/duckdb/releases/download/$version/$asset"
    tar -xzf "$dir/$asset" -C "$dir"
    rm -f "$dir/$asset"
    chmod +x "$cli"
fi

reported=$("$cli" -csv -noheader -c "SELECT version();" | tr -d '\r')
if [ "$reported" != "$version" ]; then
    echo "the CLI reports DuckDB $reported, not $version" >&2
    exit 1
fi

# DuckDB takes forward slashes on every platform.
ext_path=$(cd "$(dirname "$extension")" && pwd)/$(basename "$extension")
case "$platform" in
    windows_*) ext_path=$(cygpath -m "$ext_path") ;;
esac

sed "s|\${EXTENSION}|${ext_path//\'/\'\'}|" "$root/scripts/smoke.sql" > "$dir/smoke.sql"
"$cli" -unsigned -bail -init /dev/null < "$dir/smoke.sql"
# Nothing listens on port 1: ATTACH (TYPE slackerdb) must get as far as libpq,
# which proves the storage extension is registered under that name.
attach_error=$(printf "LOAD '%s';\nATTACH 'host=127.0.0.1 port=1 connect_timeout=2' AS s (TYPE slackerdb);\n" \
    "${ext_path//\'/\'\'}" | "$cli" -unsigned -init /dev/null 2>&1 || true)
if ! grep -qi "connect" <<< "$attach_error" || grep -qi "storage type\|unrecognized" <<< "$attach_error"; then
    echo "ATTACH (TYPE slackerdb) did not fail at the connection: $attach_error" >&2
    exit 1
fi

echo "validated $extension on $platform with DuckDB $version"
