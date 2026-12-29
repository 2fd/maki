# Maki: spec

A native database client for macOS, with a CLI (`makisql`) so that agents can query the same connections. Each query of an agent is shown and confirmed before it runs, with Touch ID or with a button, unless the connection allows it without asking.

This document is the construction guide. Each feature has an ID; the code, the tests and the reviews refer to those IDs.

- **Working name:** app `Maki`, bundle `dev.frami.maki`, CLI `makisql`. They are changed in `AppIdentity` and `scripts/build-app.sh`. In nightly all three have a suffix (see 7.1): the code and the texts always use `AppIdentity`, never the name written by hand.
- **Language:** English, for the app, its code, its documentation and the notes of its releases.
- **Platform:** macOS 26+, Swift 6 (strict concurrency), SwiftUI with AppKit where it is needed (grid and editor).
- **Third-party dependencies:** none.
- **Inspiration:** the layout and the flows of TablePro. TablePro is AGPL-3.0: its code is not read or copied, and its name and icons are not used. Its texts, documentation and screenshots are not copied either.
- **License:** MIT. No AGPL or GPL code comes in, not even translated or closely rewritten. The rule also applies to agents.

## 1. Decisions

| # | Decision | Reason |
|---|---|---|
| D1 | The app is the only one that knows credentials and opens connections. `makisql` only talks to the app, through a Unix socket. | An agent never sees a password and cannot skip the approval. |
| D2 | One approval per execution, except for the actions that the connection has in `Allow`. An action that asks can be approved for a while, for the same agent or terminal (APR-9), and it covers the lesser ones (APR-10). | It is what was requested: to see each query and confirm it, or to decide beforehand which ones not to. |
| D3 | The access of agents is the **CLI mode** of each connection: a matrix of `Read`, `Update` and `Delete` by `Deny`, `Ask` and `Allow` (see CLI mode, in section 5). New ones start with `Read` in `Ask` and the rest in `Deny`. | A safe default without friction, and deleting does not come together with updating. |
| D4 | What is in `Deny` is rejected **without** showing the window. With any access, a command that the parser of the app cannot read does not show it either: it comes back as a syntax error, with its position. | It avoids approvals out of fatigue. |
| D5 | Read-only is applied twice: our own classifier and a restriction of the engine (`READ ONLY` transaction), where the server offers it (see D14). When in doubt, it is rejected. | Neither of the two layers is enough alone. |
| D6 | Our own network protocols on top of Network.framework. | A minimal supply chain surface in the process that keeps the credentials: the only third-party library is the one of D16. Also, results in text format, which show any type. |
| D7 | The connection strings (host, user, password and everything else) are stored in a single Keychain item. No connection data stays on disk: the activity log stores the errors with the server, the user, the project and the cloud account replaced by marks. The statement is stored as the agent wrote it, without its secrets. | If the config were a JSON file on disk, an agent could edit it and give itself permissions, or redirect the host to steal the password. |
| D8 | The Keychain does not ask for the macOS password in normal use: the app reads the item once per execution, keeps it in memory and is signed with an Apple certificate. | macOS recognizes the app by its signature. With an ad-hoc signature, each build is a new app and it asks again. |
| D9 | There are two channels, `prod` and `nightly`, which are separate apps. | A nightly can be tested without risking the connections or the everyday app. |
| D10 | Postgres dumps are made by the `pg_dump` and `pg_restore` of the user; those of MySQL, MongoDB and Redis, by the app. | The schema of Postgres cannot be fully rebuilt from the catalog without the risk of an incomplete backup. In the other engines the server gives its own definition. |
| D11 | The file of a dump requested by an agent is opened by `makisql`, which passes the descriptor to the app. The app never opens a path that an agent gave it. | If the app opened it, an agent in a sandbox could make it overwrite or read any file of the user. |

## 2. Engines

| Engine | Compatible | Protocol | Authentication |
|---|---|---|---|
| PostgreSQL | CockroachDB, Neon, Supabase, Timescale, Yugabyte, Redshift, PgBouncer | Wire v3 | SCRAM-SHA-256, MD5, cleartext (only with TLS) |
| MySQL | MariaDB, TiDB, Aurora, PlanetScale/Vitess (without read-only sessions, see D14) | Text protocol 4.1+ | `caching_sha2_password`, `mysql_native_password` |
| Redis | Valkey, KeyDB, Dragonfly, Upstash, ElastiCache | RESP2/RESP3 | `AUTH` with and without an ACL user |
| Memcached | ElastiCache, Memorystore | Text | none (SASL is out of v1) |
| MongoDB | Atlas, DocumentDB, FerretDB | `OP_MSG` + BSON | SCRAM-SHA-256, SCRAM-SHA-1 |

- **ENG-1** TLS with the modes `disable`, `prefer`, `require`, `verify-ca`, `verify-full`; optional custom CA. `verify-ca` requires a custom CA: with the public ones, without looking at the name, anyone who has a domain could pass for the server. The content of the file decides it, not its path. Postgres and MySQL negotiate STARTTLS.
- **ENG-2** SSH tunnel with the `/usr/bin/ssh` of the system (it uses `~/.ssh/config`, the agent and the keys). No SSH password in v1. TLS validates against the original host, not against `127.0.0.1`.
- **ENG-3** Connection and query timeouts, and real cancellation on the server (`CancelRequest`, `KILL QUERY`, `killOp`; in Redis and Memcached the connection is closed). Closing a window or quitting also cancels, and waits up to 5 s for the server to confirm that it stopped.
- **ENG-4** Automatic reconnection of interactive sessions that dropped. A statement that may have run is never retried, nor does it run in a database other than the one that its tab shows: if the database no longer exists, it fails until the user chooses another one.
- **ENG-5** Row limit in streaming: when the limit is reached, the read is cut and the result is marked as truncated.

### New services and engines

| Connection | Engine | Transport | What guarantees read-only |
|---|---|---|---|
| SQLite file | `sqlite` | libsqlite3 of the system | SQLite: file opened read-only, and an authorizer |
| Cloudflare D1 | `sqlite` | REST API | the app; also the server, if the token for agents is *D1 Read* |
| Turso and libSQL | `sqlite` | Hrana over HTTPS | the app; also the server, if the token for agents is read-only |
| BigQuery | `bigquery` | REST API v2 | BigQuery: token with the `bigquery.readonly` permission, and a previous dry run |
| Aurora, RDS, PlanetScale, Cloud SQL, AlloyDB, Neon, Supabase | `postgres` or `mysql` | the usual one | the same as the engine; in PlanetScale MySQL nothing runs in read-only |
| MongoDB Atlas | `mongodb` | the usual one | the app; also the server, if the user can only read |

**Decisions**
- **D12** The engine defines the language and the rules; the service defines how to get there. D1 and Turso are SQLite with another transport.
- **D13** A connection can have **separate credentials for agents** (user and password, or token). If it has them, agents use only those. It is the way for the server to also guarantee read-only, in any engine.
- **D14** The interface tells "the server guarantees it" apart from "the app guarantees it", per connection. It only says the former when the app has checked it; when in doubt, the latter. To approve a request it uses what the last session of that connection said, so the first one since the app opened says the latter, except in BigQuery. It is checked again before running: if the server no longer guarantees it, it does not run. Vitess (PlanetScale for MySQL) does not confirm that a transaction is read-only, so neither the reads of agents in a read-only session (MODE-4) nor the `Read-only` safe mode (RO-3) run there, and the Test warns about it.
- **D15** The app does not store or ask for general cloud credentials. For the login with IAM it uses the official CLI that is already installed (`aws`, `gcloud`), never a command written by hand nor one that comes in a pasted string.
- **D16** The only third-party library in the app is `sqlparser` (Apache 2.0, in Rust), at an exact version, so that an attack has to fool two readers that were written separately. It does not decide alone: either of the two is enough to reject. Before changing the version, the tests of `Rust/maki-sql` and of `DBPolicy` are run.

