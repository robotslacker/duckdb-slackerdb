# duckdb-slackerdb 设计方案（评审稿）

- 状态：已评审（2026-12-20），决策见 §9；实施进度和 M0 实测结果见 §10
- 日期：2026-12-20
- 基线：duckdb-postgres `v2.0-cyanoptera` 分支 @ `2314924`（其 duckdb 子模块 = `8d78114`，即 DuckDB v2.0.1）
- 目标服务端：slackerdb dbserver（内核 DuckDB 2.0.1，`duckdb_jdbc 2.0.1.0`）

---

## 1. 背景与目标

slackerdb 在 DuckDB 之上实现了基本完整的 PostgreSQL 通讯协议（包括 Extended Query、二进制 COPY IN/OUT、`pg_catalog` 仿真）。
用官方 duckdb-postgres 扩展（`postgres_scanner`）ATTACH slackerdb 时：

| 能力 | 官方扩展 + slackerdb | 本项目目标 |
|---|---|---|
| ATTACH / 元数据加载 | ✅ | ✅ |
| SELECT | ✅ | ✅ |
| INSERT / COPY FROM（本地文件 → slackerdb 表） | 应可用（走 `COPY ... FROM STDIN (FORMAT binary)`），需验证 | ✅ |
| COPY TO（slackerdb 表 → 本地文件） | ✅（就是一次扫描） | ✅ |
| UPDATE | ❌ | ✅ |
| DELETE | ❌ | ✅ |
| `postgres_query(...)` / `postgres_execute(...)` | ✅ | ✅（本扩展中改名为 `slackerdb_query(...)` / `slackerdb_execute(...)`） |
| MERGE INTO | ❌（依赖行标识） | ✅（附带收益，不作为验收硬指标） |

**目标**：交付 DuckDB 可加载扩展 `slackerdb.duckdb_extension`，在 DuckDB v2.0.1 下支持上表全部 ✅ 项，并可通过 GitHub Actions 手动触发编译。

**非目标**（本期不做）：
- 对真实 PostgreSQL 的兼容。本扩展只面向 slackerdb，PG 专属的优化路径可以直接删掉。
- 多连接并行扫描（slackerdb 不支持 `pg_export_snapshot`，没办法在多个连接间共享快照，见 §3.4）。
- 分区表、继承表（slackerdb 的 `pg_inherits` 是空表）。
- 向 DuckDB 社区仓库发布。

---

## 2. 现状分析：UPDATE / DELETE 为什么失败

### 2.1 官方扩展的行标识模型

duckdb-postgres 把 PG 的 `ctid`（物理位置 `(page, offset)`）当作 DuckDB 的 `rowid`：

1. **扫描时取 ctid**：`postgres_scanner.cpp` `WriteColumnNames()` 遇到 `COLUMN_IDENTIFIER_ROW_ID` 就在 SELECT 列表里写 `ctid`（只在 DML 计划里 `emit_ctid=true` 时这样做）。
2. **解码 ctid**：二进制读取器（`postgres_binary_reader.cpp:130`、`postgres_binary_parser.cpp:245`）和文本读取器（`postgres_text_reader.cpp` `ConvertCTID`）把 6 字节的 `tid` 编码成 `BIGINT`，即 `page << 16 | offset`。
3. **DELETE**：`postgres_delete.cpp` 把 rowid 还原成 `'(page,offset)'`，然后发 `DELETE FROM t WHERE ctid IN ('(0,1)', ...)`。
4. **UPDATE**：`postgres_update.cpp` 先发 `CREATE LOCAL TEMPORARY TABLE upd(... , __page_id_string VARCHAR) ON COMMIT DROP`，用二进制 COPY 把新值和 ctid 字符串灌进这张临时表，再发 `UPDATE t SET ... FROM upd WHERE t.ctid = __page_id_string::TID`。
5. **并行扫描**：根据 `pg_class.relpages` 按 `WHERE ctid BETWEEN '(a,0)'::tid AND '(b,0)'::tid` 切分任务，多个连接靠 `pg_export_snapshot()` 共享快照。
6. **过滤下推**：rowid 上的过滤条件被翻译成 `ctid` 上的条件（`postgres_filter_pushdown.cpp:211`）。

