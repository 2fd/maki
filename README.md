# Maki

Cliente de bases de datos nativo para macOS 26 o posterior: PostgreSQL, MySQL, SQLite, Cloudflare D1, Turso, BigQuery, Redis, Memcached y MongoDB. Hace dumps y restores, e incluye `makisql`, un comando para que los agentes usen las mismas conexiones. Cada pedido de un agente aparece en pantalla y corre solo si lo aprobás con Touch ID.

No usa dependencias de terceros. El detalle de cada función está en [docs/SPEC.md](docs/SPEC.md).

## Compilar e instalar

Hace falta Xcode 26 o posterior y un certificado de Apple. Alcanza con uno gratuito: Xcode > Settings > Accounts > Manage Certificates > + > Apple Development.

```sh
make build      # compila Maki Nightly en dist/nightly
make open       # la instala en ~/Applications y la abre, o la trae al frente si ya está abierta
make restart    # compila, cierra la que esté abierta y abre la nueva (también: make reset)
```

Con `CHANNEL=prod` hacen lo mismo con Maki, que es una app separada. `restart` la cierra como ⌘Q: si hay cambios sin guardar te pregunta, y si no la dejás cerrar no reemplaza nada. Si la compilación falla, la app abierta queda como estaba. También están `make quit`, `make test` y `make clean`.

Con un certificado, macOS reconoce cada versión nueva y no vuelve a pedir el password del Keychain. Sin certificado, el script se detiene. Con `ADHOC=1` compila igual, pero macOS vuelve a pedir el password después de cada build. El equipo de Apple que firma está en el `Makefile`; para usar otro, `make build CODESIGN_TEAM=<equipo>`.

## Conexiones

Pegá el connection string con ⌘V en la ventana de conexiones, o soltá ahí el archivo. El formulario pide lo que falte.

| Conexión | Qué necesita |
|---|---|
| PostgreSQL, MySQL, Redis, Memcached | El connection string. También Neon, Supabase, PlanetScale y otros servidores administrados. Si el servidor pide un certificado de cliente, el archivo PEM o `.p12`. |
| Aurora, RDS y Cloud SQL con IAM | El connection string sin password, TLS que verifique al servidor, y `aws` o `gcloud` instalado y con la sesión iniciada. En Aurora y RDS, `verify-full`. En Cloud SQL, `verify-full` con el nombre DNS de la instancia, o `verify-ca` con la CA de la instancia: su IP no se puede verificar. La app pide un token en cada conexión y no lo guarda. AlloyDB solo funciona con password. |
| MongoDB Atlas | Lo que da el botón Connect, incluido el comando de `mongosh`. |
| SQLite | El archivo. La app nunca crea uno nuevo. |
| Cloudflare D1 | Account ID, database ID y un API token con el permiso D1. No acepta la Global API Key. |
| Turso y libSQL | La URL `libsql://…` y un token (`turso db tokens create <base>`). |
| BigQuery | El proyecto y una de estas opciones: el JSON de una service account, el login de `gcloud` (el comando está abajo), o una service account que ese login pueda suplantar. |

El login de `gcloud` para BigQuery se crea con este comando, que también muestra el formulario. Sin `bigquery.readonly`, Google no deja conectar ni a los agentes ni al modo de solo lectura. Los demás scopes son los que `gcloud` pide siempre.

```sh
gcloud auth application-default login --scopes=openid,https://www.googleapis.com/auth/userinfo.email,https://www.googleapis.com/auth/cloud-platform,https://www.googleapis.com/auth/sqlservice.login,https://www.googleapis.com/auth/bigquery.readonly
```

BigQuery, D1 y Turso cobran por lo que se lee. Por eso la app no cuenta filas ni abre una vista de BigQuery hasta que se lo pidas. En BigQuery, cada query tiene un tope de lectura: 1 GiB si no cambiás el de la conexión. La que lo supere no corre, y un `LIMIT` no la hace leer menos. Lo que va a leer y a costar aparece en cada pedido de un agente, y antes de correr algo tuyo que lea más de 1 GiB o cuyo costo no se pueda saber.

### Quién garantiza el `Read-only`

La app siempre revisa cada sentencia. Además, el servidor la rechaza por su cuenta en estos casos:

| Conexión | El servidor también lo impide |
|---|---|
| PostgreSQL, MySQL | Siempre, salvo en Redshift: cada consulta corre en una transacción de solo lectura. En PlanetScale para MySQL no corre nada (ver abajo) |
| SQLite | Siempre: el archivo se abre en solo lectura |
| BigQuery | Siempre: el token de la sesión solo puede leer, y la app lo comprueba al conectar |
| Cloudflare D1 | Solo con un token que tenga únicamente D1 Read |
| Turso y libSQL | Solo con un token creado con `--read-only` |
| MongoDB | Solo si el usuario no puede escribir |
| Redis | Solo con un usuario ACL que no pueda escribir. La app no lo comprueba |
| Memcached | Nunca |

