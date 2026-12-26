# Maki: spec

Cliente de bases de datos nativo para macOS, con un CLI (`makisql`) para que los agentes consulten las mismas conexiones. Cada query de un agente se muestra y se confirma con Touch ID antes de ejecutarse, salvo que la conexión la permita sin preguntar.

Este documento es la guía de construcción. Cada feature tiene un ID; el código, los tests y las revisiones se refieren a esos IDs.

- **Nombre de trabajo:** app `Maki`, bundle `dev.frami.maki`, CLI `makisql`. Se cambian en `AppIdentity` y `scripts/build-app.sh`. En nightly los tres llevan sufijo (ver 7.1): el código y los textos usan siempre `AppIdentity`, nunca el nombre escrito a mano.
- **Plataforma:** macOS 26+, Swift 6 (concurrencia estricta), SwiftUI con AppKit donde hace falta (grilla y editor).
- **Dependencias de terceros:** ninguna.
- **Inspiración:** la disposición y los flujos de TablePro. TablePro es AGPL-3.0: no se lee ni se copia su código, ni se usan su nombre ni sus íconos. Tampoco se copian sus textos, su documentación ni sus capturas.
- **Licencia:** MIT. No entra código AGPL ni GPL, tampoco traducido o reescrito de cerca. La regla vale también para los agentes.

## 1. Decisiones

| # | Decisión | Motivo |
|---|---|---|
| D1 | La app es la única que conoce credenciales y abre conexiones. `makisql` solo habla con la app por un Unix socket. | Un agente nunca ve un password ni puede saltearse la aprobación. |
| D2 | Una aprobación por ejecución, salvo para las acciones que la conexión tiene en `Allow`. Una acción que pregunta se puede aprobar por un rato, para el mismo agente o terminal (APR-9), y cubre las menores (APR-10). | Es lo pedido: ver cada query y confirmarla, o decidir de antemano cuáles no. |
| D3 | El acceso de agentes es el **CLI mode** de cada conexión: una matriz de `Read`, `Update` y `Delete` por `Deny`, `Ask` y `Allow` (ver CLI mode, en la sección 5). Las nuevas nacen con `Read` en `Ask` y lo demás en `Deny`. | Default seguro y sin fricción, y borrar no viene junto con cambiar. |
| D4 | Lo que está en `Deny` se rechaza **sin** mostrar la ventana. Con cualquier acceso, tampoco la muestra un comando que el parser de la app no puede leer: vuelve como error de sintaxis, con su posición. | Evita aprobar algo por cansancio. |
| D5 | Read-only se aplica dos veces: clasificador propio y restricción del motor (transacción `READ ONLY`), donde el servidor la ofrece (ver D14). Ante la duda, se rechaza. | Ninguna de las dos capas alcanza sola. |
| D6 | Protocolos de red propios sobre Network.framework. | Superficie de supply chain mínima en el proceso que custodia credenciales: la única librería de terceros es la de D16. Además, resultados en formato texto, que muestran cualquier tipo. |
| D7 | Los connection strings (host, usuario, password y todo lo demás) se guardan en un único ítem del Keychain. En disco no queda ningún dato de conexión: el registro de actividad guarda los errores con el servidor, el usuario, el proyecto y la cuenta de nube reemplazados por marcas. La sentencia se guarda como la escribió el agente, sin sus secretos. | Si la config fuese un JSON en disco, un agente podría editarla y darse permisos, o redirigir el host para robar el password. |
| D8 | El Keychain no pide el password de macOS en el uso normal: la app lee el ítem una vez por ejecución, lo mantiene en memoria y va firmada con un certificado de Apple. | macOS reconoce a la app por su firma. Con una firma ad-hoc, cada build es una app nueva y vuelve a preguntar. |
| D9 | Hay dos canales, `prod` y `nightly`, que son apps separadas. | Se puede probar una nightly sin arriesgar las conexiones ni la app de todos los días. |
| D10 | Los dumps de Postgres los hacen `pg_dump` y `pg_restore` del usuario; los de MySQL, MongoDB y Redis, la app. | El esquema de Postgres no se puede reconstruir entero desde el catálogo sin riesgo de un backup incompleto. En los otros motores el servidor entrega su propia definición. |
| D11 | El archivo de un dump pedido por un agente lo abre `makisql`, que le pasa el descriptor a la app. La app nunca abre una ruta que le dio un agente. | Si la abriese la app, un agente en un sandbox podría hacerle pisar o leer cualquier archivo del usuario. |

## 2. Motores

| Motor | Compatibles | Protocolo | Autenticación |
|---|---|---|---|
| PostgreSQL | CockroachDB, Neon, Supabase, Timescale, Yugabyte, Redshift, PgBouncer | Wire v3 | SCRAM-SHA-256, MD5, cleartext (solo con TLS) |
| MySQL | MariaDB, TiDB, Aurora, PlanetScale/Vitess (sin sesiones de solo lectura, ver D14) | Protocolo de texto 4.1+ | `caching_sha2_password`, `mysql_native_password` |
| Redis | Valkey, KeyDB, Dragonfly, Upstash, ElastiCache | RESP2/RESP3 | `AUTH` con y sin usuario ACL |
| Memcached | ElastiCache, Memorystore | Texto | ninguna (SASL fuera de v1) |
| MongoDB | Atlas, DocumentDB, FerretDB | `OP_MSG` + BSON | SCRAM-SHA-256, SCRAM-SHA-1 |

- **ENG-1** TLS con modos `disable`, `prefer`, `require`, `verify-ca`, `verify-full`; CA propia opcional. `verify-ca` exige una CA propia: con las públicas, sin mirar el nombre, cualquiera que tenga un dominio pasaría por el servidor. Lo decide el contenido del archivo y no su ruta. Postgres y MySQL negocian STARTTLS.
- **ENG-2** Túnel SSH con `/usr/bin/ssh` del sistema (usa `~/.ssh/config`, agente y claves). Sin password de SSH en v1. TLS valida contra el host original, no contra `127.0.0.1`.
- **ENG-3** Timeout de conexión y de query, y cancelación real en el servidor (`CancelRequest`, `KILL QUERY`, `killOp`; en Redis y Memcached se cierra la conexión). Cerrar una ventana o salir también cancela, y espera hasta 5 s a que el servidor confirme que paró.
- **ENG-4** Reconexión automática de sesiones interactivas caídas. Nunca se reintenta una sentencia que pudo haberse ejecutado, ni corre en otra base que la que muestra su tab: si la base ya no existe, falla hasta que el usuario elija otra.
- **ENG-5** Límite de filas en streaming: al llegar al límite se corta la lectura y se marca el resultado como truncado.

### Servicios y motores nuevos

| Conexión | Motor | Transporte | Qué garantiza el readonly |
|---|---|---|---|
| Archivo SQLite | `sqlite` | libsqlite3 del sistema | SQLite: archivo abierto en solo lectura y autorizador |
| Cloudflare D1 | `sqlite` | API REST | la app; también el servidor, si el token de agentes es *D1 Read* |
| Turso y libSQL | `sqlite` | Hrana sobre HTTPS | la app; también el servidor, si el token de agentes es de solo lectura |
| BigQuery | `bigquery` | API REST v2 | BigQuery: token con permiso `bigquery.readonly`, y ensayo previo |
| Aurora, RDS, PlanetScale, Cloud SQL, AlloyDB, Neon, Supabase | `postgres` o `mysql` | el de siempre | igual que el motor; en PlanetScale MySQL no corre nada en solo lectura |
| MongoDB Atlas | `mongodb` | el de siempre | la app; también el servidor, si el usuario solo puede leer |

**Decisiones**
- **D12** El motor define el lenguaje y las reglas; el servicio define cómo se llega. D1 y Turso son SQLite con otro transporte.
- **D13** Una conexión puede tener **credenciales aparte para agentes** (usuario y password, o token). Si están, los agentes usan solo esas. Es la forma de que el servidor también garantice el readonly, en cualquier motor.
- **D14** La interfaz distingue "lo garantiza el servidor" de "lo garantiza la app", por conexión. Solo dice lo primero cuando la app lo comprobó; ante la duda, lo segundo. Para aprobar un pedido usa lo que dijo la última sesión de esa conexión, así que el primero desde que se abrió la app dice lo segundo, salvo en BigQuery. Antes de ejecutar se comprueba otra vez: si el servidor ya no lo garantiza, no se ejecuta. Vitess (PlanetScale para MySQL) no confirma que una transacción sea de solo lectura, así que ahí no corren ni las lecturas de agentes en una sesión de solo lectura (MODE-4) ni el modo seguro `Read-only` (RO-3), y el Test lo avisa.
- **D15** La app no guarda ni pide credenciales de nube generales. Para el login con IAM usa el CLI oficial ya instalado (`aws`, `gcloud`), nunca un comando escrito a mano ni uno que venga en un string pegado.
- **D16** La única librería de terceros en la app es `sqlparser` (Apache 2.0, en Rust), en una versión exacta, para que un ataque tenga que engañar a dos lectores escritos por separado. No decide sola: rechazar alcanza con cualquiera de los dos. Antes de cambiar de versión se corren los tests de `Rust/maki-sql` y de `DBPolicy`.