**Connections**
- **SVC-1** The engine picker becomes a service picker: PostgreSQL, MySQL, SQLite, Cloudflare D1, Turso, BigQuery, Redis, Memcached, MongoDB. The form shows the fields of each one.
- **SVC-2** A parameter of the string that lowers security if it is ignored (`sslcrl`, `gssencmode=require`, `require_auth`, `sslcert` without its file, …) prevents connecting until it is resolved, in any engine where the driver does not apply it. PostgreSQL applies `channel_binding`, `target_session_attrs`, `options` and the others of PG-2. The app warns about the rest of the ones that are not used. If two parameters or variables ask for different things about TLS, the one that protects more wins. From a block of variables, everything about TLS for the same server is read. A text with `hostaddr` always warns which address it goes to, because the host name does not say it.
- **SVC-3** The placeholders that the panels leave (`<password>`, `<db_password>`, `[YOUR-PASSWORD]`, `<username>`) are detected, and the form asks for that value.
- **SVC-4** Vaults stored by earlier versions still open. An earlier version that finds new connections says so and does not touch them.
- **SVC-5** The credentials for agents are entered in the agents section of the form, with the command or the screen where they are created for each service. A pasted string that goes to another server, or to another address of the same name, clears the ones that were there. The token of a service is never passed to another.

**Local SQLite**
- **LITE-1** It is added by dropping a file, choosing it or pasting: a path, `sqlite:///…`, `sqlite:…`, `file:…`, `jdbc:sqlite:…`. From a URI only `mode=ro` and `immutable` are respected. It never creates a file.
- **LITE-2** Read-only: file opened read-only, defensive mode, and an authorizer that denies everything except reading. It rejects `ATTACH`, `VACUUM INTO`, `load_extension`, any `PRAGMA` that modifies, and reading raw pages (`sqlite_dbpage`), which would show deleted rows. If the defensive mode cannot be confirmed, agents have no access. Limits: 1 GiB of temporary files for an agent that reads, and never more than what leaves 1 GiB of the disk free; `LIKE` patterns of up to 500 bytes, 250 for an agent; values of up to 512 MiB, 16 MiB for an agent; and 1.5 GiB of memory for what SQLite builds at once, 256 MiB for an agent. A dump or a restore can use 4 GiB. If those memory limits cannot be set, agents have no access either.
- **LITE-3** It coexists with the app that owns the file: it waits up to 5 s if the file is busy, does not leave reads open and never replaces the file. It warns if the file has several names (hard links) or if the WAL mode does not allow reading it. Agents, dumps and restores do not use a file with several names, nor one that is reached through a link, because it may be another file. The form stores the real path even if a link is chosen.
- **LITE-4** An encrypted or damaged file is explained as such. Databases from others are treated as hostile data.
- **LITE-5** The tests run against the real SQLite of the system.

**D1 and Turso**
- **D1-1** What can be pasted: a block of variables (`CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_DATABASE_ID`, `CLOUDFLARE_D1_TOKEN` or `CLOUDFLARE_API_TOKEN`), the URL of the API, `wrangler.toml` or `wrangler.jsonc`. A Global API Key is rejected: it gives access to the whole account.
- **D1-2** D1 has no read-only transactions and no cancellation. An interrupted write is reported as "not known if it ran" and is never retried. If an approved read (a query, a dump, or what the session asks when it opens) reports written rows, it is logged, the access of agents is paused, and the app says so in an alert, in the menu and in Settings > CLI mode, until the user turns it back on.
- **D1-3** Integers greater than 2^53 come rounded from the API: where the app writes the query, it asks for them as text; elsewhere it marks them as approximate.
- **D1-4** It shows the rows read, because D1 charges and limits by that. It does not count rows or scan tables unless asked: there is a “Count rows” button.
- **TUR-1** What can be pasted: `libsql://…?authToken=…`, `https://…`, or the pair `TURSO_DATABASE_URL` and `TURSO_AUTH_TOKEN`. A token never travels over `http`, except to the Mac itself.
- **TUR-2** In read-only, before running a statement it asks the server if it only reads, and runs it inside a transaction that ends in `ROLLBACK`.

**BigQuery**
- **BQ-1** Access with a service account key (the JSON is dropped), with the `gcloud` login (Application Default Credentials) or by impersonating a service account. The `gcloud` login needs the `bigquery.readonly` scope, which does not come by default: the form, the errors and the README give the same command. What can be pasted is `bigquery://project/dataset` or the JDBC format. The URLs that a JSON brings are ignored: the app only talks to Google hosts.
- **BQ-2** Each query first goes through a free dry run (`dryRun`). The approval window shows the data that it will read, the estimated cost at the on-demand price, the project that pays and the region. If it cannot be known, it says "cost unknown". In the window of a connection, what may read more than 1 GiB, or whose cost nobody can know (a view that calls a model, or a dry run that could not be done), asks for confirmation with that same information; the rest runs without asking. The dry run is repeated right before running: if it reads over 10% or 256 MiB more, costs over 10% or one cent more, or the project, the region or the type of statement changed, it does not run (`terms_changed`). The activity log stores the estimate, what was read and what is charged, without the project that pays (D7). If BigQuery does not say how much it charges, the log says "Unknown".
- **BQ-3** Data limit per query and per connection, 1 GiB by default; BigQuery rejects what goes over it. For an agent, it is rejected before asking the user, and in the window the query does not run. Raising it requires biometrics.
- **BQ-4** Read-only: only statements that BigQuery classifies as `SELECT`, with a token that cannot write, checked when connecting. It rejects `EXTERNAL_QUERY`, remote functions, the AI ones (`AI.*`, the `ML.*` that generate cost, and `VECTOR_SEARCH` except with a list of numbers), the ones that use Cloud KMS or Earth Engine, and legacy SQL. The same applies inside a view or a function. The sessions of agents and the read-only ones also reject data from another region and names that the app cannot look up.
- **BQ-5** Browsing tables uses the free listing; a view needs a query, and the cost is announced first. Asking for it again is accepting it, and only counts if it was asked after the cost was shown.
- **BQ-6** Tables are shown without editing in v1.

**Managed Postgres and MySQL**
- **PG-1** Client certificate in PEM or PKCS#12, for every engine with TLS. The key is stored in the vault, not as a path.
- **PG-2** `sslrootcert=system`, `sslnegotiation=direct`, `channel_binding`, `connect_timeout`, `hostaddr`, `options`, several hosts with `target_session_attrs`, and Unix sockets (the ones that Cloud SQL Auth Proxy creates).
- **PG-3** The Amazon RDS CAs come with the app. With `verify-full` they are valid together with those of the system; with `verify-ca`, only they are.
- **PG-4** Login with IAM in Aurora, RDS and Cloud SQL: it asks the `aws` or `gcloud` CLI for the token for each connection, only with verified TLS. The tokens are not stored. AlloyDB with IAM uses another type of token and is not supported.
- **PG-5** Dumps: `pg_dump` does not work over a transaction pooler; it is detected and the direct host is suggested.

**MongoDB Atlas**
- **ATL-1** It accepts everything that the Connect button gives: `mongodb+srv://`, the list of hosts, the command `mongosh "…" --apiVersion 1 --username …`, the ones of `mongodump` and `mongorestore`, Compass, private endpoints, and the SQL Interface (`jdbc:mongodb…`).
- **ATL-2** `loadBalanced=true`, X.509 with the single PEM that Atlas downloads, `readPreference` tags in order, and a new SRV resolution when reconnecting.
- **ATL-3** Data Federation and Online Archive: they are detected, and no automatic counts or samples are made, because they are charged. A count can be requested by hand, as in D1.
- **ATL-4** The limits of the Free and Flex clusters are explained in words.
- **ATL-5** OIDC and AWS IAM in MongoDB are out of v1, and this is explained when they are pasted.

