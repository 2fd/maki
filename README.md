# Maki

Cliente de bases de datos nativo para macOS 26 o posterior: PostgreSQL, MySQL, Redis, Memcached y MongoDB. Hace dumps y restores, e incluye `dbq`, un comando para que los agentes usen las mismas conexiones. Cada pedido de un agente aparece en pantalla y corre solo si lo aprobás con Touch ID.

No usa dependencias de terceros. El detalle de cada función está en [docs/SPEC.md](docs/SPEC.md).

## Compilar e instalar

Hace falta Xcode 26 o posterior y un certificado de Apple. Alcanza con uno gratuito: Xcode > Settings > Accounts > Manage Certificates > + > Apple Development.

```sh
scripts/build-app.sh prod       # dist/prod/Maki.app
scripts/build-app.sh nightly    # dist/nightly/Maki Nightly.app, separada de la otra
```

Después copiá la app a `/Applications`. Con un certificado, macOS reconoce cada versión nueva y no vuelve a pedir el password del Keychain. Sin certificado, el script se detiene. Con `--adhoc` compila igual, pero macOS vuelve a pedir el password después de cada build. Si tenés certificados de varios equipos y ninguna app instalada, elegí uno con `CODESIGN_IDENTITY`.

## Conectar un agente

1. Creá una conexión: pegá el connection string con ⌘V en la ventana de conexiones.
2. Instalá `dbq` desde Settings > Agents. La carpeta elegida tiene que estar en tu `PATH`.
3. Instalá la [skill para agentes](skills/dbq/SKILL.md) desde Settings > Agents, o con `dbq skill install`. Queda en `~/.agents/skills/dbq`, con un link en `~/.claude/skills` para Claude Code. Con `--dir .claude/skills` queda solo en un proyecto. Reinstalala después de actualizar la app. Si tu agente no usa skills, pedile que lea `dbq guide`: es el mismo texto.

```sh
dbq connections
dbq query shop-local 'SELECT count(*) FROM orders' --reason 'Contar las órdenes'
dbq dump shop-local --output shop.dump --table orders --reason 'Copiar las órdenes'
dbq restore shop-test shop.dump --reason 'Probar con datos reales'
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
| Redis | `.redisdump`, que [solo lee esta app](docs/redis-dump.md) | Nada | Usuarios, configuración y funciones. Las claves no son todas del mismo instante. |

Memcached no tiene dumps: el servidor no garantiza listar todas las claves. CockroachDB y Redshift tampoco, porque `pg_dump` no los copia.

Lo que quedó afuera aparece como aviso al terminar. Antes de un restore, la app muestra qué trae el archivo, qué borra y a qué tablas les suma filas, y pide confirmación. En MySQL se rechaza un archivo que cambia otra base que la de destino. Un restore corre todo lo que hay en él, así que restaurá solo archivos en los que confíes. Si falla, PostgreSQL deshace todo, salvo que el archivo tenga sentencias que no lo permitan. MySQL, MongoDB y Redis conservan lo que ya se restauró. Un dump o un restore que aprobaste para un agente se puede detener desde Agent activity.

## Modelo de seguridad

1. Las conexiones se guardan en un único ítem del Keychain. `dbq` habla con la app por un socket local y nunca recibe credenciales.
2. Cada pedido de un agente se aprueba una sola vez, con Touch ID, y corre exactamente la sentencia o el archivo que se mostró.
3. El acceso de agentes se elige por conexión: `Off`, `Read-only` (el valor inicial) o `Read & write`. Subirlo exige Touch ID.
4. `Read-only` se aplica dos veces: un clasificador propio y, en PostgreSQL y MySQL, una transacción de solo lectura.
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

export DBQ_TEST_POSTGRES_URL="postgres://$USER@localhost/scratch"
export DBQ_TEST_MYSQL_URL="mysql://root@localhost/scratch"
export DBQ_TEST_REDIS_URL="redis://localhost:6379/15"
export DBQ_TEST_MEMCACHED_URL="memcached://localhost:11211"
export DBQ_TEST_MONGODB_URL="mongodb://localhost:27017/scratch"
scripts/dev.sh test DBPostgres --filter RealServerTests
```

Los módulos son `DBPostgres`, `DBMySQL`, `DBRedis`, `DBMemcached`, `DBMongo` y `DBDump`. Los tests de `DBDump` hacen un dump y lo restauran en otra base: el usuario tiene que poder crear bases, y para PostgreSQL hacen falta `pg_dump` y `pg_restore`.