**Conexiones**
- **SVC-1** El selector de motor pasa a ser de servicios: PostgreSQL, MySQL, SQLite, Cloudflare D1, Turso, BigQuery, Redis, Memcached, MongoDB. El formulario muestra los campos de cada uno.
- **SVC-2** Un parámetro del string que baje la seguridad si se ignora (`sslcrl`, `gssencmode=require`, `require_auth`, `sslcert` sin su archivo, …) impide conectar hasta que se resuelva, en cualquier motor donde el driver no lo aplique. PostgreSQL aplica `channel_binding`, `target_session_attrs`, `options` y los demás de PG-2. Los demás que no se usan se avisan. Si dos parámetros o variables piden cosas distintas sobre TLS, vale el que más protege. De un bloque de variables se lee todo lo que hable de TLS del mismo servidor. Un texto con `hostaddr` siempre avisa a qué dirección va, porque el nombre del host no lo dice.
- **SVC-3** Los datos sin completar que dejan los paneles (`<password>`, `<db_password>`, `[YOUR-PASSWORD]`, `<username>`) se detectan y el formulario pide ese dato.
- **SVC-4** Las bóvedas guardadas por versiones anteriores se abren igual. Una versión anterior que encuentra conexiones nuevas lo dice y no las toca.
- **SVC-5** Las credenciales de agentes se cargan en la sección de agentes del formulario, con el comando o la pantalla donde se crean para cada servicio. Un string pegado que va a otro servidor, u otra dirección del mismo nombre, borra las que había. El token de un servicio nunca pasa a otro.

**SQLite local**
- **LITE-1** Se agrega soltando un archivo, eligiéndolo o pegando: ruta, `sqlite:///…`, `sqlite:…`, `file:…`, `jdbc:sqlite:…`. De un URI solo se respetan `mode=ro` e `immutable`. Nunca crea un archivo.
- **LITE-2** Read-only: archivo abierto en solo lectura, modo defensivo, y un autorizador que niega todo salvo leer. Rechaza `ATTACH`, `VACUUM INTO`, `load_extension`, `PRAGMA` que modifican y la lectura de páginas crudas (`sqlite_dbpage`), que mostraría filas borradas. Si el modo defensivo no se puede confirmar, no hay acceso de agentes. Límites: 1 GiB de archivos temporales para un agente que lee, y nunca más de lo que deja libre 1 GiB del disco; patrones `LIKE` de hasta 500 bytes, 250 para un agente; valores de hasta 512 MiB, 16 MiB para un agente; y 1,5 GiB de memoria para lo que SQLite arma a la vez, 256 MiB para un agente. Un dump o un restore puede usar 4 GiB. Si esos límites de memoria no se pueden poner, tampoco hay acceso de agentes.
- **LITE-3** Convive con la app dueña del archivo: espera hasta 5 s si está ocupado, no deja lecturas abiertas y nunca reemplaza el archivo. Avisa si tiene varios nombres (hard links) o si el modo WAL no permite leerlo. Los agentes, los dumps y los restores no usan un archivo con varios nombres ni uno al que se llega por un link, porque puede ser otro archivo. El formulario guarda la ruta real aunque se elija un link.
- **LITE-4** Un archivo cifrado o dañado se explica como tal. Las bases ajenas se tratan como datos hostiles.
- **LITE-5** Los tests corren contra el SQLite real del sistema.

**D1 y Turso**
- **D1-1** Se pega: bloque de variables (`CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_DATABASE_ID`, `CLOUDFLARE_D1_TOKEN` o `CLOUDFLARE_API_TOKEN`), URL de la API, `wrangler.toml` o `wrangler.jsonc`. Una Global API Key se rechaza: da acceso a toda la cuenta.
- **D1-2** D1 no tiene transacciones de solo lectura ni cancelación. Una escritura interrumpida se informa como "no se sabe si se ejecutó" y nunca se reintenta. Si una lectura aprobada (una consulta, un dump o lo que la sesión pregunta al abrirse) informa filas escritas, se registra, se pausa el acceso de agentes y la app lo dice en una alerta, en el menú y en Settings > CLI mode, hasta que el usuario lo reactive.
- **D1-3** Los enteros mayores a 2^53 llegan redondeados por la API: donde la app escribe la consulta los pide como texto; en el resto los marca como aproximados.
- **D1-4** Muestra filas leídas, porque D1 cobra y limita por eso. No cuenta filas ni recorre tablas sin que se pida: hay un botón “Count rows”.
- **TUR-1** Se pega `libsql://…?authToken=…`, `https://…`, o el par `TURSO_DATABASE_URL` y `TURSO_AUTH_TOKEN`. Un token nunca viaja por `http`, salvo a la propia Mac.
- **TUR-2** En readonly, antes de ejecutar pregunta al servidor si la sentencia solo lee, y la corre dentro de una transacción que termina en `ROLLBACK`.

**BigQuery**
- **BQ-1** Acceso con clave de service account (se suelta el JSON), con el login de `gcloud` (Application Default Credentials) o suplantando una service account. El login de `gcloud` necesita el scope `bigquery.readonly`, que no viene por defecto: el formulario, los errores y el README dan el mismo comando. Se pega `bigquery://proyecto/dataset` o el formato JDBC. Las URLs que traiga un JSON se ignoran: solo se habla con hosts de Google.
- **BQ-2** Cada query pasa antes por un ensayo gratuito (`dryRun`). La ventana de aprobación muestra los datos que va a leer, el costo estimado a precio on-demand, el proyecto que paga y la región. Si no se puede saber, dice "cost unknown". En la ventana de una conexión, lo que puede leer más de 1 GiB, o cuyo costo nadie puede saber (una vista que llama a un modelo, o un ensayo que no se pudo hacer), pide confirmación con esos mismos datos; lo demás corre sin preguntar. El ensayo se repite justo antes de ejecutar: si lee más de un 10% o 256 MiB de más, cuesta más de un 10% o un centavo de más, o cambió el proyecto, la región o el tipo de sentencia, no se ejecuta (`terms_changed`). El registro de actividad guarda la estimación, lo leído y lo que se cobra, sin el proyecto que paga (D7). Si BigQuery no dice cuánto cobra, el registro dice "Unknown".
- **BQ-3** Tope de datos por query y por conexión, 1 GiB por defecto; BigQuery rechaza lo que lo supere. A un agente se le rechaza antes de preguntar al usuario, y en la ventana la consulta no corre. Subirlo exige biometría.
- **BQ-4** Read-only: solo sentencias que BigQuery clasifica como `SELECT`, con un token que no puede escribir, comprobado al conectar. Se rechazan `EXTERNAL_QUERY`, funciones remotas, las de IA (`AI.*`, `ML.*` que generan costo, y `VECTOR_SEARCH` salvo con una lista de números), las que usan Cloud KMS o Earth Engine, y el SQL legacy. Lo mismo dentro de una vista o de una función. Las sesiones de agentes y las de solo lectura también rechazan datos de otra región y nombres que la app no puede consultar.
- **BQ-5** Navegar tablas usa el listado gratuito; una vista necesita una query, y se avisa el costo antes. Pedirlo de nuevo es aceptarlo, y solo cuenta si se pidió después de mostrar el costo.
- **BQ-6** Las tablas se muestran sin edición en v1.

**Postgres y MySQL administrados**
- **PG-1** Certificado de cliente en PEM o PKCS#12, para todos los motores con TLS. La clave se guarda en el vault, no como ruta.
- **PG-2** `sslrootcert=system`, `sslnegotiation=direct`, `channel_binding`, `connect_timeout`, `hostaddr`, `options`, varios hosts con `target_session_attrs` y Unix sockets (los que crea Cloud SQL Auth Proxy).
- **PG-3** Las CA de Amazon RDS vienen con la app. Con `verify-full` valen junto a las del sistema; con `verify-ca`, solo ellas.
- **PG-4** Login con IAM en Aurora, RDS y Cloud SQL: pide el token al CLI de `aws` o `gcloud` en cada conexión, solo con TLS verificado. Los tokens no se guardan. AlloyDB con IAM usa otro tipo de token y no está soportado.
- **PG-5** Dumps: `pg_dump` no funciona sobre un pooler de transacciones; se detecta y se propone el host directo.