### 2.2 与 slackerdb（DuckDB 内核）的不兼容点

已在本机 DuckDB v2.0.1 CLI 上实测：

| 官方扩展发出的 SQL | DuckDB / slackerdb | 结论 |
|---|---|---|
| `SELECT ctid ...` / `WHERE ctid ...` / `::tid` | 没有 ctid 列，也没有 tid 类型 | ❌ 根本原因 |
| `CREATE LOCAL TEMPORARY TABLE` | `syntax error at or near "local"` | ❌ |
| `... ON COMMIT DROP` | `syntax error at or near "drop"` | ❌ |
| `pg_export_snapshot()`、`pg_current_snapshot()`、`pg_current_xact_id_if_assigned()` | slackerdb 没有实现（源码里 grep 不到） | ❌ 有的在 TryQuery 里，有的会直接报错 |
| `SELECT rowid, * FROM t` | ✅ DuckDB 原生伪列，类型就是 BIGINT | 可以替代 ctid |
| `DELETE FROM t WHERE rowid IN (0,1)` | ✅ | 可用 |
| `CREATE TEMPORARY TABLE u(...)` + `UPDATE t SET b=u.b FROM u WHERE t.rowid=u.__row_id` | ✅ | 可用 |
| `BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ` | ✅（slackerdb 的 `TransactionSql` 接受它，DuckDB 本身就是快照隔离） | 可用 |
| 二进制 `COPY ... FROM STDIN` / `COPY (...) TO STDOUT` | ✅（`CopyDoneRequest` 里的 BinaryRowSink 和 `CopyOutBinaryEncoder`） | 可用 |

---

## 3. 核心方案：用 DuckDB `rowid` 替代 PG `ctid`

思路：slackerdb 的表本身就是 DuckDB 表（或 DuckLake 表），自带一个 BIGINT 类型、在事务快照内稳定唯一的 `rowid` 伪列。所以**客户端这边的 rowid 不再是编码过的 ctid，直接就是服务端的 rowid**，原样往返，不做任何编解码。

### 3.1 新增实例类型 `SLACKERDB`

在 `postgres_version.hpp` 的 `PostgresInstanceType` 里新增 `SLACKERDB`，ATTACH 时**固定**设为这个类型（本扩展只连 slackerdb，不依赖 `version()` 字符串去识别）。

好处：上游已经有大量 `type_v != POSTGRES && type_v != AURORA` 这样的分支，会自动跳过 PG 专属查询：
- `PostgresTransaction::HasWritten()` 直接返回 true，不再调用 `pg_current_xact_id_if_assigned()`
- `PostgresTableSet::GetSnapshotQuery()` 返回空，不再调用 `pg_current_snapshot()`

剩下的 PG 专属路径统一用 `IsSlackerDB()` 显式关掉，详见 §4。

### 3.2 扫描：输出 rowid

- `WriteColumnNames()`：`COLUMN_IDENTIFIER_ROW_ID` 改为输出 `rowid`（`emit_ctid` 改名为 `emit_rowid`，语义不变：只在 DML 计划里输出，其他情况输出 `NULL`）。
- 读取器：新增 `PostgresTypeAnnotation::ROWID`，或者删掉 CTID 分支，按普通 `int8` 解码。二进制读取器按 8 字节 int8 解码，文本读取器按整数解析。
- 过滤下推：virtual column 的列名从 `"ctid"` 改为 `"rowid"`。

### 3.3 DML

| 操作 | 改造后发往 slackerdb 的 SQL |
|---|---|
| DELETE | `DELETE FROM "s"."t" WHERE rowid IN (r1, r2, ...)`（保留上游按约 3000 字符分批的逻辑） |
| UPDATE | ① `CREATE TEMPORARY TABLE "update_data_<uuid>"(<cols>, __row_id BIGINT)`<br>② `COPY "update_data_<uuid>" FROM STDIN (FORMAT binary)`<br>③ `UPDATE "s"."t" SET c = u.c FROM "update_data_<uuid>" u WHERE "t".rowid = u.__row_id`<br>④ `DROP TABLE "update_data_<uuid>"`（显式删除，替代 `ON COMMIT DROP`；Finalize 和异常路径都要删） |
| INSERT / COPY FROM | 沿用上游的 `COPY ... FROM STDIN (FORMAT binary)`，不改 |
| MERGE INTO | 上游通过通用的 rowid 列组合 UPDATE/DELETE/INSERT 实现，跟着 §3.3 自动生效 |

