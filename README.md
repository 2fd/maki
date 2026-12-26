# Maki

Cliente de bases de datos nativo para macOS, para vos y para tus agentes. Pegás un connection string y abrís la base. Tus agentes usan las mismas conexiones desde la terminal, y cada pedido corre solo si lo aprobás con tu huella, salvo lo que vos decidas permitir sin preguntar.

PostgreSQL · MySQL · SQLite · Cloudflare D1 · Turso · BigQuery · Redis · Memcached · MongoDB

![Una query en Maki: las tablas a la izquierda, el editor y los resultados al centro](docs/images/query.png)

Necesita macOS 26 o posterior y usa una sola librería de terceros, que lee SQL ([sqlparser](https://github.com/apache/datafusion-sqlparser-rs)). Podés [descargarla](#descargar) o [compilarla](#compilar-e-instalar). El detalle de cada función está en [docs/SPEC.md](docs/SPEC.md).

## Lo principal

### Una interfaz simple

Una ventana por conexión: las tablas a la izquierda, los datos y las queries al centro, la fila elegida a la derecha. El diseño es el mismo en todos los motores.

- **Siempre sabés dónde estás.** El entorno, tus permisos y el estado de la conexión están a la vista, y `Production` se ve en rojo.
- **Nada se guarda sin que lo veas.** Editás en la grilla, y ⌘S muestra las sentencias exactas antes de aplicarlas.
- **Lo más usado está en el teclado.** ⌘⇧O abre cualquier tabla o query guardada, ⌘K cambia de base y ⌘↩ ejecuta.

### Pegá el connection string y listo

<img src="docs/images/form-pasted.png" width="380" align="right" alt="El formulario de una conexión nueva, completado con lo que se pegó">

Con ⌘V en la ventana de conexiones, el formulario se completa solo. Lo podés pegar como lo tengas:

- Una URI: `postgres://…`, `mysql://…`, `mongodb+srv://…`, `redis://…`
- Una línea de un `.env`: `DATABASE_URL="postgres://…"`
- JDBC o libpq: `jdbc:postgresql://…`, `host=… dbname=…`
- Un comando: `psql …`, `mysql …`, `mongosh …`, `redis-cli …`

Si el password tiene `@`, `#` o `/` sin escapar, también lo entiende, y te avisa si hay más de una forma de leerlo. Todo se guarda en el Keychain.

Qué necesita cada servicio está en [Conexiones](#conexiones).

<br clear="right">

### Un CLI para tus agentes

`makisql` les da a Claude Code y a otros agentes acceso a tus conexiones, sin darles las credenciales. Incluye una [skill](skills/makisql/SKILL.md) que les enseña a usarlo.

```sh
makisql query shop-production - --reason 'Ver si el deploy de ayer dejó órdenes en pending' <<'SQL'
SELECT status, count(*) AS orders, sum(total) AS revenue
FROM orders
WHERE created_at >= now() - interval '7 days'
GROUP BY status
ORDER BY revenue DESC;
SQL
```

También sirve para ver schemas y para hacer dumps y restores. Fuera de una terminal responde en JSON. Los pasos para instalarlo están en [Conectar un agente](#conectar-un-agente).

### Cada query de un agente se aprueba con tu huella

Maki te muestra quién la pide, en qué base, por qué, y la sentencia completa. Corre exactamente lo que ves, una sola vez.

| Una lectura | Un borrado sin `WHERE` |
|---|---|
| ![Un pedido de Claude para leer órdenes en producción, a la espera de Touch ID](docs/images/approval-read.png) | ![Un pedido de Claude que borra todas las filas de una tabla, con el aviso de que puede destruir datos](docs/images/approval-write-production.png) |

- **Solo leer, por defecto.** En cada conexión, el CLI mode dice si leer, cambiar y borrar se rechaza, se pregunta o se permite. Darles más permiso a los agentes exige Touch ID.
- **Lo que permitís sin preguntar se nota.** Una conexión donde los agentes pueden cambiar o borrar datos sin tu aprobación lleva el badge `Dangerous`.
- **Ningún clic aprueba.** Si la Mac no tiene Touch ID disponible, pide tu password de macOS. Esa alternativa se puede apagar.
- **Todo queda registrado,** sin los datos devueltos, y "Pause CLI mode" corta el acceso de todos.

Qué cubre y qué no está en [Modelo de seguridad](#modelo-de-seguridad).

## Compilar e instalar

Hace falta Xcode 26 o posterior, [Rust](https://rustup.rs) y un certificado de Apple. Alcanza con uno gratuito: Xcode > Settings > Accounts > Manage Certificates > + > Apple Development.

```sh
make build      # compila Maki Nightly en dist/nightly
make open       # la instala en ~/Applications y la abre, o la trae al frente si ya está abierta
make restart    # compila, cierra la que esté abierta y abre la nueva (también: make reset)
```

Con `CHANNEL=prod` hacen lo mismo con Maki, que es una app separada. `restart` la cierra como ⌘Q: si hay cambios sin guardar te pregunta, y si no la dejás cerrar no reemplaza nada. Si la compilación falla, la app abierta queda como estaba. También están `make quit`, `make test` y `make clean`.

Con un certificado, macOS reconoce cada versión nueva y no vuelve a pedir el password del Keychain. Sin certificado, el script se detiene. Con `ADHOC=1` compila igual, pero macOS vuelve a pedir el password después de cada build. El equipo de Apple que firma está en el `Makefile`; para usar otro, `make build CODESIGN_TEAM=<equipo>`.

## Descargar

Cada [release](https://github.com/2fd/maki/releases) trae `maki-<versión>-arm64.dmg`, firmado y notarizado por Apple, para Macs con Apple silicon. Abrilo y arrastrá Maki a Applications antes de usarla: si la abrís desde el `.dmg`, macOS la corre en una copia temporal y no se puede instalar `makisql`.

Maki busca versiones nuevas al abrirse y una vez por día, y te avisa en la ventana de conexiones. Cuando elegís "Install and Relaunch", la descarga, comprueba que la firmó el mismo desarrollador y que Apple la notarizó, y sale como ⌘Q: si cancelás, no cambia nada. También podés usar "Check for Updates…" en el menú de la app, o apagar el chequeo en Settings > General. Le pregunta a GitHub, sin mandar datos tuyos ni de tus conexiones. Nightly no se actualiza sola.

Para comprobar que el `.dmg` lo compiló GitHub a partir del código de ese tag, con [`gh`](https://cli.github.com):

```bash
gh attestation verify maki-0.1.0-arm64.dmg --repo 2fd/maki \
  --source-ref refs/tags/v0.1.0 \
  --signer-workflow 2fd/maki/.github/workflows/release.yml
```

## Publicar una versión

1. Cambiá `version` en `Sources/DBCore/AppIdentity.swift` y subilo a `main`.
2. Publicá un release en GitHub con el tag `v<versión>`, por ejemplo `v0.1.0`. Si el tag y la versión no coinciden, el workflow se detiene. Las copias instaladas lo ofrecen cuando tiene su `.dmg`, y nunca si está marcado como pre-release.

[`release.yml`](.github/workflows/release.yml) compila Maki, la firma, la notariza, certifica de qué commit salió y la agrega al release. Antes de empezar espera tu aprobación, en la página de la ejecución. Si falla por un secret o por Apple, corregilo y usá "Re-run jobs".

Notarizar exige una cuenta paga del Apple Developer Program. El certificado tiene que ser del equipo que está en el `Makefile`. Los secrets van en el environment `release` (Settings > Environments) y no en el repositorio, para que solo los lea el job que lo nombra. Ese environment solo acepta tags `v*` y pide la aprobación de un revisor:

| Secret | Valor |
|---|---|
| `DEVELOPER_ID_P12_BASE64` | El certificado `Developer ID Application` (G2) con su clave privada, exportado desde Keychain Access como `.p12` y pasado por `base64` |
| `DEVELOPER_ID_P12_PASSWORD` | El password de ese `.p12` |
| `NOTARY_KEY` | El contenido del `.p8` de una Team Key de App Store Connect (Users and Access > Integrations), con el rol Developer |
| `NOTARY_KEY_ID` | El Key ID de esa clave |
| `NOTARY_ISSUER_ID` | El Issuer ID, que aparece en la misma página |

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

PlanetScale para MySQL, como cualquier Vitess, no confirma que una transacción sea de solo lectura. Por eso ahí no corre el modo seguro `Read-only`, y las lecturas de los agentes corren solo si `Delete` tiene el mismo permiso que `Read`. PlanetScale para PostgreSQL no tiene ese límite.

Al abrir una conexión, la app pregunta qué puede hacer el usuario y lo muestra junto al entorno. Si solo puede leer, no pide confirmar escrituras, y los agentes que entran con ese usuario quedan sin permiso para cambiar ni borrar.

La ventana de aprobación dice cuál es el caso, y lo da por hecho solo cuando la app lo comprobó. Para no depender de tu propio login, cargá uno aparte para agentes en el formulario de la conexión. Si en D1 una lectura llega a cambiar datos, la app pausa el acceso de todos los agentes y te avisa.

## Conectar un agente

1. Creá una conexión.
2. Instalá `makisql` desde Settings > CLI mode. La carpeta elegida tiene que estar en tu `PATH`.
3. Instalá la [skill para agentes](skills/makisql/SKILL.md) desde Settings > CLI mode, o con `makisql skill install`. Queda en `~/.agents/skills/makisql`, con un link en `~/.claude/skills` para Claude Code. Con `--dir .claude/skills` queda solo en un proyecto. Reinstalala después de actualizar la app. Si tu agente no usa skills, pedile que lea `makisql guide`: es el mismo texto.

```sh
makisql connections
makisql query shop-local 'SELECT count(*) FROM orders' --reason 'Contar las órdenes'
makisql dump shop-local --output shop.dump --table orders --reason 'Copiar las órdenes'
makisql restore shop-test shop.dump --reason 'Probar con datos reales'
```

Para un dump alcanza con el permiso `Read`, y después el agente puede leer todo el archivo. Un restore necesita `Delete`, porque corre todo lo que hay en el archivo. Lo que se restaura es una copia privada, tomada antes de pedirte la aprobación.

Si el agente corre en un sandbox, tiene que poder usar el socket que muestra Settings > CLI mode.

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
2. Cada pedido de un agente se aprueba con Touch ID, y corre exactamente la sentencia o el archivo que se mostró. También podés aprobar por un rato, o hasta que se cierre, lo que ese agente o esa terminal pida después: solo leer, también cambiar, o también borrar.
3. El CLI mode se elige por conexión: `Read`, `Update` y `Delete` pueden estar en `Deny`, `Ask` o `Allow`. Ninguno tiene más permiso que el anterior. El valor inicial es `Read` en `Ask` y lo demás en `Deny`. Subir cualquiera exige Touch ID. Si vos solo podés leer en esa conexión, `Update` y `Delete` quedan en `Deny`.
4. Qué hace cada sentencia lo decide un clasificador propio. Ante la duda, pide `Delete`. Que una lectura no cambie nada lo garantiza también, según la conexión, [el servidor](#quién-garantiza-el-read-only).
5. Todo pedido queda en el registro de actividad, sin los datos devueltos. "Pause CLI mode" los rechaza a todos.
6. Una actualización se instala solo si la firmó el mismo equipo que firmó la app que tenés, si Apple la notarizó y si es más nueva.

**Límites.** Con `Allow` nadie mira el pedido antes de que corra. La diferencia entre `Update` y `Delete` la hace solo la app: un `UPDATE` puede disparar un trigger que borra. El CLI mode no reemplaza los permisos del servidor: para producción usá además un usuario de solo lectura. Lo que devuelve una consulta aprobada queda en manos del agente. Nada de esto protege de un programa que ya controla tu sesión de macOS. El bloqueo de la app oculta las ventanas, pero no cifra nada.

## Desarrollo

`swift build` compila con SwiftPM, después de `scripts/rust.sh`, que compila la librería en Rust. Los tests van con `scripts/dev.sh`, que usa `swiftc` y también funciona dentro de un sandbox:

```sh
scripts/dev.sh build                      # todos los módulos
scripts/dev.sh test DBPolicy              # los tests de un módulo
scripts/dev.sh test-all                   # todos, con un proceso por módulo
scripts/dev.sh check-package              # Package.swift y scripts/modules.txt coinciden
scripts/dev.sh run uisnap .build/snaps    # las pantallas principales, en claro y oscuro
```

Con SwiftPM, corré un módulo por vez: `swift test --filter DBPolicyTests`. `swift test` sin filtro pone todo en un solo proceso, y los tests con límite de tiempo fallan. Con una pantalla real, además, un evento de AppKit puede terminar ahí el proceso con código 0 antes del último test: mirá que esté el resumen. `scripts/dev.sh` evita las dos cosas, y detiene el programa de tests que no termina en 10 minutos (`DEV_TEST_LIMIT`, en segundos). Las imágenes de las hojas y de los demás estados las dejan los tests de cada módulo de interfaz en `$DEV_OUT/snapshots`.

Los íconos se dibujan con `scripts/dev.sh run uisnap --icon prod Resources/AppIcon-prod.icns` (o `nightly`).

Las capturas de este README están en `docs/images` y salen de `uisnap`, con datos inventados: `query`, `form-pasted`, `approval-read` y `approval-write-production`, en su versión `-light`. Si cambia una de esas pantallas, copiá ahí la imagen nueva sin el sufijo.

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