**MongoDB Atlas**
- **ATL-1** Acepta todo lo que da el botón Connect: `mongodb+srv://`, la lista de hosts, el comando `mongosh "…" --apiVersion 1 --username …`, el de `mongodump` y `mongorestore`, Compass, private endpoints, y el SQL Interface (`jdbc:mongodb…`).
- **ATL-2** `loadBalanced=true`, X.509 con el PEM único que descarga Atlas, etiquetas de `readPreference` en orden, y nueva resolución de SRV al reconectar.
- **ATL-3** Data Federation y Online Archive: se detectan y no se hacen conteos ni muestreos automáticos, porque se cobran. Contar se puede pedir a mano, como en D1.
- **ATL-4** Los límites de los clusters Free y Flex se explican en palabras.
- **ATL-5** OIDC y AWS IAM en MongoDB quedan fuera de v1 y se explica al pegarlos.

**Dumps de los servicios nuevos**

| Servicio | Formato |
|---|---|
| SQLite local | `.db` (copia compactada, por defecto) o `.sql` |
| D1, Turso | `.sql` |
| BigQuery | no hay en v1; los resultados y tablas se exportan a CSV o JSON |

- **DMP-14** Una copia de D1 no es de un solo instante si no entra en un pedido, y se avisa. Un `.db` puede conservar texto borrado si hay tablas de búsqueda (FTS), y también se avisa. Un `.sql` conserva el número de cada fila (`rowid`), porque un índice FTS u otra tabla puede buscarlas por él; una copia de solo datos no puede, y lo avisa. También avisa lo que un `.sql` no tiene: `user_version`, `application_id`, las estadísticas de `ANALYZE`, el contenido de los índices FTS que no guardan su texto y, si se eligieron tablas, el origen de un índice FTS que quedó afuera.
- **DMP-15** Restaurar un `.db` escribe a través de SQLite, nunca reemplaza el archivo, y antes comprueba su integridad. Ocupa el lugar de todo lo que había, así que en una base con datos hay que elegir reemplazar. Si se detiene antes del final, la base queda como estaba; después ya no se puede deshacer, y se informa como terminado. Un `.db` elegido o mandado por `makisql` que la app ya tiene abierto como base no se cierra hasta que esa sesión termine: cerrarlo soltaría sus locks (LITE-3).

## 3. Conexiones

- **CON-1** Pegar un connection string en cualquier lugar de la ventana de conexiones (⌘V) abre el formulario completo y listo para probar.
- **CON-2** Formatos aceptados:
  - URI: `postgres://`, `postgresql://`, `cockroachdb://`, `redshift://`, `mysql://`, `mysql2://`, `mariadb://`, `redis://`, `rediss://`, `valkey://`, `valkeys://`, `memcached://`, `memcache://`, `mongodb://`, `mongodb+srv://`.
  - JDBC: `jdbc:postgresql://`, `jdbc:mysql://`, `jdbc:mariadb://`.
  - libpq: `host=… port=… dbname=… user=… password=…`.
  - Con ruido alrededor: comillas, `DATABASE_URL=…`, `export X=…`, espacios y saltos de línea.
- **CON-3** Tolera passwords sin escapar (`@`, `#`, `/`, `:`, `%` suelto). Si la interpretación es ambigua, lo avisa.
- **CON-4** Traduce parámetros conocidos (`sslmode`, `ssl-mode`, `useSSL`, `tls`, `authSource`, `replicaSet`, número de DB de Redis). Los desconocidos se conservan y se muestran.
- **CON-5** Formulario editable: nombre, motor, host, puerto, usuario, password, base, TLS, SSH, entorno (`Local`, `Development`, `Staging`, `Production`), color, grupo, alias para el CLI, CLI mode y modo seguro.
- **CON-6** Botón Test con el error real del servidor y la versión detectada.
- **CON-7** Lista con buscador, grupos, duplicar, borrar y copiar como connection string (el password se copia solo si se pide de forma explícita). El menú contextual cambia también el CLI mode y el modo seguro. El orden dentro de cada grupo es el que el usuario le da arrastrando.
- **CON-8** `mongodb+srv` resuelve SRV y TXT con el resolver del sistema. Con varios hosts, encuentra el primario.
- **CON-9** Un password nunca aparece en logs, errores, historial, descripciones ni respuestas del CLI.

## 4. Ventana principal

Disposición: barra lateral a la izquierda, tabs y contenido al centro, inspector a la derecha y barra de estado abajo.

- **WIN-1** Una ventana por conexión. El entorno tiñe la barra: rojo en `Production`, con el texto del entorno (no solo color).
- **WIN-2** Toolbar: selector de base/esquema, estado de conexión, refrescar, nueva query, filtros, ejecutar/detener, guardar cambios con contador, inspector. A la izquierda, en lugar del título: nombre, entorno, permisos, `Dangerous` si corresponde (MODE-5) y estado de la conexión en una línea, y la dirección debajo.
- **WIN-3** Barra lateral con tres navegadores: **Objetos** (tablas, vistas, colecciones o claves), **Queries** guardadas e **Historial**. Con filtro.
- **WIN-4** Tabs reutilizables: un clic abre en un tab de vista previa y doble clic lo fija. ⌘T, ⌘W, ⌘1…9.
- **WIN-5** Open Quickly (⌘⇧O): búsqueda difusa de tablas, vistas, bases y queries guardadas. ⌘K cambia de base.
- **WIN-6** Inspector: la fila seleccionada como formulario vertical, con visor de JSON, texto largo y binario (hex).
- **WIN-7** Barra de estado: filas, tiempo, página, cambios pendientes, versión del servidor.
- **WIN-8** Atajos y menús nativos para todo; modo claro y oscuro; VoiceOver en controles; estados vacíos, de carga y de error en cada panel.
- **WIN-9** Al abrir una ventana, la barra lateral muestra enseguida el último esquema usado y sus objetos, mientras se carga la lista nueva. Es un cache por conexión, cifrado en disco (AES-GCM) con una clave guardada en el vault del Keychain. Si falta la clave o no abre un archivo, se borra todo el cache; si el Keychain no responde, no se usa ni se borra. No se usa si cambió el servidor, la base o el usuario, y se borra con la conexión. Solo guarda la base en la que empieza la conexión. Redis y Memcached no lo tienen.
- **WIN-10** La ventana pregunta al servidor qué puede hacer el usuario en la base en uso, y lo muestra entre el entorno y el estado: `Read-only`, `Read & write` o `Admin`. Lo dicen PostgreSQL, MySQL, MongoDB, SQLite, D1 y Turso; sin respuesta no hay badge. Solo dice `Read-only` si el servidor no le deja cambiar ni crear nada; ante la duda, no lo dice. Con un usuario de solo lectura, `Confirm writes` no se aplica, aunque la configuración no cambia, y a los agentes que entran con ese mismo usuario se les pasan `Update` y `Delete` a `Deny` (volver a subirlos exige Touch ID). En cada tabla se ofrece solo lo que el usuario puede hacer: agregar, cambiar (por columna en PostgreSQL y MySQL) y borrar filas. No reemplaza a D14: es para la interfaz, y no una garantía.

### Datos
- **DAT-1** Grilla `NSTableView`: scroll fluido con 100.000 filas, columnas redimensionables y reordenables, selección múltiple, `NULL` distinguible de texto vacío, números a la derecha.
- **DAT-2** Paginado, orden por columna y conteo total diferido (estimado si la tabla es grande).
- **DAT-3** Filtros por columna con operadores (`=`, `≠`, `<`, `>`, `contains`, `starts with`, `in`, `is null`, …) combinados con AND u OR, o un `WHERE` libre.
- **DAT-4** Edición en celda, alta, duplicado y borrado de filas. Los cambios quedan en espera; ⌘S muestra las sentencias exactas y las aplica en una transacción. Descartar vuelve al original.
- **DAT-5** Solo se edita con clave primaria o única no nula. Si una actualización no afecta exactamente una fila, se revierte todo.
- **DAT-6** Copiar como TSV, CSV, JSON, `INSERT` y Markdown. Exportar tabla o resultado a CSV, JSON y SQL.
- **DAT-7** Vista Estructura: columnas, índices, claves foráneas y DDL (solo lectura en v1).