`VerifyAffectedRows()`（检查影响行数不超过选中行数）保留。rowid 唯一，这个检查仍然有意义。

### 3.4 一致性前提

rowid 只在**同一个事务快照内**稳定（DuckDB 的 checkpoint/vacuum 之后可能重新分配）。上游的 DML 计划本来就满足这个前提：
- `MaterializePostgresScans()` 把 DML 子树里的扫描设成 `max_threads=1`、`can_use_main_thread=true`，扫描和 DML 走**同一个事务连接**；
- 事务以 `BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ` 开启，对应 slackerdb 那边的一个 DuckDB 事务。

所以"扫描拿到的 rowid"和"UPDATE/DELETE 用到的 rowid"在同一个快照里。§7 中的 R1 和 R2 要用测试把这个前提坐实。

### 3.5 扫描并行度

- 去掉 ctid 分片：`parallel_scans_supported = false`，`pages_approx = 0`，删掉 `pg_use_ctid_scan` 设置项。
- 跳过 `pg_export_snapshot()`：SLACKERDB 类型下不调用。
- 也就是说，一次表扫描就是一条 `COPY (SELECT ...) TO STDOUT (FORMAT binary)`。DuckDB 侧单线程消费。slackerdb 服务端本身是 DuckDB 多线程执行，所以瓶颈主要在网络和编码上，本期可以接受。
- 将来可选：按 `rowid BETWEEN a AND b` 分片。但多个连接之间没有共享快照，读到的数据会不一致，除非 slackerdb 提供快照导出能力。本期不做。

---

## 4. 改动清单（相对上游）

| # | 文件 | 改动 |
|---|---|---|
| C1 | `CMakeLists.txt`、`extension_config.cmake`、`src/postgres_extension.cpp` | `TARGET_NAME postgres_scanner` 改为 `slackerdb`；`DUCKDB_CPP_EXTENSION_ENTRY(slackerdb, ...)`；StorageExtension、Secret 类型和 ATTACH `TYPE` 改为 `slackerdb`；SQL 函数 `postgres_*` 全部改为 `slackerdb_*`（`slackerdb_query`、`slackerdb_execute`、`slackerdb_scan`……），设置项 `pg_*` 改为 `slackerdb_*`（D2） |
| C2 | `src/include/postgres_version.hpp`、`src/postgres_connection.cpp`、`src/storage/postgres_catalog.cpp` | 新增 `PostgresInstanceType::SLACKERDB`，ATTACH 时固定使用 |
| C3 | `src/postgres_scanner.cpp` | 输出 `rowid` 而不是 ctid；删掉 ctid 分片和 `pg_export_snapshot`；`emit_ctid` 改名为 `emit_rowid` |
| C4 | `src/postgres_binary_reader.cpp`、`src/postgres_binary_parser.cpp`、`src/postgres_text_reader.cpp`、`src/include/postgres_utils.hpp` | 行标识按 int8 解码，删掉 CTID 编解码 |
| C5 | `src/postgres_filter_pushdown.cpp` | 行标识过滤列名 `ctid` 改为 `rowid` |
| C6 | `src/storage/postgres_delete.cpp` | `WHERE rowid IN (...)`，删掉 `tableoid` 分支 |
| C7 | `src/storage/postgres_update.cpp` | 临时表 DDL（不带 `LOCAL`、`ON COMMIT DROP`），`__row_id BIGINT`，`WHERE t.rowid = u.__row_id`，显式 DROP |
| C8 | `src/storage/postgres_table_entry.cpp` | `HasTableOidRowId()` 恒为 false；加载表时如果发现**用户列名为 `rowid`**（会遮蔽 DuckDB 伪列），把该表标记为"不支持 UPDATE/DELETE"并给出明确报错 |
| C9 | `src/storage/postgres_transaction.cpp`、`src/storage/postgres_table_set.cpp` | 通过 SLACKERDB 类型跳过 `pg_current_*` 系列查询（多数靠 C2 自动生效，个别显式判断） |
| C10 | `src/postgres_extension.cpp` | 删掉或隐藏 PG 专属设置项（`pg_use_ctid_scan`、`pg_pages_per_task`） |
| C11 | `test/sql/slackerdb/*.test` | 新的回归用例（§6） |
| C12 | `.github/workflows/*`、`.github/duckdb-versions` | CI（§5.3） |
| C13 | `README.md` | 用法与限制说明 |