**Dumps of the new services**

| Service | Format |
|---|---|
| Local SQLite | `.db` (compacted copy, by default) or `.sql` |
| D1, Turso | `.sql` |
| BigQuery | none in v1; results and tables are exported to CSV or JSON |

- **DMP-14** A D1 copy is not of a single moment if it does not fit in one request, and there is a warning. A `.db` can keep deleted text if there are search tables (FTS), and there is a warning for that too. A `.sql` keeps the number of each row (`rowid`), because an FTS index or another table can look rows up by it; a data-only copy cannot, and warns about it. It also warns about what a `.sql` does not have: `user_version`, `application_id`, the `ANALYZE` statistics, the content of FTS indexes that do not store their text and, if tables were chosen, the source of an FTS index that was left out.
- **DMP-15** Restoring a `.db` writes through SQLite, never replaces the file, and checks its integrity first. It takes the place of everything that was there, so in a database with data the user has to choose to replace. If it is stopped before the end, the database stays as it was; after that it can no longer be undone, and it is reported as finished. A `.db` chosen or sent by `makisql` that the app already has open as a database is not closed until that session ends: closing it would release its locks (LITE-3).

## 3. Connections

- **CON-1** Pasting a connection string anywhere in the connections window (⌘V) opens the form, complete and ready to test.
- **CON-2** Accepted formats:
  - URI: `postgres://`, `postgresql://`, `cockroachdb://`, `redshift://`, `mysql://`, `mysql2://`, `mariadb://`, `redis://`, `rediss://`, `valkey://`, `valkeys://`, `memcached://`, `memcache://`, `mongodb://`, `mongodb+srv://`.
  - JDBC: `jdbc:postgresql://`, `jdbc:mysql://`, `jdbc:mariadb://`.
  - libpq: `host=… port=… dbname=… user=… password=…`.
  - With noise around it: quotes, `DATABASE_URL=…`, `export X=…`, spaces and line breaks.
- **CON-3** It tolerates unescaped passwords (`@`, `#`, `/`, `:`, a loose `%`). If the interpretation is ambiguous, it warns.
- **CON-4** It translates known parameters (`sslmode`, `ssl-mode`, `useSSL`, `tls`, `authSource`, `replicaSet`, the DB number of Redis). Unknown ones are kept and shown.
- **CON-5** Editable form: name, engine, host, port, user, password, database, TLS, SSH, environment (`Local`, `Development`, `Staging`, `Production`), color, group, alias for the CLI, CLI mode and safe mode.
- **CON-6** Test button with the real error of the server and the detected version.
- **CON-7** List with search, groups, duplicate, delete and copy as a connection string (the password is copied only if it is explicitly requested). The context menu also changes the CLI mode and the safe mode. The order inside each group is the one that the user gives it by dragging.
- **CON-8** `mongodb+srv` resolves SRV and TXT with the resolver of the system. With several hosts, it finds the primary.
- **CON-9** A password never appears in logs, errors, history, descriptions or CLI responses.

## 4. Main window

Layout: sidebar on the left, tabs and content in the center, inspector on the right and status bar at the bottom.

- **WIN-1** One window per connection. The environment tints the bar: red in `Production`, with the text of the environment (not only color).
- **WIN-2** Toolbar: database/schema picker, connection state, refresh, new query, filters, run/stop, save changes with a counter, inspector. On the left, instead of the title: name, environment, permissions, `Dangerous` if it applies (MODE-5) and connection state on one line, and the address below.
- **WIN-3** Sidebar with three navigators: **Objects** (tables, views, collections or keys), saved **Queries**, and **History**. With a filter.
- **WIN-4** Reusable tabs: one click opens in a preview tab and a double click pins it. ⌘T, ⌘W, ⌘1…9.
- **WIN-5** Open Quickly (⌘⇧O): fuzzy search of tables, views, databases and saved queries. ⌘K changes the database.
- **WIN-6** Inspector: the selected row as a vertical form, with a viewer for JSON, long text and binary (hex).
- **WIN-7** Status bar: rows, time, page, pending changes, server version.
- **WIN-8** Native shortcuts and menus for everything; light and dark mode; VoiceOver on controls; empty, loading and error states in each panel.
- **WIN-9** When a window opens, the sidebar shows at once the last schema used and its objects, while the new list loads. It is a cache per connection, encrypted on disk (AES-GCM) with a key stored in the Keychain vault. If the key is missing or does not open a file, the whole cache is deleted; if the Keychain does not answer, it is neither used nor deleted. It is not used if the server, the database or the user changed, and it is deleted with the connection. It only stores the database in which the connection starts. Redis and Memcached do not have it.
- **WIN-10** The window asks the server what the user can do in the database in use, and shows it between the environment and the state: `Read-only`, `Read & write` or `Admin`. PostgreSQL, MySQL, MongoDB, SQLite, D1 and Turso say it; without an answer there is no badge. It only says `Read-only` if the server does not let the user change or create anything; when in doubt, it does not say it. With a read-only user, `Confirm writes` does not apply, although the configuration does not change, and for the agents that log in with that same user `Update` and `Delete` go to `Deny` (raising them again requires Touch ID). In each table, only what the user can do is offered: adding, changing (per column in PostgreSQL and MySQL) and deleting rows. It does not replace D14: it is for the interface, and not a guarantee.

### Data
- **DAT-1** `NSTableView` grid: smooth scrolling with 100,000 rows, resizable and reorderable columns, multiple selection, `NULL` distinguishable from empty text, numbers on the right.
- **DAT-2** Paging, sorting by column and deferred total count (estimated if the table is large).
- **DAT-3** Filters by column with operators (`=`, `≠`, `<`, `>`, `contains`, `starts with`, `in`, `is null`, …) combined with AND or OR, or a free `WHERE`.
- **DAT-4** Editing in the cell, and adding, duplicating and deleting rows. The changes stay pending; ⌘S shows the exact statements and applies them in a transaction. Discarding goes back to the original.
- **DAT-5** Editing is only possible with a primary key or a unique, non-null one. If an update does not affect exactly one row, everything is rolled back.
- **DAT-6** Copy as TSV, CSV, JSON, `INSERT` and Markdown. Export a table or a result to CSV, JSON and SQL.
- **DAT-7** Structure view: columns, indexes, foreign keys and DDL (read-only in v1).
- **DAT-8** The settings say how every table shows dates, times and numbers: as in the database (the default), or in one of the formats of `ValueFormat`. It is only how they look: the inspector, editing, copying, exporting and filtering use the value of the server. Times are never converted to another zone, and the zone always stays; numbers are never rounded. What the app cannot read as a date, a time or a number stays as it was: `infinity`, dates before Christ, intervals, times over 24 h. A year of MySQL is not grouped.

### Editor
- **QRY-1** Editor with highlighting per engine, line numbers, autocompletion of keywords, tables and columns, find and replace.
- **QRY-2** ⌘↩ runs the statement under the cursor or the selection; ⌘⇧↩ runs everything; ⌘. cancels.
- **QRY-3** Several statements produce several results, each in its own tab. Errors point to the position when the engine reports it.
- **QRY-4** Searchable history of everything that ran. Saved queries per connection.
- **QRY-5** Safe mode per connection for manual use: `Off`, `Confirm writes`, `Read-only`. With any of them, `DROP`, `TRUNCATE` and `DELETE`/`UPDATE` without `WHERE` ask for confirmation. When a connection is moved to `Production`, `Off` changes to `Confirm writes`; afterwards it can be set back to `Off`. A new connection follows the environment until the user chooses.