### Editor
- **QRY-1** Editor con resaltado por motor, números de línea, autocompletado de palabras clave, tablas y columnas, buscar y reemplazar.
- **QRY-2** ⌘↩ ejecuta la sentencia bajo el cursor o la selección; ⌘⇧↩ ejecuta todo; ⌘. cancela.
- **QRY-3** Varias sentencias producen varios resultados, cada uno en su pestaña. Los errores señalan la posición cuando el motor la informa.
- **QRY-4** Historial de todo lo ejecutado, buscable. Queries guardadas por conexión.
- **QRY-5** Modo seguro por conexión para el uso manual: `Off`, `Confirm writes`, `Read-only`. Con cualquiera de ellos, `DROP`, `TRUNCATE` y `DELETE`/`UPDATE` sin `WHERE` piden confirmación. Al pasar una conexión a `Production`, `Off` cambia a `Confirm writes`; después se puede volver a `Off`. Una conexión nueva sigue al entorno hasta que el usuario elige.

### Clave-valor y documentos
- **KV-1** Redis: explorador con `SCAN` (nunca `KEYS`), árbol por separador `:`, tipo, TTL y tamaño. Visor por tipo: string, hash, list, set, zset, stream.
- **KV-2** Redis: editar strings y campos de hash, cambiar TTL, renombrar y borrar, siempre con confirmación.
- **KV-3** Memcached: buscar por clave, listar con `lru_crawler metadump` si el servidor lo permite, `stats`, editar y borrar.
- **KV-4** Consola de comandos para ambos, en el mismo editor.
- **DOC-1** MongoDB: colecciones, documentos en grilla y en JSON, filtro con sintaxis de find, índices.
- **DOC-2** Sintaxis tipo mongosh: `db.users.find({age: {$gt: 21}}).sort({_id: -1}).limit(10)`, `aggregate`, `countDocuments`, `distinct`, `insertOne/Many`, `updateOne/Many`, `replaceOne`, `deleteOne/Many`; con `ObjectId()`, `ISODate()`, `NumberLong()`, `NumberDecimal()`, `UUID()`, regex. También un comando crudo en JSON. No se evalúa JavaScript.
- **DOC-3** Editar un documento como JSON (Extended JSON relajado), sin perder tipos.

### Dumps y restores
- **DMP-1** Dump de la base entera o de las tablas, vistas o colecciones elegidas; con estructura y datos, solo estructura o solo datos. Desde el menú File, y desde el menú contextual de la barra lateral.
- **DMP-2** Formatos, siempre un único archivo y compatibles con las herramientas de cada motor:

  | Motor | Formato | Compatible con |
  |---|---|---|
  | PostgreSQL | `.dump` (custom, por defecto) o `.sql` | `pg_restore`, `psql` |
  | MySQL | `.sql`, con tablas, vistas, triggers, rutinas y eventos | `mysql`, `mysqldump` |
  | MongoDB | `.archive`, con índices y opciones | `mongorestore --archive`, `mongodump --archive` |
  | Redis | `.redisdump`, valor serializado y TTL de cada clave | solo esta app (`docs/redis-dump.md`) |
  | SQLite | `.db` o `.sql`; en D1 y Turso, solo `.sql` | cualquier SQLite; el `.sql`, `sqlite3` |
  | Memcached | no hay | el servidor no garantiza listar todas las claves |
  | BigQuery | no hay | sus tablas y resultados se exportan a CSV o JSON |

- **DMP-3** Un dump solo lee. Usa una sesión de solo lectura y una vista consistente de la base donde el motor la ofrece; donde no, lo dice. Alcanza con el permiso `Read`.
- **DMP-4** Un dump incompleto nunca pasa por completo: lo que quedó afuera (permisos, objetos sin soporte, motores sin snapshot) aparece como aviso en el resultado. Se escribe en un archivo parcial con permisos `0600` que recién al terminar toma su nombre; si falla o se cancela, se borra.
- **DMP-5** Postgres: la app busca `pg_dump` y `pg_restore` (Homebrew, MacPorts, Postgres.app y el instalador de EDB) y usa una versión igual o mayor que la del servidor. Un dump solo necesita `pg_dump`; restaurar un `.dump`, solo un `pg_restore` que sepa leerlo; restaurar un `.sql`, ninguna de las dos. Si falta la que hace falta, explica cómo instalarla. La herramienta se conecta a un Unix socket temporal de la app, que solo atiende al proceso que ella misma lanzó, y la app reenvía los bytes por su propia conexión ya autenticada: ni el password, ni el host, ni el túnel llegan a la línea de comandos, al entorno o a un archivo.
- **DMP-6** Un restore trabaja sobre una copia privada del archivo, tomada antes de pedir confirmación. Lo que se muestra es lo que se restaura, aunque el original cambie.
- **DMP-7** Antes de restaurar se muestra qué trae el archivo: formato, origen, objetos, si borra algo, y lo que no es habitual en un dump. Nombra lo que el archivo borra o vacía y no vuelve a crear, y las tablas que no crea pero reciben filas, que se suman a las que ya tienen. Lo que borra y vuelve a crear es normal: se resume sin aviso. También nombra las tablas que ya podían estar y que el archivo cambia, mueve o hace parte de otra; lo que reemplaza con `OR REPLACE`; el código del propio archivo que corre durante el restore (un trigger o una regla anterior a las filas de su tabla, o una función que cambia datos y que usa un default, un `CHECK`, un dominio, un índice o una vista materializada); y, en MongoDB, los índices que hacen que el servidor borre documentos por su fecha. Pide confirmación con el nombre de la base de destino; en `Production` hay que escribirlo. El modo seguro `Read-only` lo impide.
- **DMP-8** Opciones de restore: reemplazar lo existente, y no restaurar dueños ni permisos (activada por defecto). Reemplazar se ofrece solo si el archivo puede: no con los `.sql` de Postgres, que reemplazan solo lo que ellos mismos borran, ni con un `.dump` que solo tiene filas. Con MySQL y SQLite, una tabla que el archivo solo llena se vacía antes. A un agente que lo pide en vano se le rechaza sin preguntar al usuario.
- **DMP-9** Postgres restaura en una transacción: todo o nada. Si el archivo trae sentencias que no lo permiten, avisa antes. Un archivo SQLite también deshace todo, aunque se detenga, y no corre los triggers que ya estaban en las tablas que llena. En D1 y Turso esos triggers sí corren, y el resultado lo dice. D1 deshace un restore que falla, pero sigue con el archivo que ya recibió aunque el usuario lo detenga. Turso usa una transacción si el servidor la mantiene abierta; si no, guarda por partes. MySQL, MongoDB y Redis no pueden deshacer: si falla, el resultado dice hasta dónde llegó.
- **DMP-10** Los `.sql` los ejecuta la app, no `psql` ni `mysql`. Los comandos del cliente (`\!`, `\i`, `\copy`, `\connect`, `source`, `system`) se rechazan: un dump nunca ejecuta nada en la Mac. Se aceptan los que escribe `pg_dump` (`\restrict`, `\unrestrict`, `\.`) y `DELIMITER`. `LOAD DATA LOCAL` y `COPY … PROGRAM` también se rechazan. Un restore de MySQL no cambia otra base que la de destino. El archivo se revisa entero antes de la primera sentencia, y se rechaza si alguna cambia otra base, por cualquiera de sus nombres y para cualquier versión del servidor, o si la app no puede leer todo lo que cambia. Eso incluye `DROP DATABASE`, `SET STATEMENT … FOR …`, `BEGIN NOT ATOMIC` y los demás bloques fuera de una rutina, los tipos de objeto que no conoce, y un juego de caracteres del cliente dado como expresión o número. También las sentencias que no conoce o que corren un texto (`PREPARE`, `EXECUTE`), las funciones y secuencias de otra base, y las filas para una vista que crea el archivo, porque pueden terminar en otra base. Los usuarios y los ajustes del servidor no son de ninguna base: de eso solo avisa (DMP-7). Un `.dump` de Postgres se rechaza si trae un trigger o una regla antes de las filas, o si hace parte de otra una tabla que no crea: `pg_dump` nunca lo hace. En MongoDB, un restore que no reemplaza no agrega a una colección que ya existe un índice que borra documentos.
- **DMP-11** Avance con objeto actual, filas y bytes; se puede cancelar, y eso detiene también al servidor. Los que aprobó para un agente, el usuario los detiene desde CLI activity, y `makisql` recibe que lo hizo el usuario: un dump termina con código `3`; un restore, con `7`, porque una parte puede haber quedado. Archivos de varios GB no se cargan en memoria.
- **DMP-12** Al terminar: objetos, filas, tamaño, duración y avisos, con acceso al archivo en Finder. Queda en el historial.
- **DMP-13** Pedidos por agentes: la ventana de aprobación muestra la ruta real del archivo (según el kernel, no según el agente), tamaño, contenido y opciones. En un dump avisa que el agente va a poder leer todos esos datos. En un restore muestra también el hash y avisa que corre todo lo que hay en el archivo. La aprobación queda atada a ese hash.

