# Included by DuckDB's build system: the extensions to build.

duckdb_extension_load(slackerdb
    SOURCE_DIR ${CMAKE_CURRENT_LIST_DIR}
)

# json is used by the sqllogictests
duckdb_extension_load(json)