PlanetScale para MySQL, como cualquier Vitess, no confirma que una transacción sea de solo lectura. Por eso ahí no corren ni los agentes con `Read-only` ni el modo seguro `Read-only`. PlanetScale para PostgreSQL no tiene ese límite.

Al abrir una conexión, la app pregunta qué puede hacer el usuario y lo muestra junto al entorno. Si solo puede leer, no pide confirmar escrituras, y los agentes que entran con ese usuario quedan en `Read-only`.

La ventana de aprobación dice cuál es el caso, y lo da por hecho solo cuando la app lo comprobó. Para no depender de tu propio login, cargá uno aparte para agentes en el formulario de la conexión. Si en D1 una lectura llega a cambiar datos, la app pausa el acceso de todos los agentes y te avisa.

## Conectar un agente

1. Creá una conexión.
2. Instalá `makisql` desde Settings > Agents. La carpeta elegida tiene que estar en tu `PATH`.
3. Instalá la [skill para agentes](skills/makisql/SKILL.md) desde Settings > Agents, o con `makisql skill install`. Queda en `~/.agents/skills/makisql`, con un link en `~/.claude/skills` para Claude Code. Con `--dir .claude/skills` queda solo en un proyecto. Reinstalala después de actualizar la app. Si tu agente no usa skills, pedile que lea `makisql guide`: es el mismo texto.

```sh
makisql connections
makisql query shop-local 'SELECT count(*) FROM orders' --reason 'Contar las órdenes'
makisql dump shop-local --output shop.dump --table orders --reason 'Copiar las órdenes'
makisql restore shop-test shop.dump --reason 'Probar con datos reales'
```

Un dump funciona con acceso `Read-only`, y después el agente puede leer todo el archivo. Un restore necesita `Read & write`. Lo que se restaura es una copia privada, tomada antes de pedirte la aprobación.

Si el agente corre en un sandbox, tiene que poder usar el socket que muestra Settings > Agents.

## Dumps y restores

En la app están en el menú File y en el menú contextual de la barra lateral. Un dump copia una base entera, o solo algunas tablas o colecciones, a un único archivo. No hace falta permiso de escritura.

| Motor | Archivo | Qué necesita | Qué no incluye |
|---|---|---|---|
| PostgreSQL | `.dump` o `.sql` | `pg_dump` para copiar y `pg_restore` para restaurar un `.dump`, de la versión del servidor o posterior (`brew install postgresql@17`). Restaurar un `.sql` no necesita nada. | Roles, tablespaces y otras bases |
| MySQL | `.sql` | Nada | Usuarios y permisos |
| MongoDB | `.archive`, compatible con `mongorestore` | Nada | Usuarios y roles |
| SQLite | `.db` | Nada | Nada. Puede conservar texto borrado si hay tablas de búsqueda (FTS). |
| SQLite, Cloudflare D1, Turso | `.sql` | Nada | `user_version`, `application_id`, las estadísticas de `ANALYZE`, y el contenido de los índices FTS que no guardan su texto. En D1 y Turso se cobran las filas leídas. Si no entra en un pedido, la copia de D1 no es de un solo instante, y una tabla de D1 con 100 columnas no se puede copiar. |
| Redis | `.redisdump`, que [solo lee esta app](docs/redis-dump.md) | Nada | Usuarios, configuración y funciones. Las claves no son todas del mismo instante. |

Memcached no tiene dumps: el servidor no garantiza listar todas las claves. BigQuery tampoco: exportá las tablas y los resultados a CSV o JSON. CockroachDB y Redshift no se copian, porque `pg_dump` no los copia.

Lo que quedó afuera aparece como aviso al terminar. Antes de un restore, la app muestra qué trae el archivo, qué borra y a qué tablas les suma filas, y pide confirmación. En MySQL se rechaza un archivo que cambia otra base que la de destino. Un restore corre todo lo que hay en él, así que restaurá solo archivos en los que confíes. Si falla, SQLite y D1 deshacen todo, y PostgreSQL también, salvo que el archivo tenga sentencias que no lo permitan. Turso puede conservar una parte. MySQL, MongoDB y Redis conservan lo que ya se restauró. D1 sigue con el archivo que ya recibió, aunque detengas el restore. Un dump o un restore que aprobaste para un agente se puede detener desde Agent activity.