## 5. Acceso de agentes

### CLI
- **CLI-1** Comandos:

  ```
  makisql connections                              lista conexiones habilitadas, con motor y servicio (sin hosts ni credenciales)
  makisql query <conexión> '<sentencia>'           ejecuta, previa aprobación
  makisql query <conexión> --file q.sql | -        sentencia desde archivo o stdin
  makisql schema <conexión> [objeto]               tablas, o columnas de un objeto; también pide aprobación
  makisql dump <conexión> --output <archivo>       copia la base o algunas tablas a un archivo, previa aprobación
  makisql restore <conexión> <archivo>             restaura un dump, previa aprobación; requiere Delete
  makisql skill                                    imprime la skill para agentes
  makisql skill install                            la instala en las carpetas de skills del usuario
  makisql status                                   estado de la app
  makisql guide                                    instrucciones breves para agentes
  makisql --version                                imprime "<nombre del CLI> <versión>", p. ej. `makisql-nightly 0.1.0`
  ```
- **CLI-2** Opciones: `--reason`, `--database`, `--limit` (1.000 por defecto), `--timeout`, `--no-transaction` (TX-2), `--format table|json|jsonl|csv`. Sin TTY el formato por defecto es `json`.
- **CLI-3** stdout solo lleva datos; el estado ("Waiting for approval in Maki…") va a stderr.
- **CLI-4** Códigos de salida: `0` ok, `1` error del motor, `2` uso, `3` rechazada, vencida, detenida por el usuario después de aprobarla (`stopped_by_user`), o aprobada con un costo o una garantía que dejaron de ser ciertos (`terms_changed`), `4` bloqueada por política, `5` app no disponible, `6` timeout, `7` no se sabe si se ejecutó, también si el usuario detuvo un restore o un cambio que el servidor no confirmó como cancelado.
- **CLI-5** Si la app está cerrada, la abre en segundo plano y espera hasta 10 s. Los dos tienen que ser de la misma versión del protocolo; si no, el error dice cuál actualizar.
- **CLI-6** Instalación desde Settings: symlink de `makisql` en una carpeta elegida, sin `sudo`.
- **CLI-7** Opciones de `dump`: `--table` (repetible), `--structure-only`, `--data-only`, `--format custom|sql|db`, `--force` para reemplazar un archivo. Opciones de `restore`: `--replace-existing`, `--keep-ownership`. Ambos aceptan `--database` y `--reason`. No tienen límite de tiempo salvo que se pida con `--timeout`, y el avance va a stderr.
- **CLI-8** Skill para agentes: una sola fuente, `skills/makisql/SKILL.md`, que viaja dentro del binario. `makisql skill install` y un botón en Settings > CLI mode la escriben en `~/.agents/skills/makisql` con un symlink en `~/.claude/skills/makisql`, o en la carpeta que se indique con `--dir`. Nunca pisa algo que no instaló, avisa si el archivo fue editado, y se actualiza al reinstalar. En nightly se llama `makisql-nightly`.
- **CLI-9** `--help` alcanza para que un agente sin la skill use el CLI. El general dice por dónde empezar, cuánto espera un pedido, cómo son los errores y qué hacer ante cada código de salida, y lleva al de cada comando, que tiene sus opciones, la forma de su salida y ejemplos que funcionan tal cual. No necesita la app, sale por stdout con código `0`, y cada error de uso dice qué `--help` leer.

### CLI mode
- **MODE-1** Cada conexión tiene un permiso para cada acción. `Deny` rechaza sin preguntar, `Ask` muestra la ventana de aprobación y `Allow` ejecuta sin preguntar. Con todo en `Deny`, los agentes no ven la conexión.
- **MODE-2** Es incremental: `Update` nunca tiene más permiso que `Read`, ni `Delete` más que `Update`. Bajar una acción baja las que siguen, y el formulario no deja elegir más.
- **MODE-3** `DBPolicy` decide qué acción necesita cada pedido. `Read` es lo que cumple RO-1 a RO-6, `schema` y `dump`. `Update` es solo lo que se sabe que no borra nada: `INSERT`, `UPDATE` con `WHERE`, crear una tabla, `SET` en Redis. `Delete` es todo lo demás: borrar, reemplazar filas (`REPLACE`), un `UPDATE` sin `WHERE`, un vencimiento, permisos y ajustes del servidor, un restore, y lo que puede borrar después o a escondidas, como un trigger, una función nueva, o un cambio que llama a una función que la app no conoce. Varias sentencias necesitan la mayor de todas.
- **MODE-4** Una lectura corre en una sesión de solo lectura (RO-3, RO-9), salvo que `Delete` tenga el mismo permiso que `Read`. Así, un `SELECT` que llama a una función que borra no aprovecha un permiso que la conexión no da para borrar.
- **MODE-5** Con `Update` o `Delete` en `Allow`, la conexión lleva el badge `Dangerous` en la lista, en su ventana y en la de aprobación, y el formulario lo avisa.
- **MODE-6** `Allow` solo saltea la ventana de aprobación. Siguen valiendo la pausa, el bloqueo de la app (LOCK-5), el límite de BigQuery (BQ-3), las transacciones y el registro. Salir de la app también pregunta por lo que corre así.
- **MODE-7** Las conexiones de versiones anteriores siguen igual: `Off` es todo en `Deny`; `Read-only`, `Read` en `Ask`; `Read & write`, todo en `Ask`. Una combinación que esas versiones no conocen sube la versión de la bóveda (SVC-4).
- **MODE-8** Los agentes nunca pueden cambiar lo que el usuario no puede. `Update` y `Delete` pasan solos a `Deny`, y no se pueden subir, si el modo seguro de la conexión es `Read-only`, si el archivo SQLite se abre solo para leer, o si el servidor dice que ese usuario solo puede leer (WIN-10). Esto último se sabe al probar la conexión en el formulario o al abrir su ventana, y no vale si los agentes tienen un login propio (D13). Volver a poder escribir no les devuelve el permiso.

**Qué no cubre.** Separar `Update` de `Delete` lo hace solo la app, leyendo el texto: ningún servidor lo confirma. Un `UPDATE` puede disparar un trigger que ya estaba en la base y que borra filas. Donde eso importe, hay que darles a los agentes un usuario sin permiso para borrar (D13).