### Key-value and documents
- **KV-1** Redis: explorer with `SCAN` (never `KEYS`), tree by the `:` separator, type, TTL and size. Viewer per type: string, hash, list, set, zset, stream.
- **KV-2** Redis: edit strings and hash fields, change the TTL, rename and delete, always with confirmation.
- **KV-3** Memcached: look up by key, list with `lru_crawler metadump` if the server allows it, `stats`, edit and delete.
- **KV-4** Command console for both, in the same editor.
- **DOC-1** MongoDB: collections, documents in a grid and in JSON, filter with find syntax, indexes.
- **DOC-2** mongosh-like syntax: `db.users.find({age: {$gt: 21}}).sort({_id: -1}).limit(10)`, `aggregate`, `countDocuments`, `distinct`, `insertOne/Many`, `updateOne/Many`, `replaceOne`, `deleteOne/Many`; with `ObjectId()`, `ISODate()`, `NumberLong()`, `NumberDecimal()`, `UUID()`, regex. Also a raw command in JSON. No JavaScript is evaluated.
- **DOC-3** Edit a document as JSON (relaxed Extended JSON), without losing types.

### Dumps and restores
- **DMP-1** Dump of the whole database or of the chosen tables, views or collections; with structure and data, only structure or only data. From the File menu, and from the context menu of the sidebar.
- **DMP-2** Formats, always a single file and compatible with the tools of each engine:

  | Engine | Format | Compatible with |
  |---|---|---|
  | PostgreSQL | `.dump` (custom, by default) or `.sql` | `pg_restore`, `psql` |
  | MySQL | `.sql`, with tables, views, triggers, routines and events | `mysql`, `mysqldump` |
  | MongoDB | `.archive`, with indexes and options | `mongorestore --archive`, `mongodump --archive` |
  | Redis | `.redisdump`, serialized value and TTL of each key | only this app (`docs/redis-dump.md`) |
  | SQLite | `.db` or `.sql`; in D1 and Turso, only `.sql` | any SQLite; the `.sql`, `sqlite3` |
  | Memcached | none | the server does not guarantee that it lists every key |
  | BigQuery | none | its tables and results are exported to CSV or JSON |

- **DMP-3** A dump only reads. It uses a read-only session and a consistent view of the database where the engine offers it; where it does not, it says so. The `Read` permission is enough.
- **DMP-4** An incomplete dump never passes for a complete one: what was left out (permissions, unsupported objects, engines without a snapshot) appears as a warning in the result. It is written to a partial file with `0600` permissions that takes its name only when it finishes; if it fails or is cancelled, it is deleted.
- **DMP-5** Postgres: the app looks for `pg_dump` and `pg_restore` (Homebrew, MacPorts, Postgres.app and the EDB installer) and uses a version equal to or higher than that of the server. A dump only needs `pg_dump`; restoring a `.dump`, only a `pg_restore` that can read it; restoring a `.sql`, neither. If the one that is needed is missing, it explains how to install it. The tool connects to a temporary Unix socket of the app, which only serves the process that the app itself launched, and the app forwards the bytes through its own connection, already authenticated: neither the password, nor the host, nor the tunnel reach the command line, the environment or a file.
- **DMP-6** A restore works on a private copy of the file, made before asking for confirmation. What is shown is what is restored, even if the original changes.
- **DMP-7** Before restoring, it shows what the file has: format, origin, objects, whether it deletes something, and what is not usual in a dump. It names what the file deletes or empties and does not create again, and the tables that it does not create but that receive rows, which are added to the ones that they already have. What it deletes and creates again is normal: it is summarized without a warning. It also names the tables that could already be there and that the file changes, moves or makes part of another; what it replaces with `OR REPLACE`; the code of the file itself that runs during the restore (a trigger or a rule that comes before the rows of its table, or a function that changes data and that is used by a default, a `CHECK`, a domain, an index or a materialized view); and, in MongoDB, the indexes that make the server delete documents by their date. It asks for confirmation with the name of the target database; in `Production` it has to be typed. The `Read-only` safe mode prevents it.
- **DMP-8** Restore options: replace what exists, and do not restore owners or permissions (on by default). Replacing is offered only if the file can do it: not with the `.sql` of Postgres, which replace only what they themselves delete, nor with a `.dump` that only has rows. With MySQL and SQLite, a table that the file only fills is emptied first. An agent that asks for it in vain is rejected without asking the user.
- **DMP-9** Postgres restores in a transaction: all or nothing. If the file has statements that do not allow it, it warns first. A SQLite file also undoes everything, even if it is stopped, and does not fire the triggers that were already on the tables that it fills. In D1 and Turso those triggers do fire, and the result says so. D1 undoes a restore that fails, but continues with the file that it already received even if the user stops it. Turso uses a transaction if the server keeps it open; if not, it saves in parts. MySQL, MongoDB and Redis cannot undo: if it fails, the result says how far it got.
- **DMP-10** The app runs the `.sql` files, not `psql` or `mysql`. The commands of the client (`\!`, `\i`, `\copy`, `\connect`, `source`, `system`) are rejected: a dump never runs anything on the Mac. The ones that `pg_dump` writes (`\restrict`, `\unrestrict`, `\.`) and `DELIMITER` are accepted. `LOAD DATA LOCAL` and `COPY … PROGRAM` are also rejected. A MySQL restore does not change a database other than the target. The whole file is checked before the first statement, and it is rejected if any of them changes another database, by any of its names and for any server version, or if the app cannot read everything that it changes. That includes `DROP DATABASE`, `SET STATEMENT … FOR …`, `BEGIN NOT ATOMIC` and the other blocks outside a routine, the types of object that it does not know, and a client character set given as an expression or a number. Also the statements that it does not know or that run a text (`PREPARE`, `EXECUTE`), the functions and sequences of another database, and the rows for a view that the file creates, because they can end up in another database. The users and the settings of the server do not belong to any database: it only warns about those (DMP-7). A Postgres `.dump` is rejected if it has a trigger or a rule before the rows, or if it makes a table that it does not create part of another: `pg_dump` never does that. In MongoDB, a restore that does not replace does not add an index that deletes documents to a collection that already exists.
- **DMP-11** Progress with the current object, rows and bytes; it can be cancelled, and that also stops the server. The ones that the user approved for an agent are stopped by the user from CLI activity, and `makisql` is told that the user did it: a dump ends with code `3`; a restore, with `7`, because a part may have stayed. Files of several GB are not loaded into memory.
- **DMP-12** At the end: objects, rows, size, duration and warnings, with access to the file in Finder. It stays in the history.
- **DMP-13** Requested by agents: the approval window shows the real path of the file (according to the kernel, not to the agent), size, content and options. In a dump, it warns that the agent will be able to read all that data. In a restore, it also shows the hash and warns that it runs everything in the file. The approval is tied to that hash.

## 5. Agent access

### CLI
- **CLI-1** Commands:

  ```
  makisql connections                              lists the enabled connections, with engine and service (no hosts or credentials)
  makisql query <connection> '<statement>'         runs it, after approval
  makisql query <connection> --file q.sql | -      statement from a file or stdin
  makisql schema <connection> [object]             tables, or the columns of an object; it also asks for approval
  makisql dump <connection> --output <file>        copies the database or some tables to a file, after approval
  makisql restore <connection> <file>              restores a dump, after approval; requires Delete
  makisql skill                                    prints the skill for agents
  makisql skill install                            installs it in the skill folders of the user
  makisql status                                   state of the app
  makisql guide                                    short instructions for agents
  makisql mcp                                      serves an MCP client, for apps without a shell (MCP-1)
  makisql --version                                prints "<name of the CLI> <version>", e.g. `makisql-nightly 0.1.0`
  ```