## Modelo de seguridad

1. Las conexiones se guardan en un único ítem del Keychain. También está ahí la clave que cifra el cache de schemas en disco. `makisql` habla con la app por un socket local y nunca recibe credenciales.
2. Cada pedido de un agente se aprueba una sola vez, con Touch ID, y corre exactamente la sentencia o el archivo que se mostró.
3. El acceso de agentes se elige por conexión: `Off`, `Read-only` (el valor inicial) o `Read & write`. Subirlo exige Touch ID.
4. `Read-only` lo aplica siempre un clasificador propio y, según la conexión, también [el servidor](#quién-garantiza-el-read-only).
5. Todo pedido queda en el registro de actividad, sin los datos devueltos. "Pause agent access" los rechaza a todos.

**Límites.** `Read-only` no reemplaza los permisos del servidor: para producción usá además un usuario de solo lectura. Lo que devuelve una consulta aprobada queda en manos del agente. Nada de esto protege de un programa que ya controla tu sesión de macOS. El bloqueo de la app oculta las ventanas, pero no cifra nada.

## Desarrollo

`swift build` compila con SwiftPM. Los tests van con `scripts/dev.sh`, que usa `swiftc` y también funciona dentro de un sandbox:

```sh
scripts/dev.sh build                      # todos los módulos
scripts/dev.sh test DBPolicy              # los tests de un módulo
scripts/dev.sh test-all                   # todos, con un proceso por módulo
scripts/dev.sh check-package              # Package.swift y scripts/modules.txt coinciden
scripts/dev.sh run uisnap .build/snaps    # las pantallas principales, en claro y oscuro
```

Con SwiftPM, corré un módulo por vez: `swift test --filter DBPolicyTests`. `swift test` sin filtro pone todo en un solo proceso, y los tests con límite de tiempo fallan. Las imágenes de las hojas y de los demás estados las dejan los tests de cada módulo de interfaz en `$DEV_OUT/snapshots`.

Los íconos se dibujan con `scripts/dev.sh run uisnap --icon prod Resources/AppIcon-prod.icns` (o `nightly`).

### Tests contra servidores reales

Se saltean si no está la variable de cada motor. Crean objetos con nombres al azar y los borran al terminar, así que usá una base de prueba donde el usuario pueda crear tablas. Por ejemplo, con Homebrew:

```sh
brew install postgresql@17 mysql redis memcached
brew tap mongodb/brew && brew install mongodb-community
brew services start postgresql@17         # y los demás que quieras probar
"$(brew --prefix postgresql@17)/bin/createdb" scratch
mysql -u root -e 'CREATE DATABASE scratch'

export MAKISQL_TEST_POSTGRES_URL="postgres://$USER@localhost/scratch"
export MAKISQL_TEST_MYSQL_URL="mysql://root@localhost/scratch"
export MAKISQL_TEST_REDIS_URL="redis://localhost:6379/15"
export MAKISQL_TEST_MEMCACHED_URL="memcached://localhost:11211"
export MAKISQL_TEST_MONGODB_URL="mongodb://localhost:27017/scratch"
scripts/dev.sh test DBPostgres --filter RealServerTests
```

SQLite no necesita variables: sus tests usan el SQLite de macOS. Los de los servicios usan cuentas de verdad. Creá para ellos una base vacía y tokens propios, y borralos después:

| Variable | Valor |
|---|---|
| `MAKISQL_TEST_D1_URL` | `d1://<cuenta>/<base>?token=…`, con D1 Edit |
| `MAKISQL_TEST_D1_READ_TOKEN` | Un token con solo D1 Read |
| `MAKISQL_TEST_TURSO_URL` | `libsql://…?authToken=…` |
| `MAKISQL_TEST_TURSO_READ_TOKEN` | Un token creado con `--read-only` |
| `MAKISQL_TEST_BIGQUERY_URL` | `bigquery://<proyecto>/<dataset>?location=US`. Sin `credentials_base64=…` usa el login de `gcloud`. Cuesta unos centavos. |

Los módulos son `DBPostgres`, `DBMySQL`, `DBRedis`, `DBMemcached`, `DBMongo`, `DBRemoteSQLite`, `DBBigQuery` y `DBDump`. Los tests de `DBDump` hacen un dump y lo restauran en otra base: el usuario tiene que poder crear bases, y para PostgreSQL hacen falta `pg_dump` y `pg_restore`.

## Licencia

MIT, ver [LICENSE](LICENSE). Algunos tests usan datos de otros proyectos, con sus licencias en [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