### Ventana de aprobación
- **APR-1** Panel flotante, sobre todas las apps y espacios, con el Touch ID integrado en la propia ventana (`LAAuthenticationView`), al estilo de 1Password. El sensor está dentro del panel solo mientras la app está al frente; si no, macOS lo pide en su propio diálogo.
- **APR-0** Solo aparece si la acción del pedido está en `Ask` y no la cubre una aprobación anterior (APR-9).
- **APR-2** Muestra: quién pide (proceso y cadena de padres, por ejemplo `claude › zsh › Terminal`), con el logo del agente si se conoce y, en la esquina, el ícono de la app donde corre; si no se conoce, solo el ícono (el logo sale del nombre y, como él, no prueba nada), conexión, entorno, base, la acción que se aprueba (`Read-only`, `Read`, `Update` o `Delete`), quién garantiza el read-only (D14), **la sentencia completa con resaltado**, lo que lee y cuesta donde se cobra (BQ-2) y el motivo. El motivo se rotula como texto provisto por quien pide.
- **APR-3** La sentencia mostrada es exactamente la que se ejecuta. Los caracteres invisibles, bidireccionales y de control se muestran escapados y con aviso. Si no entra en pantalla, se indica cuántas líneas y caracteres tiene y cuántas filas faltan, y se puede recorrer.
- **APR-4** Avisos: escribe datos, destructiva, sin `WHERE`, varias sentencias, función desconocida. Lo que ya dice una etiqueta (producción, sin transacción) o el título del cuadro (`Writes data`) no se repite como aviso: uno que aparece siempre deja de leerse.
- **APR-5** Confirmar exige biometría. Si no hay biometría disponible (sin sensor, tapa cerrada, bloqueada), usa el password de macOS; esa alternativa se puede desactivar. Ningún clic ni tecla aprueba por sí solo.
- **APR-6** Esc, ⌘W o Deny rechazan el pedido en pantalla. Vence a los 120 s (configurable), con la cuenta atrás en la esquina superior derecha. Si el CLI se corta, el pedido se cancela y la ventana se cierra. Bloquear la app también los rechaza (LOCK-6).
- **APR-7** Los pedidos se muestran de a uno, en orden. `Deny` rechaza solo el que se ve, y su ayuda dice cuántos esperan. Para rechazarlos todos está la pausa (SEC-5). El sensor se activa tras una pausa breve, para que un dedo apoyado no apruebe el siguiente; la pausa es de 2 s si el pedido toma el lugar de otro que se cerró sin respuesta. Máximo 20 en cola.
- **APR-8** Salvo APR-9, la aprobación es de un solo uso. Siempre queda atada al hash de sentencia, conexión, destino, base y modo, y en SQLite también al archivo que estaba en esa ruta al recibir el pedido. Si algo cambió mientras esperaba, se rechaza.
- **APR-9** Al aprobar un pedido, un menú deja elegir por cuánto tiempo: `Once`, `For 15 Minutes`, `For 30 Minutes`, `For 1 Hour`, `For 2 Hours` o `Until Quit`. La conexión dice cuál aparece elegida (`Once` si no se cambia), y elegir no aprueba nada. Qué permite cada opción, y a quién, está en la ayuda del menú.
  - **Para quién.** El proceso más cercano que pide y que no es un shell ni algo que solo corre otro comando (`timeout`, `nice`): el agente. Si el usuario escribió el comando, el shell de esa pestaña. Se reconoce por su número, la hora en que empezó y su ejecutable, nunca por el nombre. Así, el agente y el usuario tienen cada uno el suyo aunque compartan la pestaña. Si no hay un proceso que dure más que el pedido, solo se ofrece `Once`.
  - **Qué cubre.** Esa base de esa conexión, hasta el nivel elegido (APR-10), con las reglas de `Allow` (MODE-4, MODE-6): una lectura que nadie lee antes corre en una sesión de solo lectura, salvo que también esté aprobado borrar. Si la app no puede escribirla de nuevo (RO-9), se pregunta. También cubre los pedidos que ya esperaban. No cubre dumps, restores ni BigQuery, donde cada consulta tiene un precio (BQ-2).
  - **Cuándo termina.** Al cumplirse el tiempo, contado desde la aprobación y no desde el último uso; al cerrarse ese proceso; al cambiar la conexión o su CLI mode; al pausar el CLI mode; al salir de la app, porque vive solo en memoria; o a mano, en Settings > CLI mode. Bloquear la app no lo termina: con la app bloqueada nada corre sin desbloquearla antes (LOCK-5).
  - **Qué no hay.** `Forever`, `Until Logout` y `Until Restart`: el proceso termina antes, y tendrían que valer para todo un programa. Para no preguntar nunca está `Allow`.
  - **Qué no cubre.** Un agente que escribe en la terminal del usuario (`tmux send-keys`) usa lo que el usuario aprobó para esa terminal.
- **APR-10** Un control de tres segmentos unidos, `Read`, `Update` y `Delete`, muestra qué nivel se aprueba. Aprobar `Delete` cubre `Update` y `Read`; aprobar `Update` cubre `Read`; aprobar `Read` solo cubre `Read`.
  - Empieza en la acción que necesita el pedido. Se puede subir a una mayor si la conexión la tiene en `Ask`, y nunca bajar de lo que el pedido necesita.
  - Está en el margen izquierdo, con el menú de APR-9 al lado, y `Deny` en el derecho, los tres sobre la línea que separa lo que se pide, con un fondo propio, del Touch ID. Un solo resaltado va de `Read` al nivel elegido, y cubre también lo que ya está en `Allow`. El texto es azul, o rojo si el nivel es `Delete`. `Deny` va apagado y tachado, y no se puede elegir.
  - `Once` es solo para el pedido en pantalla. Por eso, subir el nivel pasa a `For 15 Minutes`, y volver a `Once` baja el nivel al del pedido.
  - Dos aprobaciones conviven si la menor dura más: al vencer la de borrar, la de leer sigue.

### Read-only
- **RO-1** SQL: una sola sentencia. Se permiten `SELECT`, `WITH … SELECT`, `VALUES`, `SHOW`, `DESCRIBE` y `EXPLAIN` de algo permitido. Las últimas tres no modifican datos y sirven para explorar.
- **RO-2** Se rechaza: DML dentro de un CTE, `SELECT … INTO`, `INTO OUTFILE/DUMPFILE`, `FOR UPDATE/SHARE`, comentarios ejecutables de MySQL (`/*! */`, `/*M! */`), y funciones con efectos (`pg_terminate_backend`, `dblink*`, `lo_*` de escritura, `pg_read_file`, `set_config`, `nextval`, `LOAD_FILE`, `GET_LOCK`, …). Las funciones son una lista de prohibidas, una por motor, en `DBPolicy/Dialects`: una desconocida se permite con aviso, dentro de la transacción de solo lectura.
- **RO-3** Motor: Postgres ejecuta con protocolo extendido (una sentencia por mensaje) dentro de `BEGIN READ ONLY` y termina con `ROLLBACK`. MySQL usa `START TRANSACTION READ ONLY`, sin `CLIENT_MULTI_STATEMENTS`. Si el servidor no acepta la transacción de solo lectura, no se ejecuta.
- **RO-4** La sesión fija `standard_conforming_strings=on` y un `sql_mode` conocido, para que el servidor lea la sentencia igual que el clasificador.
- **RO-5** Redis y Memcached: lista de comandos permitidos. Fuera `EVAL`, `CONFIG`, `GETEX`, `GETDEL`, `SORT … STORE`, `gat` y todo lo desconocido.
- **RO-6** MongoDB: `find`, `aggregate`, `count`, `distinct`, `listCollections`, `listIndexes`, `explain`. Se rechazan `$out`, `$merge`, `$where`, `$function` y `$accumulator` en cualquier nivel.
- **RO-7** Lo que se ejecuta sale del mismo árbol que se clasificó, no de volver a interpretar el texto (Redis, Memcached, MongoDB).
- **RO-8** Cada pedido de agente usa una sesión nueva y descartable.
- **RO-9** En una sesión de solo lectura (MODE-4), el servidor nunca recibe el SQL que escribió el agente: recibe el que la app vuelve a escribir. Después de RO-1 y RO-2, `sqlparser` (D16) lee la consulta y la escribe de nuevo desde su árbol, sin comentarios ni hints. Se rechaza si no la entiende, si alguna parte escribe, bloquea filas o tiene `INTO`, si al releer lo escrito no da el mismo árbol, o si el lector de la app ve que falta o sobra una palabra, un nombre, un texto, un número o un símbolo. Lo escrito pasa otra vez por RO-1 y RO-2, y es lo que se muestra, se aprueba y se ejecuta. Las reglas están en `Rust/maki-sql/src/rewrite.rs` y `DBPolicy/ReadRewriter.swift`. `SHOW`, `DESCRIBE` y `PRAGMA` no son consultas y la librería pierde partes: van sin comentarios y sin pasar por ella.
- **RO-10** Los comentarios de esa consulta se muestran aparte en la ventana, rotulados como texto de quien pide, y quedan en el registro. Límite de 256 KB por consulta.

### Transacciones
- **TX-1** Salvo en una sesión de solo lectura, que tiene la suya y la deshace, todo lo que manda el agente en una consulta corre en una sola transacción, que abre y cierra la app: se guarda todo o nada. Vale para PostgreSQL, MySQL, SQLite, D1 (un solo pedido) y Turso. Antes de preguntar se rechaza lo que no puede ir adentro o la termina (`COMMIT`, `VACUUM`, casi todo el DDL en MySQL), en `DBPolicy/TransactionPolicy.swift`. Después de cada sentencia el driver comprueba que la transacción siga abierta; si no, se detiene y responde que no se sabe qué se guardó.
- **TX-2** `makisql query --no-transaction` la evita: cada sentencia se guarda al terminar. Con `Update` en `Deny` falla siempre, sin preguntar y sin mirar la sentencia (código 4).
- **TX-3** La ventana de aprobación lo muestra siempre: verde (`In a transaction`) o rojo (`No transaction`). También es rojo lo que escribe en un servicio sin transacciones (BigQuery, MongoDB, Redis, Memcached); lo que solo lee ahí no muestra nada. La aprobación queda atada a eso, y el registro de actividad lo guarda.