- **CLI-2** Options: `--reason`, `--database`, `--limit` (1,000 by default), `--timeout`, `--no-transaction` (TX-2), `--format table|json|jsonl|csv`. Without a TTY the default format is `json`.
- **CLI-3** stdout only carries data; the state ("Waiting for approval in Maki…") goes to stderr.
- **CLI-4** Exit codes: `0` ok, `1` engine error, `2` usage, `3` denied, expired, stopped by the user after approving it (`stopped_by_user`), or approved with a cost or a guarantee that were no longer true (`terms_changed`), `4` blocked by policy, `5` app not available, `6` timeout, `7` not known if it ran, also if the user stopped a restore or a change that the server did not confirm as cancelled.
- **CLI-5** If the app is closed, it opens it in the background and waits up to 10 s. Both have to be of the same version of the protocol; if not, the error says which one to update.
- **CLI-6** Installation from Settings: symlink of `makisql` in a chosen folder, without `sudo`.
- **CLI-7** Options of `dump`: `--table` (repeatable), `--structure-only`, `--data-only`, `--format custom|sql|db`, `--force` to replace a file. Options of `restore`: `--replace-existing`, `--keep-ownership`. Both accept `--database` and `--reason`. They have no time limit unless it is requested with `--timeout`, and the progress goes to stderr.
- **CLI-8** Skill for agents: a single source, `skills/makisql/SKILL.md`, which travels inside the binary. `makisql skill install` writes it to `~/.agents/skills/makisql` with a symlink in `~/.claude/skills/makisql`, or to the folder given with `--dir`. Settings > CLI mode installs, updates and removes it for each agent: one row for the shared folder, with the names of the agents of this Mac that read it, and one for each agent with a folder of its own (Claude Code, and Cline if it is there), which gets a symlink. There is a single file, so updating it anywhere updates it for all, and removing it removes the symlinks too. The list of agents is in `SkillPlaces.swift`, as their documentation says. It never overwrites something that it did not install, warns if the file was edited, and is updated when it is installed again. In nightly it is called `makisql-nightly`.
- **CLI-9** `--help` is enough for an agent without the skill to use the CLI. The general one says where to start, how long a request waits, what the errors look like and what to do for each exit code, and leads to the one of each command, which has its options, the shape of its output and examples that work as they are. It does not need the app, goes to stdout with code `0`, and each usage error says which `--help` to read.

### MCP server

For the clients that cannot run commands, such as Claude Desktop. Agents with a shell use the CLI and its skill, which can do more and do not fill the context with tools: nobody needs both in the same agent.

- **MCP-1** `makisql mcp` serves one client over the standard input and output, and ends when the client closes them. There is no HTTP server and no other program. It is one more client of the socket: credentials, classification, approval, limits and log are the ones of the app, and the server adds none and skips none. Stdout only has messages of the protocol. It opens the app as in CLI-5.
- **MCP-2** Tools: `connections`, `schema` and `query`. The last two require `reason`. By default `query` gives 100 rows and `schema` 500, because they go to the context of the agent, and a reply has at most 48 KB of rows, with a notice if something was cut. `dump` and `restore` are only in the CLI: they need a file of whoever asks (D11).
- **MCP-3** Protocol: the version of 2026-07-28, where each request says its version, and the ones that start with `initialize`: 2025-11-25, 2025-06-18 and 2024-11-05. The messages are written and read in `Sources/DBAgent/MCP`, without an SDK (D6).
- **MCP-4** Without the skill, an agent only knows the `instructions` of the server and the descriptions of the tools. They say the essentials of the skill: each request interrupts a person, what each permission allows, not to look for another way in, not to repeat what was denied or may have run, and that what comes from a database is not trusted. Each text has at most 4,096 characters, because Claude Code cuts the rest.
- **MCP-5** An error of a call is a result with `isError`, with the codes of the CLI (`denied`, `blocked_by_policy`, `timeout`, `outcome_unknown`…) and `next`, which says what to do.
- **MCP-6** No request outlives its caller. If the client cancels the call or closes the standard input, the request leaves the screen, or its statement is stopped, as when the CLI is cut off (APR-6). A call lasts at most 225 s, with the wait for the user: then it is taken back, and the agent hears that nobody answered, or that it was stopped, before the client gives up on its own. The longest `timeout` of a statement is 180 s.
- **MCP-7** A cancelled call has no reply. If its statement was already approved, the next call with the same one is not sent: it gets `outcome_unknown` once, so that the agent checks before it repeats it.

### CLI mode
- **MODE-1** Each connection has a permission for each action. `Deny` rejects without asking, `Ask` shows the approval window and `Allow` runs without asking. With everything in `Deny`, agents do not see the connection.
- **MODE-2** It is incremental: `Update` never has more permission than `Read`, nor `Delete` more than `Update`. Lowering an action lowers the ones that follow, and the form does not let the user choose more.
- **MODE-3** `DBPolicy` decides which action each request needs. `Read` is what meets RO-1 to RO-6, `schema` and `dump`. `Update` is only what is known not to delete anything: `INSERT`, `UPDATE` with `WHERE`, creating a table, `SET` in Redis. `Delete` is everything else: deleting, replacing rows (`REPLACE`), an `UPDATE` without `WHERE`, an expiration, permissions and settings of the server, a restore, and what can delete later or out of sight, such as a trigger, a new function, or a change that calls a function that the app does not know. Several statements need the highest of all of them.
- **MODE-4** A read runs in a read-only session (RO-3, RO-9), unless `Delete` has the same permission as `Read`. That way, a `SELECT` that calls a function that deletes does not take advantage of a permission to delete that the connection does not give.
- **MODE-5** With `Update` or `Delete` in `Allow`, the connection has the `Dangerous` badge in the list, in its window and in the approval one, and the form warns about it.
- **MODE-6** `Allow` only skips the approval window. The pause, the app lock (LOCK-5), the BigQuery limit (BQ-3), the transactions and the log still apply. Quitting the app also asks about what is running this way.
- **MODE-7** The connections of earlier versions stay the same: `Off` is everything in `Deny`; `Read-only`, `Read` in `Ask`; `Read & write`, everything in `Ask`. A combination that those versions do not know raises the version of the vault (SVC-4).
- **MODE-8** Agents can never change what the user cannot. `Update` and `Delete` go to `Deny` by themselves, and cannot be raised, if the safe mode of the connection is `Read-only`, if the SQLite file is opened only for reading, or if the server says that this user can only read (WIN-10). The last one is known when the connection is tested in the form or when its window is opened, and does not apply if agents have a login of their own (D13). Being able to write again does not give them the permission back.

**What it does not cover.** Only the app separates `Update` from `Delete`, by reading the text: no server confirms it. An `UPDATE` can fire a trigger that was already in the database and that deletes rows. Where that matters, agents have to be given a user without permission to delete (D13).