代码风格约定：每处偏离上游的地方加 `// SLACKERDB:` 注释，方便以后合并上游时用 grep 找出来。

---

## 5. 工程方案

### 5.1 仓库组织（D1：已定为 A 的简化版）

| 方案 | 做法 | 优点 | 缺点 |
|---|---|---|---|
| **A. Git 分叉（推荐）** | 以上游 `v2.0-cyanoptera@2314924` 为基，导入完整源码和历史，我们的改动作为独立 commit 放在上面；`git remote add upstream`，升级时 rebase 或 merge | 结构与上游一致，可以直接套用 extension-ci-tools；能在 IDE 里调试；`git diff upstream/<base>` 就是全部改动 | 升级时需要人工处理冲突 |
| B. 补丁序列（moraine 处理 ducklake 的方式） | 仓库只放 `patches/duckdb-postgres/00xx-*.patch`，CMake 用 FetchContent 拉取上游指定提交并 `git apply` | 改动面一目了然，与 moraine 一致 | 改名（C1）涉及很多文件，补丁量大；嵌套的 database-connector 子模块、vcpkg overlay ports 都要额外处理；调试不方便 |

**决策**：采用 A 的简化版：把上游 `v2.0-cyanoptera@2314924` 的源码作为快照直接导入本仓库，不保留上游历史，改动直接叠在上面。`UPSTREAM.md` 记录基线 commit，并说明怎样定期检查上游的安全修复（`git log 2314924..upstream/v2.0-cyanoptera`，需要的修复手工 cherry-pick 过来）。以后基本不再跟踪上游的功能演进。

原推荐理由：本项目的改动横跨扩展名、读取器、DML，属于"魔改"而不是打几个小补丁；而且上游 v2.0 分支变化很快（12 月 18、19 日连续提交），A 方案的 rebase 工具链更成熟。现有仓库只有一个 README commit，可以用 `--allow-unrelated-histories` 合入，或者直接重置。

### 5.2 目录结构

```
duckdb-slackerdb/
├── duckdb/                  # 子模块 @ 8d78114 (v2.0.1)
├── extension-ci-tools/      # 子模块，与 CI 引用的 ref 保持一致
├── database-connector/      # 子模块（上游依赖）
├── src/                     # 上游源码 + SLACKERDB 改动
├── test/sql/slackerdb/      # 新增回归用例
├── vcpkg.json, vcpkg_ports/ # libpq（沿用上游）
├── docs/DESIGN.md           # 本文
├── .github/duckdb-versions  # 构建矩阵（每行一个 DuckDB 版本），沿用 moraine 的约定
└── .github/workflows/
    ├── build-{linux-amd64,linux-arm64,osx-arm64,windows-amd64}.yml  # 各平台手动触发
    ├── build.yml / validate.yml   # 被调用的公共流程
    └── debug-build.yml            # 手动触发：RelWithDebInfo
```

### 5.3 CI（参照 moraine `slackerdb` 分支的 fork-* 系列）

原则：**每个平台一个 workflow，全部手动触发**（只有 `workflow_dispatch`，没有 push 或 PR 触发），不发布、不需要 secrets。

| 文件 | 触发方式 | 作用 |
|---|---|---|
| `build-linux-amd64.yml` | workflow_dispatch（输入 `ref`，可选） | 调用 `build.yml`，platform=linux_amd64 |
| `build-linux-arm64.yml` | 同上 | platform=linux_arm64 |
| `build-osx-arm64.yml` | 同上 | platform=osx_arm64 |
| `build-windows-amd64.yml` | 同上 | platform=windows_amd64 |
| `build.yml` | workflow_call | plan → build → validate（见下） |
| `validate.yml` | workflow_call，也可手动触发（输入 platform、source_run_id） | 在对应平台的 runner 上把产物 `LOAD` 进官方 DuckDB CLI，跑冒烟脚本 |