### Límites y registro
- **SEC-1** Socket en `~/Library/Application Support/dev.frami.maki/agent.sock`, carpeta `0700`, socket `0600`, y se verifica que el UID del otro extremo sea el propio.
- **SEC-2** Subir cualquier permiso del CLI mode de una conexión, que su ventana de aprobación sugiera más tiempo (APR-9), o relajar la política de aprobación, exige biometría.
- **SEC-3** Registro de actividad: cada pedido con fecha, proceso, conexión, base, sentencia, motivo, decisión, duración, filas y, donde se cobra, lo leído. Lo que corrió sin preguntar se registra igual, y el registro dice si fue por el CLI mode o por una aprobación anterior. Nunca los datos devueltos. Guarda 10.000 entradas por cada resultado de los pedidos que el usuario respondió, y 1.000 de los demás. Lo aprobado se anota antes de ejecutarse y otra vez al terminar: si la app se cierra en el medio, queda registrado con el aviso de que pudo haberse ejecutado. Salir con una sentencia aprobada en curso pregunta antes.
- **SEC-4** Tamaño máximo de mensaje 4 MB; respuestas recortadas por filas y por bytes, con aviso explícito.
- **SEC-5** Interruptor general "Pause CLI mode" en el menú de la app.

**Qué no cubre.** Read-only reduce el riesgo pero no reemplaza permisos del servidor: una función propia con efectos fuera de la transacción puede pasar. Para producción conviene además un usuario de solo lectura. Tampoco protege de un proceso con control total de la sesión del usuario, y lo que devuelve una query aprobada queda en manos del agente.

### Bloqueo de la app
Estos puntos son parte del trabajo de cada módulo que nombran, aunque la tarea del agente no los liste.

- **LOCK-1** Opción "Lock with Touch ID" en Settings > General, apagada por defecto. Encenderla exige una autenticación exitosa, para no quedar afuera; apagarla también. Se guarda en el vault, no en `UserDefaults`.
- **LOCK-2** Con la opción encendida, la app se bloquea: al abrirse, al suspenderse la Mac (`NSWorkspace.willSleepNotification`) y a mano con "Lock now" (⌃⌘L). El bloqueo se aplica **antes** de que la Mac se suspenda, para que nada se vea al despertar. Si ese aviso se perdió, `didWakeNotification` bloquea igual.
- **LOCK-3** Bloqueada, se ocultan todas las ventanas, hojas y paneles, y queda una sola ventana de bloqueo con el nombre de la app y el botón Unlock. No se ve ningún dato ni nombre de conexión, tampoco en títulos, menús ni el menú del Dock. Todos los comandos quedan desactivados salvo Unlock y Quit.
- **LOCK-4** Desbloquear usa las mismas reglas que APR-5 (biometría, y password de macOS solo si no hay biometría y está permitido), siempre con un `LAContext` nuevo. El Touch ID se pide cuando el usuario trae la app al frente, no apenas despierta la Mac.
- **LOCK-5** Los agentes también quedan bloqueados. Un pedido con la app bloqueada muestra primero la ventana de desbloqueo, que solo nombra al proceso, y después la aprobación normal: desbloquear nunca aprueba una query. Vale para todo menos `makisql status`, que informa `locked` sin mostrar nada. Rechazar o dejar vencer termina con código `3` y error `app_locked`.
- **LOCK-6** Al bloquear, los pedidos que esperan aprobación se rechazan con `appLocked` y sus ventanas se cierran. El broker vuelve a mirar el estado justo antes de ejecutar. Una query ya aprobada y en curso termina.
- **LOCK-7** Bloquear no pierde trabajo: tabs, borradores, cambios en espera y ventanas vuelven como estaban. Las conexiones que se cayeron por la suspensión se reabren al usarlas (ENG-4). Salir con cambios pendientes pide desbloquear antes.
- **LOCK-8** El estado vive en un solo lugar (`AppLock`, en `DBApprovalUI`), con una máquina de estados pura y testeada. Ante un error de autenticación o un estado desconocido, queda bloqueada.

**Qué no cubre.** Es un control de acceso, no cifrado: los datos siguen en la memoria del proceso y el ítem del Keychain sigue protegido por macOS, no por la huella.

## 6. Settings
- **SET-1** General: apariencia, filas por página, confirmaciones, bloqueo de la app (LOCK-1), chequeo automático de actualizaciones (UPD-1, solo en `prod`). La sección de bloqueo llega como una vista inyectada, igual que la pestaña CLI mode.
- **SET-2** Editor: fuente, tamaño, ancho de tab.
- **SET-3** CLI mode: pausa general, vencimiento, password como alternativa, límite de filas, lo aprobado por un rato y cómo terminarlo (APR-9), instalar CLI, ver actividad.

## 7. Arquitectura

```
makisql ──unix socket──▶ DBAgent (broker) ──▶ DBPolicy ──▶ ventana + Touch ID ──▶ DBDrivers ──▶ servidor
                                                                                      ▲
                     DBWorkspaceUI (uso manual) ──────────────────────────────────────┘
```

| Módulo | Responsabilidad | Depende de |
|---|---|---|
| `DBCore` | Modelos, contratos, parser de connection strings, generación de SQL, exportadores | – |
| `DBLanguage` | Lexer SQL, separador de sentencias, parsers de Redis, Memcached y mongosh | `DBCore` |
| `CMakiSQL` | La cabecera en C de `Rust/maki-sql` (RO-9), que compila `scripts/rust.sh` | — |
| `DBPolicy` | Clasificación y reglas read-only | `DBCore`, `DBLanguage`, `CMakiSQL` |
| `DBNet` | TCP, TLS, STARTTLS, SCRAM, SRV, túnel SSH, HTTPS | `DBCore` |
| `DBPostgres`, `DBMySQL`, `DBRedis`, `DBMemcached`, `DBMongo` | Un driver cada uno | `DBCore`, `DBLanguage`, `DBNet` |
| `CSQLiteShim` | En C: lo que Swift no puede llamar de `libsqlite3` (`sqlite3_db_config`) | – |
| `DBSQLite` | Archivos SQLite, y el catálogo que comparten los tres transportes | `DBCore`, `DBLanguage`, `CSQLiteShim` |
| `DBRemoteSQLite` | Cloudflare D1 y Turso | `DBCore`, `DBLanguage`, `DBNet`, `DBSQLite` |
| `DBBigQuery` | BigQuery | `DBCore`, `DBLanguage`, `DBNet` |
| `DBDrivers` | Elige driver, abre túneles, resuelve SRV | drivers |
| `DBDump` | Dumps y restores: formatos, inspección, copia privada, búsqueda de `pg_dump` | `DBCore`, `DBLanguage`, `DBNet`, drivers, `DBDrivers` |
| `DBStore` | Keychain, historial y queries guardadas (SQLite del sistema) | `DBCore` |
| `DBAgent` | Protocolo IPC, broker, aprobaciones, identidad del proceso | `DBCore`, `DBPolicy` |
| `DBUpdate` | Actualizaciones: elige el release, lo descarga, comprueba su firma y reemplaza la app | `DBCore` |
| `DBDesign` | Tokens visuales, grilla, editor, visores | `DBCore`, `DBLanguage` |
| `DBConnectionsUI`, `DBWorkspaceUI`, `DBApprovalUI` | Pantallas; `DBApprovalUI` incluye además `AppLock` y la ventana de bloqueo | `DBDesign`, `DBStore`, `DBAgent`, `DBPolicy` |
| `DBDemo` | Sesiones en memoria para tests y capturas | `DBCore`, `DBLanguage` |
| `DBApp` | La app: ciclo de vida, menús, ventanas, y lo que une a los demás módulos | todo menos `DBDemo` |
| `Maki`, `makisql`, `uisnap` | Punto de entrada de la app, CLI y generador de capturas | `DBApp`; `DBAgent`; las pantallas y `DBDemo` |

### 7.1 Builds y Keychain

Esta sección tiene prioridad sobre cualquier otra instrucción de empaquetado o firma.