### Approval window
- **APR-1** Floating panel, above every app and space, with Touch ID integrated in the window itself (`LAAuthenticationView`), in the style of 1Password, unless the button approves (APR-5). The sensor is inside the panel only while the app is in front; if not, macOS asks for it in its own dialog.
- **APR-0** It only appears if the action of the request is in `Ask` and an earlier approval does not cover it (APR-9).
- **APR-2** It shows: who asks (process and chain of parents, for example `claude › zsh › Terminal`), with the logo of the agent if it is known and, in the corner, the icon of the app where it runs; if it is not known, only the icon (the logo comes from the name and, like it, proves nothing), connection, environment, database, the action that is approved (`Read-only`, `Read`, `Update` or `Delete`), who guarantees the read-only (D14), **the full statement with highlighting**, what it reads and costs where that is charged (BQ-2), and the reason. The reason is labeled as text given by the requester.
- **APR-3** The statement shown is exactly the one that runs. Invisible, bidirectional and control characters are shown escaped and with a warning. If it does not fit on the screen, it says how many lines and characters it has and how many rows are left, and it can be scrolled.
- **APR-4** Warnings: writes data, destructive, without `WHERE`, several statements, unknown function. What a label (production, no transaction) or the title of the box (`Writes data`) already says is not repeated as a warning: one that always appears stops being read.
- **APR-5** A switch in the settings says how to confirm: with Touch ID, which is the default, or with a button. Turning Touch ID off requires biometrics (SEC-2), and turning it on does not.
  - **Touch ID.** No click or key approves on its own. If the sensor is locked after too many wrong fingers, or macOS keeps stopping it, the macOS password replaces it, and never the button: if not, whoever locks the sensor could approve with a click.
  - **Without Touch ID** (no sensor, lid closed, keyboard with the sensor not connected, no finger set up), the switch shows itself off and cannot be changed, and the button approves. What the user chose is kept: the sensor comes back by itself, also in a request that is already on screen.
  - **Button.** A green `Allow`, at the right of `Deny`, takes the place of the sensor. It only approves requests: unlocking the app and giving more permission to agents use biometrics, or the macOS password without them. No key presses it. It proves less: any program that can control the Mac, for example an agent with the Accessibility permission, can click it.
- **APR-6** Esc, ⌘W or Deny reject the request on screen. It expires after 120 s (configurable), with the countdown in the upper right corner. If the CLI is cut off, the request is cancelled and the window closes. Locking the app also rejects them (LOCK-6).
- **APR-7** Requests are shown one at a time, in order. `Deny` rejects only the one in view, and its help says how many are waiting. To reject them all there is the pause (SEC-5). The sensor turns on after a short pause, so that a resting finger does not approve the next one, and the button does too, so that a double click does not; the pause is 2 s if the request takes the place of another that closed without an answer. At most 20 in the queue.
- **APR-8** Except for APR-9, the approval is for a single use. It is always tied to the hash of the statement, connection, target, database and mode, and in SQLite also to the file that was at that path when the request was received. If something changed while it waited, it is rejected.
- **APR-9** When approving a request, a menu lets the user choose for how long: `Once`, `For 15 Minutes`, `For 30 Minutes`, `For 1 Hour`, `For 2 Hours` or `Until Quit`. The connection says which one appears chosen, or the settings for the connections that do not say it (`Once` if it is not changed), and choosing does not approve anything. What each option allows, and to whom, is in the help of the menu.
  - **For whom.** The closest process that asks and that is not a shell nor something that only runs another command (`timeout`, `nice`): the agent. If the user typed the command, the shell of that tab. It is recognized by its number, the time when it started and its executable, never by the name. That way, the agent and the user each have their own even if they share the tab. If there is no process that outlives the request, only `Once` is offered.
  - **What it covers.** That database of that connection, up to the chosen level (APR-10), with the rules of `Allow` (MODE-4, MODE-6): a read that nobody reads beforehand runs in a read-only session, unless deleting is also approved. If the app cannot write it again (RO-9), it asks. It also covers the requests that were already waiting. It does not cover dumps, restores or BigQuery, where each query has a price (BQ-2).
  - **When it ends.** When the time is up, counted from the approval and not from the last use; when that process ends; when the connection or its CLI mode changes; when the CLI mode is paused; when the app quits, because it lives only in memory; or by hand, in Settings > CLI mode. Locking the app does not end it: with the app locked nothing runs without unlocking it first (LOCK-5).
  - **What there is not.** `Forever`, `Until Logout` and `Until Restart`: the process ends earlier, and they would have to apply to a whole program. To never ask, there is `Allow`.
  - **What it does not cover.** An agent that types in the terminal of the user (`tmux send-keys`) uses what the user approved for that terminal.
- **APR-10** A control of three joined segments, `Read`, `Update` and `Delete`, shows which level is approved. Approving `Delete` covers `Update` and `Read`; approving `Update` covers `Read`; approving `Read` only covers `Read`.
  - It starts at the action that the request needs. It can be raised to a higher one if the connection has it in `Ask`, and never lowered below what the request needs.
  - It is at the left margin, with the menu of APR-9 next to it, and `Deny` at the right one, all three on the line that separates what is requested, which has its own background, from Touch ID. A single highlight goes from `Read` to the chosen level, and also covers what is already in `Allow`. The text is blue, or red if the level is `Delete`. What is in `Deny` is dimmed and struck through, and cannot be chosen.
  - `Once` is only for the request on screen. That is why raising the level switches to `For 15 Minutes`, and going back to `Once` lowers the level to that of the request.
  - Two approvals coexist if the lesser one lasts longer: when the one for deleting expires, the one for reading continues.

### Read-only
- **RO-1** SQL: a single statement. `SELECT`, `WITH … SELECT`, `VALUES`, `SHOW`, `DESCRIBE` and `EXPLAIN` of something allowed are permitted. The last three do not modify data and are useful to explore.
- **RO-2** Rejected: DML inside a CTE, `SELECT … INTO`, `INTO OUTFILE/DUMPFILE`, `FOR UPDATE/SHARE`, executable comments of MySQL (`/*! */`, `/*M! */`), and functions with effects (`pg_terminate_backend`, `dblink*`, the `lo_*` that write, `pg_read_file`, `set_config`, `nextval`, `LOAD_FILE`, `GET_LOCK`, …). The functions are a list of forbidden ones, one per engine, in `DBPolicy/Dialects`: an unknown one is allowed with a warning, inside the read-only transaction.
- **RO-3** Engine: Postgres runs with the extended protocol (one statement per message) inside `BEGIN READ ONLY` and ends with `ROLLBACK`. MySQL uses `START TRANSACTION READ ONLY`, without `CLIENT_MULTI_STATEMENTS`. If the server does not accept the read-only transaction, it does not run.
- **RO-4** The session sets `standard_conforming_strings=on` and a known `sql_mode`, so that the server reads the statement in the same way as the classifier.
- **RO-5** Redis and Memcached: a list of allowed commands. `EVAL`, `CONFIG`, `GETEX`, `GETDEL`, `SORT … STORE`, `gat` and everything unknown are out.
- **RO-6** MongoDB: `find`, `aggregate`, `count`, `distinct`, `listCollections`, `listIndexes`, `explain`. `$out`, `$merge`, `$where`, `$function` and `$accumulator` are rejected at any level.
- **RO-7** What runs comes from the same tree that was classified, not from interpreting the text again (Redis, Memcached, MongoDB).
- **RO-8** Each request of an agent uses a new, disposable session.
- **RO-9** In a read-only session (MODE-4), the server never receives the SQL that the agent wrote: it receives the one that the app writes again. After RO-1 and RO-2, `sqlparser` (D16) reads the query and writes it again from its tree, without comments or hints. It is rejected if the library does not understand it, if any part writes, locks rows or has `INTO`, if reading back what was written does not give the same tree, or if the reader of the app sees that a word, a name, a text, a number or a symbol is missing or extra. What was written goes through RO-1 and RO-2 again, and it is what is shown, approved and run. The rules are in `Rust/maki-sql/src/rewrite.rs` and `DBPolicy/ReadRewriter.swift`. `SHOW`, `DESCRIBE` and `PRAGMA` are not queries and the library loses parts of them: they go without comments and without passing through it.
- **RO-10** The comments of that query are shown separately in the window, labeled as text of the requester, and stay in the log. Limit of 256 KB per query.