`build.yml` 的结构照抄 moraine 的 `fork-build.yml`：
- **plan**：checkout `ref`；读 `.github/duckdb-versions` 生成 DuckDB 版本矩阵（shell 实现，替代 moraine 的 `cargo xtask version-matrix`）；把"除目标平台外的所有平台"拼成 `exclude_archs`；在 step summary 里写明构建的 commit。
- **build**：`uses: duckdb/extension-ci-tools/.github/workflows/_extension_distribution.yml@71304ce…`，传 `extension_name: slackerdb`、`override_repository`/`override_ref`、`exclude_archs`、ccache 配置；不开 Rust。产物名为 `slackerdb-v2.0.1-extension-<platform>`。
- **validate**：runner 映射与 moraine 一致（linux_amd64→ubuntu-24.04，linux_arm64→ubuntu-24.04-arm，osx_arm64→macos-15，windows_amd64→windows-2025）。下载产物和官方 v2.0.1 CLI，执行 `scripts/smoke.sql`（`LOAD`，检查 `slackerdb_query` 已注册，用 `TYPE slackerdb` 尝试 ATTACH 一个不存在的地址并断言报错信息）。用 bash 脚本实现，替代 moraine 的 `cargo xtask validate-release-artifact`。

各 workflow 设置 `concurrency: build-<platform>-<ref>`、`cancel-in-progress: true`。

**debug-build.yml**：照搬 moraine 的结构（手动触发，`make reldebug`，上传带符号的扩展），删掉 Rust 相关步骤。

**e2e**：~~在 CI 中构建并启动 slackerdb，跑 `test/sql/slackerdb` 回归~~。2026-12-20 决定不做（D7）。回归只在本地连 slackerdb 运行（README「Tests」一节）。CI 的 validate 只验证扩展能加载、注册正确，不连 slackerdb。

**发布**：本期不做。产物没有签名，加载时需要 `duckdb -unsigned` 或 `SET allow_unsigned_extensions=true`。

### 5.4 本地开发

```
GEN=ninja make            # build/release/extension/slackerdb/slackerdb.duckdb_extension
SLACKERDB_TEST_DSN='host=127.0.0.1 port=4309 dbname=... user=...' make test
```

---

## 6. 测试计划

在 `test/sql/slackerdb/` 下新增用例（`require-env SLACKERDB_TEST_DSN`）：

| 用例 | 内容 |
|---|---|
| attach_basic | ATTACH、`SHOW TABLES`、`DESCRIBE`、DETACH |
| select_types | 全类型往返：int/bigint/decimal/varchar/bool/date/timestamp/timestamptz/uuid/blob/json/list；NULL；空表 |
| select_filter | 过滤、投影下推；`count(*)` |
| insert_copy | `INSERT INTO s.t SELECT ...`；`COPY s.t FROM 'x.csv'`；`COPY s.t TO 'x.parquet'`；`COPY FROM DATABASE` |
| delete | 全表删、按条件删、超过 3000 字符分批的大批量删除、删 0 行 |
| update | 单列、多列、表达式、`SET col = DEFAULT`、大批量；验证临时表已被 DROP |
| dml_txn | `BEGIN; UPDATE; DELETE; ROLLBACK` 回滚正确；同一事务内先 DELETE 再 UPDATE（R1） |
| concurrency | 两个会话：A 开启事务并 UPDATE，B 同时 DELETE + CHECKPOINT，A 的 rowid 不错位（R2） |
| rowid_column | 用户表含 `rowid` 列时，UPDATE/DELETE 给出明确报错（C8） |
| query_execute | `slackerdb_query('s', 'select ...')`、`slackerdb_execute('s', 'create table ...')` |
| merge_into | 基本的 MERGE INTO（非硬指标） |
| ducklake_table | slackerdb 以 DuckLake/moraine 为存储时的 UPDATE/DELETE（R4） |

---