- **BLD-1** Dos canales, elegidos al compilar (`NIGHTLY`), que conviven instalados y abiertos a la vez:

  | | `prod` | `nightly` |
  |---|---|---|
  | App | `Maki` | `Maki Nightly` |
  | Bundle | `dev.frami.maki` | `dev.frami.maki.nightly` |
  | CLI | `makisql` | `makisql-nightly` |
  | Keychain, historial, settings y socket | propios | propios |
  | Ícono | `Resources/AppIcon-prod.icns` | `Resources/AppIcon-nightly.icns`, distinguible de un vistazo |

- **BLD-2** `scripts/build-app.sh prod` y `scripts/build-app.sh nightly` compilan en release, arman el bundle y lo firman. El resultado queda en `dist/<canal>/`. El `Makefile` los envuelve: `make build`, `make open` y `make restart`, con nightly por defecto. La app corre desde `~/Applications`, para que un build no cambie los archivos de una app abierta, y `restart` la cierra como ⌘Q, nunca a la fuerza. La ventana About muestra canal, versión, número de build y commit.
- **BLD-3** Firma con `Developer ID Application` o `Apple Development` (alcanza con una cuenta gratuita). Si hay de los dos, `prod` usa el primero y `nightly` el segundo, para que un build de todos los días no use la clave de lo que se publica. El requisito de firma se fija por bundle y equipo, no por certificado: renovarlo o cambiar de tipo no vuelve a disparar el pedido. El script usa siempre el equipo que firmó la app instalada; si no hay ninguna y hay certificados de varios equipos, se detiene y los lista.
- **BLD-4** Sin certificado, el build se corta y explica cómo crear uno. `--adhoc` lo permite de forma explícita, con aviso de que macOS va a pedir el password tras cada build.
- **BLD-5** El vault se lee del Keychain una sola vez por ejecución. Listar, editar, conectar y atender agentes usan la copia en memoria; solo guardar cambios vuelve a escribir. Por eso hay un único `ConnectionVault` por proceso y una sola instancia de la app por canal, garantizada con un lock propio además de LaunchServices. El CLI nunca toca el Keychain.
- **BLD-6** Nada de esto reemplaza la aprobación con Touch ID de cada query de un agente (D2): son controles distintos.
- **BLD-7** Al publicar un release en GitHub, `.github/workflows/release.yml` compila `prod` con `make build`, lo firma con `Developer ID Application`, lo notariza y agrega `maki-<versión>-arm64.dmg` a ese release, con un acceso a Applications. La app y el `.dmg` llevan cada uno su ticket de Apple. Los secrets están en el environment `release`, que solo acepta tags `v*` y pide la aprobación de un revisor. Antes de agregar el `.dmg`, emite una attestation de provenance que lo liga al commit y al workflow; sin ella no lo agrega. Se detiene si el tag no es `v` más `AppIdentity.version`, o si Apple no lo notariza: nunca agrega una app que macOS vaya a bloquear.

### 7.2 Actualizaciones

La app guarda credenciales, así que instalar algo que no corresponde es la peor falla posible. Ante la duda no se instala, y la app que estaba queda como estaba.

- **UPD-1** Busca una versión nueva al abrirse y después una vez por día, y también con "Check for Updates…", debajo de About. Una opción de Settings > General apaga el chequeo automático. Si falla, vuelve a probar en una hora.
- **UPD-2** Lee los releases de `2fd/maki` en la API pública de GitHub y ofrece la versión más alta que supere a la que corre. Compara números, no texto. Saltea borradores, pre-releases, tags que no sean `v<versión>` y releases sin su `maki-<versión>-arm64.dmg`. De la respuesta solo se usan el número de versión, el tamaño y el digest: las direcciones las arma la app, y las notas del release no se muestran.
- **UPD-3** Lo anuncia sin abrir ventanas ni tomar el foco: una franja al pie de la ventana de conexiones, que se puede cerrar, y el ítem del menú, que pasa a nombrar la versión. Los dos llevan a la ventana de actualización, con un link a la página del release. Un chequeo automático que falla no dice nada; uno manual dice qué pasó.
- **UPD-4** Nada se descarga ni se instala hasta que el usuario elige "Install and Relaunch". Descarga, comprueba y recién entonces sale por el mismo camino que ⌘Q. Si el usuario cancela la salida, no se reemplaza nada y la descarga se borra. Con la app bloqueada, espera a que se desbloquee antes de salir (LOCK-3).
- **UPD-5** Lo que se instala tiene que estar firmado con `Developer ID Application` por el mismo equipo que firmó la app que corre, leído de su propia firma, y notarizado por Apple. Se comprueba con Security.framework, en modo estricto y con el código de adentro: primero el `.dmg`, antes de montarlo, y después la app, con su bundle identifier, sobre la copia privada que se va a instalar y no sobre el volumen. El tamaño y el `digest` solo sirven para detectar una descarga dañada. Un `digest` que la app no entiende también la detiene.
- **UPD-6** La versión del `Info.plist` tiene que ser la del tag y superar a la que corre, para que un release viejo y bien firmado no sirva para volver atrás. Tampoco se instala una app que necesita un macOS posterior, o a la que le falta `makisql`.
- **UPD-7** Reemplaza la app otro proceso, que es el mismo ejecutable con otros argumentos. Espera el lock de instancia única (BLD-5), que prueba que la app terminó, y lo retiene para que nadie la abra en el medio. Vuelve a comprobar todo, intercambia los dos bundles en un solo paso (`renamex_np`), comprueba el que quedó y lo abre. Si algo falla, vuelve la app anterior, que se abre y dice por qué. La anterior se borra recién cuando se abrió la nueva. El link de `makisql` sigue sirviendo, porque la ruta no cambia. Si la app corre desde el `.dmg` o desde una copia temporal de macOS, no tiene equipo (ad-hoc), o no se puede escribir en su carpeta, nunca pide permisos de administrador: explica el motivo y lleva a la página del release.
- **UPD-8** Solo HTTPS y solo hacia GitHub, también después de cada redirección, con un tope para cada respuesta. No manda nada sobre el usuario: ni versión, ni idioma, ni cookies. GitHub ve la dirección IP, como en cualquier pedido. El `.dmg` se desmonta y los temporales se borran siempre, también después de un error; lo que haya dejado un corte se borra al abrir la app.
- **UPD-9** Solo existe en `prod`. Nightly no tiene releases: no chequea, y no tiene el ítem ni la opción.

**Qué no cubre.** Quien tenga la clave de Developer ID del equipo puede publicar una actualización válida. La app no comprueba la attestation de provenance (BLD-7), que se verifica a mano con `gh`.

## 8. Verificación
- Tests unitarios por módulo con Swift Testing.
- Drivers: vectores oficiales (RFC 7677, RFC 5802, ejemplos de protocolo), con sus licencias en `THIRD_PARTY_NOTICES.md`, y servidores falsos en proceso.
- Drivers contra servidores reales: tests que se activan con `MAKISQL_TEST_POSTGRES_URL`, `MAKISQL_TEST_MYSQL_URL`, `MAKISQL_TEST_REDIS_URL`, `MAKISQL_TEST_MEMCACHED_URL`, `MAKISQL_TEST_MONGODB_URL`, `MAKISQL_TEST_D1_URL`, `MAKISQL_TEST_TURSO_URL` y `MAKISQL_TEST_BIGQUERY_URL`. SQLite usa siempre el del sistema.
- Read-only: corpus de ataques, cada uno con su rechazo esperado.
- Actualizaciones: apps de muestra con firma ad-hoc, en una carpeta temporal. Lo que un sandbox no permite se activa con variables: `MAKISQL_TEST_DISK_IMAGE=1` monta una imagen real, `MAKISQL_TEST_NOTARIZED=<archivo>|<identifier>|<equipo>` comprueba algo notarizado por Apple, y `MAKISQL_TEST_GITHUB=<url>` baja un archivo de un release.
- UI: `uisnap` genera un PNG de cada pantalla principal, en claro y oscuro. Las hojas y los demás estados los dibujan los tests de `DBApp`, `DBWorkspaceUI`, `DBApprovalUI`, `DBConnectionsUI` y `DBDesign`, en `$DEV_OUT/snapshots`.

## 9. Fuera de v1
SQL Server y otros motores; archivos SQLite cifrados; edición de estructura; ER; importación; sincronización; servidor MCP; asistente de IA; permisos temporales por sesión; SASL de Memcached; Redis Cluster y Sentinel; AWS IAM y OIDC en MongoDB; Kerberos; Aurora DSQL; edición, scripts y dumps en BigQuery; SSH hacia servicios HTTP.