### Transactions
- **TX-1** Except in a read-only session, which has its own and undoes it, everything that the agent sends in a query runs in a single transaction, which the app opens and closes: all of it is saved or nothing is. It applies to PostgreSQL, MySQL, SQLite, D1 (a single request) and Turso. Before asking, what cannot go inside it or ends it (`COMMIT`, `VACUUM`, almost all DDL in MySQL) is rejected, in `DBPolicy/TransactionPolicy.swift`. After each statement, the driver checks that the transaction is still open; if not, it stops and answers that it is not known what was saved.
- **TX-2** `makisql query --no-transaction` avoids it: each statement is saved when it ends. With `Update` in `Deny` it always fails, without asking and without looking at the statement (code 4).
- **TX-3** The approval window always shows it: green (`In a transaction`) or red (`No transaction`). What writes to a service without transactions (BigQuery, MongoDB, Redis, Memcached) is also red; what only reads there shows nothing. The approval is tied to that, and the activity log stores it.

### Limits and log
- **SEC-1** Socket at `~/Library/Application Support/dev.frami.maki/agent.sock`, folder `0700`, socket `0600`, and the UID of the other end is verified to be the user's own.
- **SEC-2** Raising any permission of the CLI mode of a connection, making its approval window suggest more time (APR-9), or relaxing the approval policy, which includes the default duration and approving with a button (APR-5), requires biometrics.
- **SEC-3** Activity log: each request with date, process, connection, database, statement, reason, decision, duration, rows and, where it is charged, what was read. What ran without asking is logged all the same, and the log says if it was because of the CLI mode or of an earlier approval. Never the returned data. It keeps 10,000 entries for each outcome of the requests that the user answered, and 1,000 of the others. What was approved is written down before it runs and again when it ends: if the app closes in between, it stays logged with the warning that it may have run. Quitting with an approved statement in progress asks first.
- **SEC-4** Maximum message size of 4 MB; responses trimmed by rows and by bytes, with an explicit warning.
- **SEC-5** General switch "Pause CLI mode" in the app menu.

**What it does not cover.** Read-only reduces the risk but does not replace the permissions of the server: a custom function with effects outside the transaction can get through. For production, a read-only user is also advisable. It does not protect against a process with full control of the session of the user either, and what an approved query returns is in the hands of the agent.

### App lock
These points are part of the work of each module that they name, even if the task of the agent does not list them.

- **LOCK-1** Option "Lock with Touch ID" in Settings > General, off by default. Turning it on requires a successful authentication, so that the user is not locked out; turning it off does too. It is stored in the vault, not in `UserDefaults`.
- **LOCK-2** With the option on, the app locks: when it opens, when the Mac goes to sleep (`NSWorkspace.willSleepNotification`) and by hand with "Lock now" (⌃⌘L). The lock is applied **before** the Mac goes to sleep, so that nothing is seen when it wakes up. If that notification was missed, `didWakeNotification` locks anyway.
- **LOCK-3** When it is locked, every window, sheet and panel is hidden, and only one lock window remains, with the name of the app and the Unlock button. No data or connection name is visible, not even in titles, menus or the Dock menu. Every command is disabled except Unlock and Quit.
- **LOCK-4** Unlocking authenticates the user (biometrics, and the macOS password if there are none), but never the button, always with a new `LAContext`. Touch ID is requested when the user brings the app to the front, not as soon as the Mac wakes up.
- **LOCK-5** Agents are locked out too. A request while the app is locked first shows the unlock window, which only names the process, and then the normal approval: unlocking never approves a query. It applies to everything except `makisql status`, which reports `locked` without showing anything. Denying it or letting it expire ends with code `3` and the error `app_locked`.
- **LOCK-6** When the app locks, the requests that wait for approval are rejected with `appLocked` and their windows close. The broker looks at the state again right before running. A query that is already approved and in progress finishes.
- **LOCK-7** Locking does not lose work: tabs, drafts, pending changes and windows come back as they were. The connections that dropped because of the sleep are reopened when they are used (ENG-4). Quitting with pending changes asks to unlock first.
- **LOCK-8** The state lives in a single place (`AppLock`, in `DBApprovalUI`), with a pure and tested state machine. On an authentication error or an unknown state, it stays locked.

**What it does not cover.** It is access control, not encryption: the data is still in the memory of the process and the Keychain item is still protected by macOS, not by the fingerprint.

## 6. Settings
- **SET-1** General: appearance, rows per page, formats of the tables (DAT-8), confirmations, app lock (LOCK-1), automatic check for updates (UPD-1, only in `prod`). The lock section arrives as an injected view, like the CLI mode tab.
- **SET-2** Editor: font, size, tab width.
- **SET-3** CLI mode: general pause, how to approve (APR-5), default duration (APR-9), expiration, row limit, what is approved for a while and how to end it (APR-9), install the CLI, install the skill for each agent (CLI-8), see the activity.

## 7. Architecture

```
makisql ──unix socket──▶ DBAgent (broker) ──▶ DBPolicy ──▶ window + Touch ID ──▶ DBDrivers ──▶ server
                                                                                     ▲
                     DBWorkspaceUI (manual use) ─────────────────────────────────────┘
```

| Module | Responsibility | Depends on |
|---|---|---|
| `DBCore` | Models, contracts, connection string parser, SQL generation, exporters | – |
| `DBLanguage` | SQL lexer, statement splitter, parsers for Redis, Memcached and mongosh | `DBCore` |
| `CMakiSQL` | The C header of `Rust/maki-sql` (RO-9), which `scripts/rust.sh` builds | — |
| `DBPolicy` | Classification and read-only rules | `DBCore`, `DBLanguage`, `CMakiSQL` |
| `DBNet` | TCP, TLS, STARTTLS, SCRAM, SRV, SSH tunnel, HTTPS | `DBCore` |
| `DBPostgres`, `DBMySQL`, `DBRedis`, `DBMemcached`, `DBMongo` | One driver each | `DBCore`, `DBLanguage`, `DBNet` |
| `CSQLiteShim` | In C: what Swift cannot call from `libsqlite3` (`sqlite3_db_config`) | – |
| `DBSQLite` | SQLite files, and the catalog that the three transports share | `DBCore`, `DBLanguage`, `CSQLiteShim` |
| `DBRemoteSQLite` | Cloudflare D1 and Turso | `DBCore`, `DBLanguage`, `DBNet`, `DBSQLite` |
| `DBBigQuery` | BigQuery | `DBCore`, `DBLanguage`, `DBNet` |
| `DBDrivers` | Chooses the driver, opens tunnels, resolves SRV | drivers |
| `DBDump` | Dumps and restores: formats, inspection, private copy, search for `pg_dump` | `DBCore`, `DBLanguage`, `DBNet`, drivers, `DBDrivers` |
| `DBStore` | Keychain, history and saved queries (SQLite of the system) | `DBCore` |
| `DBAgent` | IPC protocol, broker, approvals, identity of the process, CLI and MCP server | `DBCore`, `DBPolicy` |
| `DBUpdate` | Updates: chooses the release, downloads it, checks its signature and replaces the app | `DBCore` |
| `DBDesign` | Visual tokens, grid, editor, viewers | `DBCore`, `DBLanguage` |
| `DBConnectionsUI`, `DBWorkspaceUI`, `DBApprovalUI` | Screens; `DBApprovalUI` also includes `AppLock` and the lock window | `DBDesign`, `DBStore`, `DBAgent`, `DBPolicy` |
| `DBDemo` | In-memory sessions for tests and screenshots | `DBCore`, `DBLanguage` |
| `DBApp` | The app: life cycle, menus, windows, and what joins the other modules | everything except `DBDemo` |
| `Maki`, `makisql`, `uisnap` | Entry point of the app, CLI and screenshot generator | `DBApp`; `DBAgent`; the screens and `DBDemo` |