## 7. 风险与对策

| # | 风险 | 对策 |
|---|---|---|
| R1 | 事务内 rowid 不稳定（例如同一事务中先 DELETE、再按旧 rowid UPDATE） | DuckDB 事务内的 rowid 不会重排，用 dml_txn 用例验证 |
| R2 | 其他会话 checkpoint/vacuum 重新分配 rowid | DuckDB 有活跃事务时不会改写其快照可见的行组；用 concurrency 用例验证。**前提：slackerdb 一个 PG 会话固定绑定一个 DuckDB 连接**（M0 时在源码里确认） |
| R3 | 用户列名为 `rowid`，遮蔽伪列 | C8 检测并拒绝 DML |
| R4 | DuckLake 表的 rowid 语义（UPDATE 后是否保留） | DuckLake 有 row lineage，rowid 稳定；ducklake_table 用例验证 |
| R5 | slackerdb 的 COPY IN 写临时表（`temp` schema）的路径未覆盖 | M0 先手工验证，不通就在 slackerdb 侧修复（也就是在那个仓库里提 issue 或 PR） |
| R6 | 上游 v2.0 分支持续变化，合并有冲突 | 固定基线 commit；改动用 `// SLACKERDB:` 标注；升级 DuckDB 版本时才同步上游 |
| R7 | 函数名或设置项与官方 postgres 扩展冲突 | 已消除：D2 全部改用 `slackerdb_*` 前缀，可以与官方扩展同进程加载 |
| R8 | 无签名扩展的分发 | 文档写明 `allow_unsigned_extensions`；签名作为后续事项 |

---

## 8. 里程碑

| 阶段 | 内容 | 产出 |
|---|---|---|
| M0 POC（0.5–1 天） | 用 psql 直连 slackerdb，手工执行 §3.3 的全部 SQL（含二进制 COPY 到临时表）；确认 R2 和 R5 的前提 | POC 记录，写进本文附录 |
| M1 分叉与改名 | 导入上游，完成 C1，本地编译，`LOAD slackerdb` 和 SELECT 可用 | 可加载的扩展 |
| M2 行标识改造 | C2–C10 | UPDATE/DELETE 可用 |
| M3 回归 | C11，本地连 slackerdb 全部用例通过 | 测试报告 |
| M4 CI | build.yml 和 debug-build.yml，手动触发后能出多平台产物 | Actions 运行链接 |
| ~~M5~~ | ~~e2e.yml，CI 中自动起 slackerdb 回归~~ | 取消（D7） |

---

## 9. 评审决策（2026-12-20）

| # | 议题 | 决策 |
|---|---|---|
| D1 | 仓库组织 | 改动直接叠在上游源码之上（快照导入，不保留上游历史）。以后基本不参考上游，只定期检查上游有没有需要同步的安全修复 |
| D2 | 命名 | `ATTACH '...' AS s (TYPE slackerdb)`；函数为 `slackerdb_query(...)`，其余函数和设置项一律使用 `slackerdb_` 前缀 |
| D3 | DuckDB 版本 | 只支持 v2.0.1。以后跟随 DuckDB 新版本，不支持旧版本 |
| D4 | 编译平台 | linux_amd64、linux_arm64、osx_arm64、windows_amd64 |
| D5 | 修改 slackerdb | 允许。需要的服务端修复直接在 slackerdb 仓库里做 |
| D6 | CI 形态 | 参照 moraine `slackerdb` 分支：每个平台一个手动触发的 workflow，共用 `build.yml` 和 `validate.yml`（§5.3） |
| D7 | e2e | 不做 CI 中起 slackerdb 的回归；回归在本地连 slackerdb 运行（2026-12-20） |

---

## 10. 实施记录（2026-12-20）

### 10.1 M0 实测：官方扩展连接 slackerdb

用本机 DuckDB v2.0.1 CLI、官方 postgres 扩展，连本地 slackerdb 0.2.3（dbserver 当前 main 分支构建）：

