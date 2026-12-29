# Maki

A native database client for macOS, for you and for your agents. You paste a connection string and the database opens. Your agents use the same connections from the terminal, and each request runs only if you approve it with your fingerprint, except for what you decide to allow without asking.

PostgreSQL · MySQL · SQLite · Cloudflare D1 · Turso · BigQuery · Redis · Memcached · MongoDB

![A query in Maki: the tables on the left, the editor and the results in the center](docs/images/query.png)

It needs macOS 26 or later and uses a single third-party library, which reads SQL ([sqlparser](https://github.com/apache/datafusion-sqlparser-rs)). You can [download it](#download) or [build it](#build-and-install). The details of each feature are in [docs/SPEC.md](docs/SPEC.md).

## Highlights

### A simple interface

One window per connection: the tables on the left, the data and the queries in the center, the selected row on the right. The layout is the same for every engine.

- **You always know where you are.** The environment, your permissions and the state of the connection are in view, and `Production` is shown in red.
- **Dates and numbers as you read them.** Settings > General has their formats for all the tables. What you copy, edit or export does not change.
- **Nothing is saved without you seeing it.** You edit in the grid, and ⌘S shows the exact statements before it applies them.
- **What you use most is on the keyboard.** ⌘⇧O opens any table or saved query, ⌘K changes the database and ⌘↩ runs.

### Paste the connection string and go

<img src="docs/images/form-pasted.png" width="380" align="right" alt="The form of a new connection, filled in from what was pasted">

With ⌘V in the connections window, the form fills itself in. Paste it in whatever form you have it:

- A URI: `postgres://…`, `mysql://…`, `mongodb+srv://…`, `redis://…`
- A line of a `.env`: `DATABASE_URL="postgres://…"`
- JDBC or libpq: `jdbc:postgresql://…`, `host=… dbname=…`
- A command: `psql …`, `mysql …`, `mongosh …`, `redis-cli …`

If the password has an unescaped `@`, `#` or `/`, Maki understands that too, and warns you if there is more than one way to read it. Everything is stored in the Keychain.

What each service needs is in [Connections](#connections).

<br clear="right">

### A CLI for your agents

`makisql` gives Claude Code and other agents access to your connections, without giving them the credentials. It includes a [skill](skills/makisql/SKILL.md) that teaches them how to use it.

```sh
makisql query shop-production - --reason 'Check if the deploy of yesterday left orders in pending' <<'SQL'
SELECT status, count(*) AS orders, sum(total) AS revenue
FROM orders
WHERE created_at >= now() - interval '7 days'
GROUP BY status
ORDER BY revenue DESC;
SQL
```

It also shows schemas, and makes dumps and restores. Outside a terminal it answers in JSON. The steps to install it are in [Connect an agent](#connect-an-agent).

### You approve each query of an agent with your fingerprint

Maki shows you who asks for it, in which database, why, and the full statement. What runs is exactly what you see, only once.

| A read | A delete without `WHERE` |
|---|---|
| ![A request from Claude to read orders in production, waiting for Touch ID](docs/images/approval-read.png) | ![A request from Claude that deletes every row of a table, with the warning that it can destroy data](docs/images/approval-write-production.png) |

- **Only reads, by default.** In each connection, the CLI mode says if reading, updating and deleting is denied, asked about or allowed. Giving agents more permission requires Touch ID.
- **What you allow without asking is easy to notice.** A connection where agents can change or delete data without your approval has the `Dangerous` badge.
- **Your finger, or a click.** With Touch ID, no click approves. In Settings > CLI mode you can change it for a green `Allow` button, which is faster and proves less: a program that can control your Mac can click it too. The button is also what you get while the Mac has no Touch ID, for example with the lid closed.
- **Everything is logged,** without the returned data, and "Pause CLI mode" cuts off access for all of them.

What this covers and what it does not is in [Security model](#security-model).

## Build and install

You need Xcode 26 or later, [Rust](https://rustup.rs) and an Apple certificate. A free one is enough: Xcode > Settings > Accounts > Manage Certificates > + > Apple Development.

```sh
make build      # builds Maki Nightly in dist/nightly
make open       # installs it in ~/Applications and opens it, or brings it to the front if it is already open
make restart    # builds, quits the open one and opens the new one (also: make reset)
```

With `CHANNEL=prod` they do the same with Maki, which is a separate app. `restart` quits it as ⌘Q does: if there are unsaved changes it asks you, and if you do not let it quit, it replaces nothing. If the build fails, the open app stays as it was. There are also `make quit`, `make test` and `make clean`.

With a certificate, macOS recognizes each new version and does not ask for the Keychain password again. Without a certificate, the script stops. With `ADHOC=1` it builds anyway, but macOS asks for the password again after each build. The Apple team that signs is in the `Makefile`; to use another one, `make build CODESIGN_TEAM=<team>`.

## Download

Each [release](https://github.com/2fd/maki/releases) has `maki-<version>-arm64.dmg`, signed, and notarized by Apple, for Macs with Apple silicon. Open it and drag Maki to Applications before you use it: if you open it from the `.dmg`, macOS runs it from a temporary copy and `makisql` cannot be installed.

Maki looks for new versions when it opens and once a day, and tells you in the connections window. When you choose "Install and Relaunch", it downloads the new version, checks that the same developer signed it and that Apple notarized it, and quits as ⌘Q does: if you cancel, nothing changes. You can also use "Check for Updates…" in the app menu or in Settings > General, or turn off the check in Settings > General. It asks GitHub, without sending any data about you or your connections. Nightly does not update itself.

To verify that GitHub built the `.dmg` from the code of that tag, with [`gh`](https://cli.github.com):

```bash
gh attestation verify maki-0.4.0-arm64.dmg --repo 2fd/maki \
  --source-ref refs/tags/v0.4.0 \
  --signer-workflow 2fd/maki/.github/workflows/release.yml
```

## Publish a version

1. Change `version` in `Sources/DBCore/AppIdentity.swift` and push it to `main`.
2. Publish a release on GitHub with the tag `v<version>`, for example `v0.1.0`, and its notes in English. If the tag and the version do not match, the workflow stops. Installed copies offer it once it has its `.dmg`, and never if it is marked as a pre-release.

[`release.yml`](.github/workflows/release.yml) builds Maki, signs it, notarizes it, attests which commit it came from and adds it to the release. Before it starts, it waits for your approval, on the page of the run. If it fails because of a secret or because of Apple, fix that and use "Re-run jobs".

Notarizing requires a paid account of the Apple Developer Program. The certificate has to be from the team in the `Makefile`. The secrets go in the `release` environment (Settings > Environments) and not in the repository, so that only the job that names it can read them. That environment only accepts `v*` tags and asks for the approval of a reviewer:

| Secret | Value |
|---|---|
| `DEVELOPER_ID_P12_BASE64` | The `Developer ID Application` certificate (G2) with its private key, exported from Keychain Access as a `.p12` and encoded with `base64` |
| `DEVELOPER_ID_P12_PASSWORD` | The password of that `.p12` |
| `NOTARY_KEY` | The content of the `.p8` of an App Store Connect Team Key (Users and Access > Integrations), with the Developer role |
| `NOTARY_KEY_ID` | The Key ID of that key |
| `NOTARY_ISSUER_ID` | The Issuer ID, which is on the same page |

## Connections

Paste the connection string with ⌘V in the connections window, or drop the file there. The form asks for what is missing.

| Connection | What it needs |
|---|---|
| PostgreSQL, MySQL, Redis, Memcached | The connection string. Also Neon, Supabase, PlanetScale and other managed servers. If the server asks for a client certificate, the PEM or `.p12` file. |
| Aurora, RDS and Cloud SQL with IAM | The connection string without a password, TLS that verifies the server, and `aws` or `gcloud` installed and logged in. In Aurora and RDS, `verify-full`. In Cloud SQL, `verify-full` with the DNS name of the instance, or `verify-ca` with the CA of the instance: its IP cannot be verified. The app asks for a token for each connection and does not store it. AlloyDB only works with a password. |
| MongoDB Atlas | What the Connect button gives, including the `mongosh` command. |
| SQLite | The file. The app never creates a new one. |
| Cloudflare D1 | Account ID, database ID and an API token with the D1 permission. It does not accept the Global API Key. |
| Turso and libSQL | The `libsql://…` URL and a token (`turso db tokens create <database>`). |
| BigQuery | The project and one of these: the JSON of a service account, the `gcloud` login (the command is below), or a service account that this login can impersonate. |

This command creates the `gcloud` login for BigQuery. The form shows it too. Without `bigquery.readonly`, Google does not let agents or the read-only mode connect. The other scopes are the ones that `gcloud` always asks for.

```sh
gcloud auth application-default login --scopes=openid,https://www.googleapis.com/auth/userinfo.email,https://www.googleapis.com/auth/cloud-platform,https://www.googleapis.com/auth/sqlservice.login,https://www.googleapis.com/auth/bigquery.readonly
```

BigQuery, D1 and Turso charge for what is read. That is why the app does not count rows or open a BigQuery view until you ask for it. In BigQuery, each query has a read limit: 1 GiB, unless you change the one of the connection. A query that goes over it does not run, and a `LIMIT` does not make it read less. What it will read and cost is shown in each request of an agent, and before running something of yours that reads more than 1 GiB or whose cost cannot be known.

### Who enforces `Read-only`

The app always checks each statement. In these cases, the server also rejects it on its own:

| Connection | The server also prevents it |
|---|---|
| PostgreSQL, MySQL | Always, except in Redshift: each query runs in a read-only transaction. In PlanetScale for MySQL nothing runs (see below) |
| SQLite | Always: the file is opened read-only |
| BigQuery | Always: the token of the session can only read, and the app checks that when it connects |
| Cloudflare D1 | Only with a token that has nothing but D1 Read |
| Turso and libSQL | Only with a token created with `--read-only` |
| MongoDB | Only if the user cannot write |
| Redis | Only with an ACL user that cannot write. The app does not check it |
| Memcached | Never |

PlanetScale for MySQL, like any Vitess, does not confirm that a transaction is read-only. That is why the `Read-only` safe mode does not run there, and the reads of agents run only if `Delete` has the same permission as `Read`. PlanetScale for PostgreSQL does not have that limit.

When a connection opens, the app asks what the user can do and shows it next to the environment. If the user can only read, the app does not ask to confirm writes, and the agents that log in with that user have no permission to update or delete.

The approval window says which case applies, and states that the server enforces it only when the app has checked it. To avoid depending on your own login, add a separate one for agents in the connection form. If a read in D1 does change data, the app pauses the access of all agents and tells you.

## Connect an agent

1. Create a connection.
2. Install `makisql` from Settings > CLI mode. The folder that you choose has to be in your `PATH`.
3. Install the [skill for agents](skills/makisql/SKILL.md) from Settings > CLI mode, which has a row for each place where your agents look for it, or with `makisql skill install`. It goes in `~/.agents/skills/makisql`, which Codex, Cursor, Gemini CLI, OpenCode and others read, with a link in `~/.claude/skills` for Claude Code. With `--dir .claude/skills` it goes in a single project. Install it again after you update the app. If your agent does not use skills, ask it to read `makisql guide`: it is the same text.

```sh
makisql connections
makisql query shop-local 'SELECT count(*) FROM orders' --reason 'Count the orders'
makisql dump shop-local --output shop.dump --table orders --reason 'Copy the orders'
makisql restore shop-test shop.dump --reason 'Test with real data'
```

The `Read` permission is enough for a dump, and afterwards the agent can read the whole file. A restore needs `Delete`, because it runs everything in the file. What is restored is a private copy, made before you are asked to approve.

If the agent runs in a sandbox, it has to be able to use the socket that Settings > CLI mode shows.

### Connect an app without a shell

Claude Desktop and other apps cannot run commands, so for them `makisql mcp` is an [MCP](https://modelcontextprotocol.io) server. It has three tools: `connections`, `schema` and `query`. You approve each request in Maki in the same way. Dumps and restores are only in the command line.

If your agent has a shell, use the skill instead of this one, and not both.

In Claude Desktop, open Settings > Developer > Edit Config, add this to `claude_desktop_config.json` and restart it. You do not need to install `makisql` first, but the path has to be whole: apps do not have the `PATH` of your terminal.

```json
{
  "mcpServers": {
    "makisql": {
      "command": "/Applications/Maki.app/Contents/Helpers/makisql",
      "args": ["mcp"]
    }
  }
}
```

Other clients ask for the same command and argument. A call ends after 225 seconds, with the time that you take to approve it, and then the request leaves the screen. If your client gives up earlier, raise its limit. In Codex it is `tool_timeout_sec`, 60 seconds by default. Restart the client after you update Maki.

## Dumps and restores

In the app, they are in the File menu and in the context menu of the sidebar. A dump copies a whole database, or only some tables or collections, to a single file. It does not need write permission.

| Engine | File | What it needs | What it leaves out |
|---|---|---|---|
| PostgreSQL | `.dump` or `.sql` | `pg_dump` to copy and `pg_restore` to restore a `.dump`, of the version of the server or later (`brew install postgresql@17`). Restoring a `.sql` needs nothing. | Roles, tablespaces and other databases |
| MySQL | `.sql` | Nothing | Users and permissions |
| MongoDB | `.archive`, compatible with `mongorestore` | Nothing | Users and roles |
| SQLite | `.db` | Nothing | Nothing. It can keep deleted text if there are search tables (FTS). |
| SQLite, Cloudflare D1, Turso | `.sql` | Nothing | `user_version`, `application_id`, the `ANALYZE` statistics, and the content of FTS indexes that do not store their text. In D1 and Turso, the rows read are charged. If it does not fit in one request, the D1 copy is not of a single moment, and a D1 table with 100 columns cannot be copied. |
| Redis | `.redisdump`, which [only this app reads](docs/redis-dump.md) | Nothing | Users, configuration and functions. The keys are not all from the same moment. |

Memcached has no dumps: the server does not guarantee that it lists every key. Neither does BigQuery: export the tables and the results to CSV or JSON. CockroachDB and Redshift are not copied, because `pg_dump` does not copy them.

What was left out appears as a warning at the end. Before a restore, the app shows what the file has, what it deletes and which tables it adds rows to, and asks for confirmation. In MySQL, a file that changes a database other than the target is rejected. A restore runs everything in the file, so only restore files that you trust. If it fails, SQLite and D1 undo everything, and so does PostgreSQL, unless the file has statements that do not allow it. Turso may keep a part. MySQL, MongoDB and Redis keep what was already restored. D1 continues with the file that it already received, even if you stop the restore. You can stop a dump or a restore that you approved for an agent from CLI activity.

## Security model

1. The connections are stored in a single Keychain item. The key that encrypts the schema cache on disk is there too. `makisql` talks to the app through a local socket and never receives credentials.
2. Each request of an agent is approved with Touch ID, or with a button if you choose it in the settings or the Mac has no Touch ID at that moment, and exactly the statement or the file that was shown is what runs. You can also approve, for a while or until it quits, what that agent or that terminal asks for next: only reading, also updating, or also deleting. Settings > CLI mode says which duration appears chosen, and each connection can have its own.
3. The CLI mode is chosen per connection: `Read`, `Update` and `Delete` can be `Deny`, `Ask` or `Allow`. None has more permission than the one before it. The initial value is `Read` in `Ask` and the rest in `Deny`. Raising any of them requires Touch ID. If you can only read in that connection, `Update` and `Delete` stay in `Deny`.
4. What each statement does is decided by a classifier of our own. When in doubt, it asks for `Delete`. Depending on the connection, [the server](#who-enforces-read-only) also guarantees that a read changes nothing.
5. Every request stays in the activity log, without the returned data. "Pause CLI mode" rejects them all.
6. An update is installed only if the team that signed the app that you have also signed it, if Apple notarized it and if it is newer.

**Limits.** With `Allow`, nobody looks at the request before it runs. With the `Allow` button instead of Touch ID, also when the lid is closed, a program that can click on your screen can approve. Only the app tells `Update` and `Delete` apart: an `UPDATE` can fire a trigger that deletes. The CLI mode does not replace the permissions of the server: for production, also use a read-only user. What an approved query returns is in the hands of the agent. None of this protects against a program that already controls your macOS session. The app lock hides the windows, but does not encrypt anything.

## Development

`swift build` builds with SwiftPM, after `scripts/rust.sh`, which builds the Rust library. The tests run with `scripts/dev.sh`, which uses `swiftc` and also works inside a sandbox:

```sh
scripts/dev.sh build                      # every module
scripts/dev.sh test DBPolicy              # the tests of one module
scripts/dev.sh test-all                   # all of them, with one process per module
scripts/dev.sh check-package              # Package.swift and scripts/modules.txt match
scripts/dev.sh run uisnap .build/snaps    # the main screens, in light and dark
```

With SwiftPM, run one module at a time: `swift test --filter DBPolicyTests`. `swift test` without a filter puts everything in a single process, and the tests with a time limit fail. With a real display, an AppKit event can also end the process there with code 0 before the last test: check that the summary is there. `scripts/dev.sh` avoids both, and stops a test program that does not finish in 10 minutes (`DEV_TEST_LIMIT`, in seconds). The images of the sheets and of the other states are written by the tests of each interface module to `$DEV_OUT/snapshots`.

The icons are drawn with `scripts/dev.sh run uisnap --icon prod Resources/AppIcon-prod.icns` (or `nightly`).

The screenshots of this README are in `docs/images` and come from `uisnap`, with made-up data: `query`, `form-pasted`, `approval-read` and `approval-write-production`, in their `-light` version. If one of those screens changes, copy the new image there without the suffix.

### Tests against real servers

They are skipped if the variable of each engine is not set. They create objects with random names and delete them at the end, so use a test database where the user can create tables. For example, with Homebrew:

```sh
brew install postgresql@17 mysql redis memcached
brew tap mongodb/brew && brew install mongodb-community
brew services start postgresql@17         # and the others that you want to test
"$(brew --prefix postgresql@17)/bin/createdb" scratch
mysql -u root -e 'CREATE DATABASE scratch'

export MAKISQL_TEST_POSTGRES_URL="postgres://$USER@localhost/scratch"
export MAKISQL_TEST_MYSQL_URL="mysql://root@localhost/scratch"
export MAKISQL_TEST_REDIS_URL="redis://localhost:6379/15"
export MAKISQL_TEST_MEMCACHED_URL="memcached://localhost:11211"
export MAKISQL_TEST_MONGODB_URL="mongodb://localhost:27017/scratch"
scripts/dev.sh test DBPostgres --filter RealServerTests
```

SQLite needs no variables: its tests use the SQLite of macOS. The tests of the services use real accounts. Create an empty database and separate tokens for them, and delete them afterwards:

| Variable | Value |
|---|---|
| `MAKISQL_TEST_D1_URL` | `d1://<account>/<database>?token=…`, with D1 Edit |
| `MAKISQL_TEST_D1_READ_TOKEN` | A token with only D1 Read |
| `MAKISQL_TEST_TURSO_URL` | `libsql://…?authToken=…` |
| `MAKISQL_TEST_TURSO_READ_TOKEN` | A token created with `--read-only` |
| `MAKISQL_TEST_BIGQUERY_URL` | `bigquery://<project>/<dataset>?location=US`. Without `credentials_base64=…` it uses the `gcloud` login. It costs a few cents. |

The modules are `DBPostgres`, `DBMySQL`, `DBRedis`, `DBMemcached`, `DBMongo`, `DBRemoteSQLite`, `DBBigQuery` and `DBDump`. The tests of `DBDump` make a dump and restore it into another database: the user has to be able to create databases, and PostgreSQL needs `pg_dump` and `pg_restore`.

## License

MIT, see [LICENSE](LICENSE). Some tests use data from other projects, with their licenses in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