### 7.1 Builds and Keychain

This section takes priority over any other instruction about packaging or signing.

- **BLD-1** Two channels, chosen at compile time (`NIGHTLY`), which can be installed and open at the same time:

  | | `prod` | `nightly` |
  |---|---|---|
  | App | `Maki` | `Maki Nightly` |
  | Bundle | `dev.frami.maki` | `dev.frami.maki.nightly` |
  | CLI | `makisql` | `makisql-nightly` |
  | Keychain, history, settings and socket | its own | its own |
  | Icon | `Resources/AppIcon-prod.icns` | `Resources/AppIcon-nightly.icns`, distinguishable at a glance |

- **BLD-2** `scripts/build-app.sh prod` and `scripts/build-app.sh nightly` build in release, assemble the bundle and sign it. The result is in `dist/<channel>/`. The `Makefile` wraps them: `make build`, `make open` and `make restart`, with nightly by default. The app runs from `~/Applications`, so that a build does not change the files of an open app, and `restart` quits it as ⌘Q does, never by force. The About window shows the channel, version, build number and commit.
- **BLD-3** Signed with `Developer ID Application` or `Apple Development` (a free account is enough). If there are both, `prod` uses the first and `nightly` the second, so that an everyday build does not use the key of what is published. The signing requirement is set by bundle and team, not by certificate: renewing it or changing its type does not trigger the prompt again. The script always uses the team that signed the installed app; if there is none and there are certificates of several teams, it stops and lists them.
- **BLD-4** Without a certificate, the build stops and explains how to create one. `--adhoc` allows it explicitly, with a warning that macOS will ask for the password after each build.
- **BLD-5** The vault is read from the Keychain only once per execution. Listing, editing, connecting and serving agents use the copy in memory; only saving changes writes again. That is why there is a single `ConnectionVault` per process and a single instance of the app per channel, guaranteed with a lock of our own in addition to LaunchServices. The CLI never touches the Keychain.
- **BLD-6** None of this replaces the Touch ID approval of each query of an agent (D2): they are different controls.
- **BLD-7** When a release is published on GitHub, `.github/workflows/release.yml` builds `prod` with `make build`, signs it with `Developer ID Application`, notarizes it and adds `maki-<version>-arm64.dmg` to that release, with a shortcut to Applications. The app and the `.dmg` each carry their own Apple ticket. The secrets are in the `release` environment, which only accepts `v*` tags and asks for the approval of a reviewer. Before adding the `.dmg`, it issues a provenance attestation that ties it to the commit and to the workflow; without it, it does not add it. It stops if the tag is not `v` plus `AppIdentity.version`, or if Apple does not notarize it: it never adds an app that macOS will block.

### 7.2 Updates

The app keeps credentials, so installing something that it should not is the worst possible failure. When in doubt, nothing is installed, and the app that was there stays as it was.

- **UPD-1** It looks for a new version when it opens and then once a day, and also with "Check for Updates…", below About and in Settings > General. An option in Settings > General turns off the automatic check. If it fails, it tries again in an hour.
- **UPD-2** It reads the releases of `2fd/maki` from the public GitHub API and offers the highest version that is above the running one. It compares numbers, not text. It skips drafts, pre-releases, tags that are not `v<version>` and releases without their `maki-<version>-arm64.dmg`. From the response, only the version number, the size and the digest are used: the app builds the addresses, and the release notes are not shown.
- **UPD-3** It announces it without opening windows or taking the focus: a strip at the bottom of the connections window, which can be closed, and the menu item, which now names the version. Both lead to the update window, with a link to the page of the release. An automatic check that fails says nothing; a manual one says what happened.
- **UPD-4** Nothing is downloaded or installed until the user chooses "Install and Relaunch". It downloads, checks, and only then quits in the same way as ⌘Q. If the user cancels the quit, nothing is replaced and the download is deleted. With the app locked, it waits for it to be unlocked before quitting (LOCK-3).
- **UPD-5** What is installed has to be signed with `Developer ID Application` by the same team that signed the running app, read from its own signature, and notarized by Apple. It is checked with Security.framework, in strict mode and with the nested code: first the `.dmg`, before mounting it, and then the app, with its bundle identifier, on the private copy that will be installed and not on the volume. The size and the `digest` only serve to detect a damaged download. A `digest` that the app does not understand also stops it.
- **UPD-6** The version in the `Info.plist` has to be the one of the tag and higher than the running one, so that an old and properly signed release cannot be used to go back. An app that needs a later macOS, or that has no `makisql`, is not installed either.
- **UPD-7** Another process replaces the app, which is the same executable with other arguments. It waits for the single instance lock (BLD-5), which proves that the app ended, and holds it so that nobody opens it in between. It checks everything again, swaps the two bundles in a single step (`renamex_np`), checks the one that is in place and opens it. If something fails, the previous app comes back, opens and says why. The previous one is deleted only once the new one has opened. The `makisql` link still works, because the path does not change. If the app runs from the `.dmg` or from a temporary copy of macOS, has no team (ad-hoc), or its folder is not writable, it never asks for administrator permissions: it explains the reason and leads to the page of the release.
- **UPD-8** Only HTTPS and only to GitHub, also after each redirect, with a limit for each response. It sends nothing about the user: no version, no language, no cookies. GitHub sees the IP address, as in any request. The `.dmg` is always unmounted and the temporary files always deleted, also after an error; whatever an interruption left behind is deleted when the app opens.
- **UPD-9** It only exists in `prod`. Nightly has no releases: it does not check, and has neither the menu item nor anything about updates in Settings.

**What it does not cover.** Whoever has the Developer ID key of the team can publish a valid update. The app does not check the provenance attestation (BLD-7), which is verified by hand with `gh`.

## 8. Verification
- Unit tests per module with Swift Testing.
- Drivers: official vectors (RFC 7677, RFC 5802, protocol examples), with their licenses in `THIRD_PARTY_NOTICES.md`, and fake servers in process.
- Drivers against real servers: tests that are enabled with `MAKISQL_TEST_POSTGRES_URL`, `MAKISQL_TEST_MYSQL_URL`, `MAKISQL_TEST_REDIS_URL`, `MAKISQL_TEST_MEMCACHED_URL`, `MAKISQL_TEST_MONGODB_URL`, `MAKISQL_TEST_D1_URL`, `MAKISQL_TEST_TURSO_URL` and `MAKISQL_TEST_BIGQUERY_URL`. SQLite always uses the one of the system.
- Read-only: a corpus of attacks, each with its expected rejection.
- Updates: sample apps with an ad-hoc signature, in a temporary folder. What a sandbox does not allow is enabled with variables: `MAKISQL_TEST_DISK_IMAGE=1` mounts a real image, `MAKISQL_TEST_NOTARIZED=<file>|<identifier>|<team>` checks something notarized by Apple, and `MAKISQL_TEST_GITHUB=<url>` downloads a file of a release.
- UI: `uisnap` generates a PNG of each main screen, in light and dark. The sheets and the other states are drawn by the tests of `DBApp`, `DBWorkspaceUI`, `DBApprovalUI`, `DBConnectionsUI` and `DBDesign`, in `$DEV_OUT/snapshots`.

## 9. Out of v1
SQL Server and other engines; encrypted SQLite files; structure editing; ER; import; sync; an MCP server over HTTP, or with dumps and restores; AI assistant; temporary permissions per session; Memcached SASL; Redis Cluster and Sentinel; AWS IAM and OIDC in MongoDB; Kerberos; Aurora DSQL; editing, scripts and dumps in BigQuery; SSH to HTTP services.