| 现象 | 原因 | 处理 |
|---|---|---|
| 简单的 `UPDATE ... WHERE a=1` 和 `DELETE` **能成功** | 上游 v2.0 新增的 remote pushdown 把整条语句直接下推给了服务端，不需要 ctid | 保留 pushdown |
| 不能整条下推的 UPDATE/DELETE（例如 `SET b = b \|\| '!'`）报 `Referenced column "ctid" not found` | §2 的根本原因 | §3 的 rowid 方案 |
| 关掉 pushdown 后 INSERT 报 `column ""a"" of relation "t0" does not exist` | **slackerdb**：`COPY "main"."t0" ("a", "b") FROM STDIN` 的列名没有去引号 | 已在 slackerdb 修复（S1） |
| ATTACH 之后类型全错：int→double、bigint→timestamp、bool→time、blob→timestamp | **slackerdb**：DuckDB 2.0 的 `pg_attribute.atttypid` 已经是 PG oid，`duck_catalog.pg_attribute` 又按 1.x 的内部序号翻译了一遍 | 已在 slackerdb 修复（S2） |

### 10.2 设计之外新增的改动

| # | 位置 | 改动 |
|---|---|---|
| C14 | `src/postgres_connection.cpp` | 版本取自启动参数 `server_version`（`PQserverVersion`，slackerdb 报 15.0），不再执行 `SELECT version(), ... pg_settings`；实例类型固定为 SLACKERDB |
| C15 | `src/postgres_utils.cpp` | staleness 查询默认关闭：它读 catalog 行的 `xmin`，slackerdb 没有这一列 |
| C16 | `src/postgres_sql_writer.cpp`、`src/storage/postgres_insert.cpp`、`src/postgres_filter_pushdown.cpp` | BLOB 字面量改用 `from_hex('..')`。PG 的 `decode('..','hex')` 和 `'\x..'::BYTEA` 在 DuckDB 里都会被读成别的字节（`'\x0102'` 读成 01 '0' '2`），pushdown 的 INSERT 会写坏数据，过滤会静默查不到行 |
| C17 | `src/postgres_extension.cpp` | 不再注册 hstore 和 DuckLake 统计函数（slackerdb 没有 hstore，后者是给 Postgres 里的 DuckLake catalog 用的）；日志类型改名为 `SlackerDBQueryLog`，内部状态键改名为 `slackerdb_extension`，避免与官方扩展冲突 |

UPDATE 的临时表沿用上游的 **TEXT** 格式 COPY（不是 §3.3 写的 binary）。已测通。

### 10.3 slackerdb 侧的修改（D5，在 `~/work/slackerdb` 工作区，未提交）

| # | 文件 | 修改 |
|---|---|---|
| S1 | `dbserver/.../sql/CopyProtocolHandler.java` | COPY IN 列清单去引号后再与表的列比较 |
| S2 | `dbserver/.../server/SlackerCatalog.java` | `duck_catalog.pg_attribute`：atttypid 不再按 1.x 序号翻译，只把 DuckDB 自有的 TINYINT(16395)→int2、HUGEINT(16434)→numeric；DECIMAL 的 typmod 换算改按 1700 判断 |
| S3 | `dbserver/.../message/request/CopyDoneRequest.java` | 文本类 COPY 忽略末尾单独一行的 `\.`（PG 的 end-of-data 标记，扩展写 UPDATE 临时表时会发） |

S2 遗留：`pg_type_raw` 里为 1.x 补的几行（oid 13/14/19/25）在 2.0 下已经没有意义，其中 oid 19 在 PG 里是 `name`，被补成了 `timestamp`。本次没动，建议在 slackerdb 侧清理。

### 10.4 进度

| 阶段 | 状态 |
|---|---|
| M0 | 完成（§10.1） |
| M1 分叉与改名 | 完成。本地 macOS arm64 编译通过 |
| M2 行标识改造 | 完成 |
| M3 回归 | `test/sql/slackerdb/` 共 6 个文件、145 个断言，连本地 slackerdb 全部通过。并发用例（R2）和 DuckLake 存储用例（R4）还没写 |
| M4 CI | 完成。2026-12-20 四个平台首次手动触发全部通过：构建和 validate 都成功（run 50650615987 linux_amd64、50650620948 linux_arm64、50650624457 osx_arm64、50650627704 windows_amd64） |
| M5 e2e | 取消（D7） |
