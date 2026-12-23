# The `.redisdump` format

A copy of one Redis database: each key with its value, as `DUMP` serializes it, and its expiration. Redis has no portable format for this: an RDB file has all the databases of a server, and a client cannot load it.

The code is in `Sources/DBRedis/Dump`. This page is enough to write another reader. It describes version 1.

## Layout

UTF-8 text, one JSON object per line, without a byte order mark. Every line ends with a line feed (`\n`), also the last one.

```
{"format":"redisdump","version":1,"product":"Redis","serverVersion":"7.0.0","database":0,"clusterNode":false,"createdAt":"2026-01-02T03:04:05Z"}
{"key":"bXlrZXk=","type":"string","expiresAt":null,"size":13,"value":"AMAKCgBun1dFDq5juw=="}
{"key":"/wA=","type":"string","expiresAt":1767326645000,"size":13,"value":"AMAKCgBun1dFDq5juw=="}
{"end":true,"keys":2,"leftOut":0,"sha256":"71ecd172da372118d7bf59602bbf666cd399e7f19e2e538e53822c5cf9237f53"}
```

A writer puts the members in this order and adds no spaces. A reader may depend on it, so it can take a long value in parts, without a JSON parser that needs the whole line.

### First line

| Member | Content |
|---|---|
| `format` | Always `redisdump`. Every version starts with `{"format":"redisdump","version":`. |
| `version` | `1`. Refuse any other: a change that an old reader would get wrong has a new number. |
| `product`, `serverVersion` | The server, for example `Valkey` and `8.0.1`. The version may be empty. |
| `database` | Number of the database. |
| `clusterNode` | `true` if the server was one node of a cluster. The other nodes have more keys. |
| `createdAt` | ISO 8601, in UTC, by the clock of the client. |

### One line for each key

| Member | Content |
|---|---|
| `key` | Name of the key, in base64. It may be empty, and has any bytes. |
| `type` | What `TYPE` says: `string`, `hash`, `list`, `set`, `zset`, `stream`, or the name that a module gives. For information only. |
| `expiresAt` | Milliseconds since 1970 by the clock of the server, or `null` if the key does not expire. |
| `size` | Bytes of the value before base64. |
| `value` | The reply to `DUMP`, in base64. |

Base64 is the standard alphabet with padding and without line breaks. The text members (`product`, `serverVersion`, `type`) have at most 64 characters of printable ASCII, without `"` or `\`; the writer changes any other to `?`.

Keys have no order. `SCAN` can return a key twice, and the writer skips the repeated ones among the last 500,000 or more. If a key still appears twice, the last line is the newest.

### Last line

| Member | Content |
|---|---|
| `end` | Always `true`. |
| `keys` | How many lines of keys there are. |
| `leftOut` | Keys that the user could not read, so the file does not have them. |
| `sha256` | SHA-256, in lowercase hexadecimal, of every byte of the file before `"sha256"`: all the lines above, and the start of this one up to its last comma. |

To check it by hand:

```sh
perl -0777 -pe 's/"sha256":"[0-9a-f]{64}"\}\n\z//' file.redisdump | shasum -a 256
```

## Reading

1. Read the whole file before you write a key. It is complete only if it has the last line, nothing after it, and the right `keys` and `sha256`. The checksum finds damage. It does not prove who made the file.
2. Skip the keys with an `expiresAt` that already passed, by the clock of the server (`TIME`).
3. For the others, send `RESTORE key time value ABSTTL`, where `time` is `expiresAt`, or `0` for `null`. Before Redis 5 there is no `ABSTTL`: send the milliseconds that are left, at least `1`.
4. Add `REPLACE`, which exists since Redis 3, only if the user asked for it. Without it, the server answers `BUSYKEY` for a key that exists and does not change it.

The value ends with a version and a checksum of its own, which the server verifies. A server reads values of its version and of older ones, and answers `DUMP payload version or checksum are wrong` to newer ones. Redis and Valkey have different formats since Redis 7.4, so a value may not pass from one to the other.

A restore cannot be undone, and is not one transaction. If it stops halfway, run it again without `REPLACE`: the keys in place stay as they are.

## What a dump does not have

- **One moment for all.** Redis has no snapshots for clients. The value and the expiration of one key are of the same moment, because they are read in a transaction (if the server has them), but two keys may be of different moments. A key that was created or deleted during the dump may be in the file or not.
- **The other databases**, users, configuration, functions, and scripts.
- **Expirations of single members in KeyDB** (`EXPIREMEMBER`). KeyDB does not put them in the reply to `DUMP`, so after a restore those members never expire. The fields of a hash with an expiration in Redis 7.4 (`HEXPIRE`) do not have this problem.
- **Idle time and access frequency** of the keys, which only matter to evict them.
