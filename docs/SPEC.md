# Maki: spec

Cliente de bases de datos nativo para macOS, con un CLI (`dbq`) para que los agentes consulten las mismas conexiones. Cada query de un agente se muestra y se confirma con Touch ID antes de ejecutarse.

Este documento es la guía de construcción. Cada feature tiene un ID; el código, los tests y las revisiones se refieren a esos IDs.

- **Nombre de trabajo:** app `Maki`, bundle `dev.frami.maki`, CLI `dbq`. Se cambian en `AppIdentity` y `scripts/build-app.sh`. En nightly los tres llevan sufijo (ver 7.1): el código y los textos usan siempre `AppIdentity`, nunca el nombre escrito a mano.
- **Plataforma:** macOS 26+, Swift 6 (concurrencia estricta), SwiftUI con AppKit donde hace falta (grilla y editor).
- **Dependencias de terceros:** ninguna.
- **Inspiración:** la disposición y los flujos de TablePro. TablePro es AGPL-3.0: no se lee ni se copia su código, ni se usan su nombre ni sus íconos.

## 1. Decisiones

| # | Decisión | Motivo |
|---|---|---|
| D1 | La app es la única que conoce credenciales y abre conexiones. `dbq` solo habla con la app por un Unix socket. | Un agente nunca ve un password ni puede saltearse la aprobación. |
| D2 | Una aprobación por ejecución. No hay "permitir por 10 minutos" en v1. | Es lo pedido: ver cada query y confirmarla. |
| D3 | El acceso de agentes se configura por conexión: `Off`, `Read-only`, `Read & write`. Las nuevas nacen en `Read-only`. | Default seguro y sin fricción. |
| D4 | En `Read-only`, una sentencia no permitida se rechaza **sin** mostrar la ventana. Con cualquier acceso, tampoco la muestra un comando que el parser de la app no puede leer: vuelve como error de sintaxis, con su posición. | Evita aprobar algo por cansancio. |
| D5 | Read-only se aplica dos veces: clasificador propio y restricción del motor (transacción `READ ONLY`). Ante la duda, se rechaza. | Ninguna de las dos capas alcanza sola. |
| D6 | Protocolos de red propios sobre Network.framework. | Superficie de supply chain nula en el proceso que custodia credenciales, y resultados en formato texto, que muestran cualquier tipo. |
| D7 | Los connection strings (host, usuario, password y todo lo demás) se guardan en un único ítem del Keychain. En disco no queda ningún dato de conexión: el registro de actividad guarda los errores con el servidor y el usuario reemplazados por marcas. | Si la config fuese un JSON en disco, un agente podría editarla y darse permisos, o redirigir el host para robar el password. |
| D8 | El Keychain no pide el password de macOS en el uso normal: la app lee el ítem una vez por ejecución, lo mantiene en memoria y va firmada con un certificado de Apple. | macOS reconoce a la app por su firma. Con una firma ad-hoc, cada build es una app nueva y vuelve a preguntar. |
| D9 | Hay dos canales, `prod` y `nightly`, que son apps separadas. | Se puede probar una nightly sin arriesgar las conexiones ni la app de todos los días. |
| D10 | Los dumps de Postgres los hacen `pg_dump` y `pg_restore` del usuario; los de MySQL, MongoDB y Redis, la app. | El esquema de Postgres no se puede reconstruir entero desde el catálogo sin riesgo de un backup incompleto. En los otros motores el servidor entrega su propia definición. |
| D11 | El archivo de un dump pedido por un agente lo abre `dbq`, que le pasa el descriptor a la app. La app nunca abre una ruta que le dio un agente. | Si la abriese la app, un agente en un sandbox podría hacerle pisar o leer cualquier archivo del usuario. |

## 2. Motores

| Motor | Compatibles | Protocolo | Autenticación |
|---|---|---|---|
| PostgreSQL | CockroachDB, Neon, Supabase, Timescale, Yugabyte, Redshift, PgBouncer | Wire v3 | SCRAM-SHA-256, MD5, cleartext (solo con TLS) |
| MySQL | MariaDB, TiDB, PlanetScale/Vitess, Aurora | Protocolo de texto 4.1+ | `caching_sha2_password`, `mysql_native_password` |
| Redis | Valkey, KeyDB, Dragonfly, Upstash, ElastiCache | RESP2/RESP3 | `AUTH` con y sin usuario ACL |
| Memcached | ElastiCache, Memorystore | Texto | ninguna (SASL fuera de v1) |
| MongoDB | Atlas, DocumentDB, FerretDB | `OP_MSG` + BSON | SCRAM-SHA-256, SCRAM-SHA-1 |

- **ENG-1** TLS con modos `disable`, `prefer`, `require`, `verify-ca`, `verify-full`; CA propia opcional. Postgres y MySQL negocian STARTTLS.
- **ENG-2** Túnel SSH con `/usr/bin/ssh` del sistema (usa `~/.ssh/config`, agente y claves). Sin password de SSH en v1. TLS valida contra el host original, no contra `127.0.0.1`.
- **ENG-3** Timeout de conexión y de query, y cancelación real en el servidor (`CancelRequest`, `KILL QUERY`, `killOp`; en Redis y Memcached se cierra la conexión). Cerrar una ventana o salir también cancela, y espera hasta 5 s a que el servidor confirme que paró.
- **ENG-4** Reconexión automática de sesiones interactivas caídas. Nunca se reintenta una sentencia que pudo haberse ejecutado, ni corre en otra base que la que muestra su tab: si la base ya no existe, falla hasta que el usuario elija otra.
- **ENG-5** Límite de filas en streaming: al llegar al límite se corta la lectura y se marca el resultado como truncado.

## 3. Conexiones

- **CON-1** Pegar un connection string en cualquier lugar de la ventana de conexiones (⌘V) abre el formulario completo y listo para probar.
- **CON-2** Formatos aceptados:
  - URI: `postgres://`, `postgresql://`, `cockroachdb://`, `redshift://`, `mysql://`, `mysql2://`, `mariadb://`, `redis://`, `rediss://`, `valkey://`, `valkeys://`, `memcached://`, `memcache://`, `mongodb://`, `mongodb+srv://`.
  - JDBC: `jdbc:postgresql://`, `jdbc:mysql://`, `jdbc:mariadb://`.
  - libpq: `host=… port=… dbname=… user=… password=…`.
  - Con ruido alrededor: comillas, `DATABASE_URL=…`, `export X=…`, espacios y saltos de línea.
- **CON-3** Tolera passwords sin escapar (`@`, `#`, `/`, `:`, `%` suelto). Si la interpretación es ambigua, lo avisa.
- **CON-4** Traduce parámetros conocidos (`sslmode`, `ssl-mode`, `useSSL`, `tls`, `authSource`, `replicaSet`, número de DB de Redis). Los desconocidos se conservan y se muestran.
- **CON-5** Formulario editable: nombre, motor, host, puerto, usuario, password, base, TLS, SSH, entorno (`Local`, `Development`, `Staging`, `Production`), color, grupo, alias para el CLI, acceso de agentes y modo seguro.
- **CON-6** Botón Test con el error real del servidor y la versión detectada.
- **CON-7** Lista con buscador, grupos, duplicar, borrar y copiar como connection string (el password se copia solo si se pide de forma explícita).
- **CON-8** `mongodb+srv` resuelve SRV y TXT con el resolver del sistema. Con varios hosts, encuentra el primario.
- **CON-9** Un password nunca aparece en logs, errores, historial, descripciones ni respuestas del CLI.

## 4. Ventana principal

Disposición: barra lateral a la izquierda, tabs y contenido al centro, inspector a la derecha y barra de estado abajo.

- **WIN-1** Una ventana por conexión. El entorno tiñe la barra: rojo en `Production`, con el texto del entorno (no solo color).
- **WIN-2** Toolbar: selector de base/esquema, estado de conexión, refrescar, nueva query, filtros, ejecutar/detener, guardar cambios con contador, inspector.
- **WIN-3** Barra lateral con tres navegadores: **Objetos** (tablas, vistas, colecciones o claves), **Queries** guardadas e **Historial**. Con filtro.
- **WIN-4** Tabs reutilizables: un clic abre en un tab de vista previa y doble clic lo fija. ⌘T, ⌘W, ⌘1…9.
- **WIN-5** Open Quickly (⌘⇧O): búsqueda difusa de tablas, vistas, bases y queries guardadas. ⌘K cambia de base.
- **WIN-6** Inspector: la fila seleccionada como formulario vertical, con visor de JSON, texto largo y binario (hex).
- **WIN-7** Barra de estado: filas, tiempo, página, cambios pendientes, versión del servidor.
- **WIN-8** Atajos y menús nativos para todo; modo claro y oscuro; VoiceOver en controles; estados vacíos, de carga y de error en cada panel.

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
- **QRY-5** Modo seguro por conexión para el uso manual: `Off`, `Confirm writes`, `Read-only`. Con cualquiera de ellos, `DROP`, `TRUNCATE` y `DELETE`/`UPDATE` sin `WHERE` piden confirmación.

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
  | Memcached | no hay | el servidor no garantiza listar todas las claves |

- **DMP-3** Un dump solo lee. Usa una sesión de solo lectura y una vista consistente de la base donde el motor la ofrece; donde no, lo dice. Funciona con acceso `Read-only`.
- **DMP-4** Un dump incompleto nunca pasa por completo: lo que quedó afuera (permisos, objetos sin soporte, motores sin snapshot) aparece como aviso en el resultado. Se escribe en un archivo parcial con permisos `0600` que recién al terminar toma su nombre; si falla o se cancela, se borra.
- **DMP-5** Postgres: la app busca `pg_dump` y `pg_restore` (Homebrew, MacPorts, Postgres.app y el instalador de EDB) y usa una versión igual o mayor que la del servidor. Un dump solo necesita `pg_dump`; restaurar un `.dump`, solo un `pg_restore` que sepa leerlo; restaurar un `.sql`, ninguna de las dos. Si falta la que hace falta, explica cómo instalarla. La herramienta se conecta a un Unix socket temporal de la app, que solo atiende al proceso que ella misma lanzó, y la app reenvía los bytes por su propia conexión ya autenticada: ni el password, ni el host, ni el túnel llegan a la línea de comandos, al entorno o a un archivo.
- **DMP-6** Un restore trabaja sobre una copia privada del archivo, tomada antes de pedir confirmación. Lo que se muestra es lo que se restaura, aunque el original cambie.
- **DMP-7** Antes de restaurar se muestra qué trae el archivo: formato, origen, objetos, si borra algo, y lo que no es habitual en un dump. Nombra lo que el archivo borra o vacía y no vuelve a crear, y las tablas que no crea pero reciben filas, que se suman a las que ya tienen. Lo que borra y vuelve a crear es normal: se resume sin aviso. También nombra las tablas que ya podían estar y que el archivo cambia, mueve o hace parte de otra; lo que reemplaza con `OR REPLACE`; el código del propio archivo que corre durante el restore (un trigger o una regla anterior a las filas de su tabla, o una función que cambia datos y que usa un default, un `CHECK`, un dominio, un índice o una vista materializada); y, en MongoDB, los índices que hacen que el servidor borre documentos por su fecha. Pide confirmación con el nombre de la base de destino; en `Production` hay que escribirlo. El modo seguro `Read-only` lo impide.
- **DMP-8** Opciones de restore: reemplazar lo existente, y no restaurar dueños ni permisos (activada por defecto). Reemplazar se ofrece solo si el archivo puede: no con los `.sql` de Postgres, que reemplazan solo lo que ellos mismos borran, ni con un `.dump` que solo tiene filas. Con MySQL, una tabla que el archivo solo llena se vacía antes. A un agente que lo pide en vano se le rechaza sin preguntar al usuario.
- **DMP-9** Postgres restaura en una transacción: todo o nada. Si el archivo trae sentencias que no lo permiten, avisa antes. MySQL, MongoDB y Redis no pueden deshacer: si falla, el resultado dice hasta dónde llegó.
- **DMP-10** Los `.sql` los ejecuta la app, no `psql` ni `mysql`. Los comandos del cliente (`\!`, `\i`, `\copy`, `\connect`, `source`, `system`) se rechazan: un dump nunca ejecuta nada en la Mac. Se aceptan los que escribe `pg_dump` (`\restrict`, `\unrestrict`, `\.`) y `DELIMITER`. `LOAD DATA LOCAL` y `COPY … PROGRAM` también se rechazan. Un restore de MySQL no cambia otra base que la de destino. El archivo se revisa entero antes de la primera sentencia, y se rechaza si alguna cambia otra base, por cualquiera de sus nombres y para cualquier versión del servidor, o si la app no puede leer todo lo que cambia. Eso incluye `DROP DATABASE`, `SET STATEMENT … FOR …`, `BEGIN NOT ATOMIC` y los demás bloques fuera de una rutina, los tipos de objeto que no conoce, y un juego de caracteres del cliente dado como expresión o número. También las sentencias que no conoce o que corren un texto (`PREPARE`, `EXECUTE`), las funciones y secuencias de otra base, y las filas para una vista que crea el archivo, porque pueden terminar en otra base. Los usuarios y los ajustes del servidor no son de ninguna base: de eso solo avisa (DMP-7). Un `.dump` de Postgres se rechaza si trae un trigger o una regla antes de las filas, o si hace parte de otra una tabla que no crea: `pg_dump` nunca lo hace. En MongoDB, un restore que no reemplaza no agrega a una colección que ya existe un índice que borra documentos.
- **DMP-11** Avance con objeto actual, filas y bytes; se puede cancelar, y eso detiene también al servidor. Los que aprobó para un agente, el usuario los detiene desde Agent activity, y `dbq` recibe que lo hizo el usuario: un dump termina con código `3`; un restore, con `7`, porque una parte puede haber quedado. Archivos de varios GB no se cargan en memoria.
- **DMP-12** Al terminar: objetos, filas, tamaño, duración y avisos, con acceso al archivo en Finder. Queda en el historial.
- **DMP-13** Pedidos por agentes: la ventana de aprobación muestra la ruta real del archivo (según el kernel, no según el agente), tamaño, contenido y opciones. En un dump avisa que el agente va a poder leer todos esos datos. En un restore muestra también el hash y avisa que corre todo lo que hay en el archivo. La aprobación queda atada a ese hash.

## 5. Acceso de agentes

### CLI
- **CLI-1** Comandos:

  ```
  dbq connections                              lista conexiones habilitadas (sin hosts ni credenciales)
  dbq query <conexión> '<sentencia>'           ejecuta, previa aprobación
  dbq query <conexión> --file q.sql | -        sentencia desde archivo o stdin
  dbq schema <conexión> [objeto]               tablas, o columnas de un objeto; también pide aprobación
  dbq dump <conexión> --output <archivo>       copia la base o algunas tablas a un archivo, previa aprobación
  dbq restore <conexión> <archivo>             restaura un dump, previa aprobación; requiere Read & write
  dbq skill                                    imprime la skill para agentes
  dbq skill install                            la instala en las carpetas de skills del usuario
  dbq status                                   estado de la app
  dbq guide                                    instrucciones breves para agentes
  dbq --version                                imprime "<nombre del CLI> <versión>", p. ej. `dbq-nightly 0.1.0`
  ```
- **CLI-2** Opciones: `--reason`, `--database`, `--limit` (1.000 por defecto), `--timeout`, `--format table|json|jsonl|csv`. Sin TTY el formato por defecto es `json`.
- **CLI-3** stdout solo lleva datos; el estado ("Waiting for approval in Maki…") va a stderr.
- **CLI-4** Códigos de salida: `0` ok, `1` error del motor, `2` uso, `3` rechazada, vencida o detenida por el usuario después de aprobarla (`stopped_by_user`), `4` bloqueada por política, `5` app no disponible, `6` timeout, `7` no se sabe si se ejecutó, también si el usuario detuvo un restore o un cambio que el servidor no confirmó como cancelado.
- **CLI-5** Si la app está cerrada, la abre en segundo plano y espera hasta 10 s.
- **CLI-6** Instalación desde Settings: symlink de `dbq` en una carpeta elegida, sin `sudo`.
- **CLI-7** Opciones de `dump`: `--table` (repetible), `--structure-only`, `--data-only`, `--format custom|sql`, `--force` para reemplazar un archivo. Opciones de `restore`: `--replace-existing`, `--keep-ownership`. Ambos aceptan `--database` y `--reason`. No tienen límite de tiempo salvo que se pida con `--timeout`, y el avance va a stderr.
- **CLI-8** Skill para agentes: una sola fuente, `skills/dbq/SKILL.md`, que viaja dentro del binario. `dbq skill install` y un botón en Settings > Agents la escriben en `~/.agents/skills/dbq` con un symlink en `~/.claude/skills/dbq`, o en la carpeta que se indique con `--dir`. Nunca pisa algo que no instaló, avisa si el archivo fue editado, y se actualiza al reinstalar. En nightly se llama `dbq-nightly`.

### Ventana de aprobación
- **APR-1** Panel flotante, sobre todas las apps y espacios, con el Touch ID integrado en la propia ventana (`LAAuthenticationView`), al estilo de 1Password. El sensor está dentro del panel solo mientras la app está al frente; si no, macOS lo pide en su propio diálogo.
- **APR-2** Muestra: quién pide (proceso y cadena de padres, por ejemplo `claude › zsh › Terminal`), conexión, entorno, base, modo, **la sentencia completa con resaltado** y el motivo. El motivo se rotula como texto provisto por quien pide.
- **APR-3** La sentencia mostrada es exactamente la que se ejecuta. Los caracteres invisibles, bidireccionales y de control se muestran escapados y con aviso. Si no entra en pantalla, se indica cuántas líneas y caracteres tiene y cuántas filas faltan, y se puede recorrer.
- **APR-4** Avisos: escribe datos, destructiva, sin `WHERE`, varias sentencias, función desconocida, producción.
- **APR-5** Confirmar exige biometría. Si no hay biometría disponible (sin sensor, tapa cerrada, bloqueada), usa el password de macOS; esa alternativa se puede desactivar. Ningún clic ni tecla aprueba por sí solo.
- **APR-6** Esc o Deny rechazan. Vence a los 120 s (configurable). Si el CLI se corta, el pedido se cancela y la ventana se cierra. Bloquear la app también los rechaza (LOCK-6).
- **APR-7** Los pedidos se muestran de a uno, en orden, con contador de pendientes y "Deny all". El sensor se activa tras una pausa breve, para que un dedo apoyado no apruebe el siguiente; la pausa es de 2 s si el pedido toma el lugar de otro que se cerró sin respuesta. Máximo 20 en cola.
- **APR-8** La aprobación es de un solo uso y queda atada al hash de sentencia, conexión, destino, base y modo. Si algo cambió mientras esperaba, se rechaza.

### Read-only
- **RO-1** SQL: una sola sentencia. Se permiten `SELECT`, `WITH … SELECT`, `VALUES`, `TABLE`, `SHOW`, `DESCRIBE` y `EXPLAIN` de algo permitido. Las últimas tres no modifican datos y sirven para explorar.
- **RO-2** Se rechaza: DML dentro de un CTE, `SELECT … INTO`, `INTO OUTFILE/DUMPFILE`, `FOR UPDATE/SHARE`, comentarios ejecutables de MySQL (`/*! */`, `/*M! */`), y funciones con efectos (`pg_terminate_backend`, `dblink*`, `lo_*` de escritura, `pg_read_file`, `set_config`, `nextval`, `LOAD_FILE`, `GET_LOCK`, …). Una función desconocida se permite con aviso, dentro de la transacción de solo lectura.
- **RO-3** Motor: Postgres ejecuta con protocolo extendido (una sentencia por mensaje) dentro de `BEGIN READ ONLY` y termina con `ROLLBACK`. MySQL usa `START TRANSACTION READ ONLY`, sin `CLIENT_MULTI_STATEMENTS`. Si el servidor no acepta la transacción de solo lectura, no se ejecuta.
- **RO-4** La sesión fija `standard_conforming_strings=on` y un `sql_mode` conocido, para que el servidor lea la sentencia igual que el clasificador.
- **RO-5** Redis y Memcached: lista de comandos permitidos. Fuera `EVAL`, `CONFIG`, `GETEX`, `GETDEL`, `SORT … STORE`, `gat` y todo lo desconocido.
- **RO-6** MongoDB: `find`, `aggregate`, `count`, `distinct`, `listCollections`, `listIndexes`, `explain`. Se rechazan `$out`, `$merge`, `$where`, `$function` y `$accumulator` en cualquier nivel.
- **RO-7** Lo que se ejecuta sale del mismo árbol que se clasificó, no de volver a interpretar el texto (Redis, Memcached, MongoDB).
- **RO-8** Cada pedido de agente usa una sesión nueva y descartable.

### Límites y registro
- **SEC-1** Socket en `~/Library/Application Support/dev.frami.maki/agent.sock`, carpeta `0700`, socket `0600`, y se verifica que el UID del otro extremo sea el propio.
- **SEC-2** Subir el acceso de agentes de una conexión, o relajar la política de aprobación, exige biometría.
- **SEC-3** Registro de actividad: cada pedido con fecha, proceso, conexión, base, sentencia, motivo, decisión, duración y filas. Nunca los datos devueltos. Guarda 10.000 entradas por cada resultado de los pedidos que el usuario respondió, y 1.000 de los demás. Lo aprobado se anota antes de ejecutarse y otra vez al terminar: si la app se cierra en el medio, queda registrado con el aviso de que pudo haberse ejecutado. Salir con una sentencia aprobada en curso pregunta antes.
- **SEC-4** Tamaño máximo de mensaje 4 MB; respuestas recortadas por filas y por bytes, con aviso explícito.
- **SEC-5** Interruptor general "Pause agent access" en el menú de la app.

**Qué no cubre.** Read-only reduce el riesgo pero no reemplaza permisos del servidor: una función propia con efectos fuera de la transacción puede pasar. Para producción conviene además un usuario de solo lectura. Tampoco protege de un proceso con control total de la sesión del usuario, y lo que devuelve una query aprobada queda en manos del agente.

### Bloqueo de la app
Estos puntos son parte del trabajo de cada módulo que nombran, aunque la tarea del agente no los liste.

- **LOCK-1** Opción "Lock with Touch ID" en Settings > General, apagada por defecto. Encenderla exige una autenticación exitosa, para no quedar afuera; apagarla también. Se guarda en el vault, no en `UserDefaults`.
- **LOCK-2** Con la opción encendida, la app se bloquea: al abrirse, al suspenderse la Mac (`NSWorkspace.willSleepNotification`) y a mano con "Lock now" (⌃⌘L). El bloqueo se aplica **antes** de que la Mac se suspenda, para que nada se vea al despertar. Si ese aviso se perdió, `didWakeNotification` bloquea igual.
- **LOCK-3** Bloqueada, se ocultan todas las ventanas, hojas y paneles, y queda una sola ventana de bloqueo con el nombre de la app y el botón Unlock. No se ve ningún dato ni nombre de conexión, tampoco en títulos, menús ni el menú del Dock. Todos los comandos quedan desactivados salvo Unlock y Quit.
- **LOCK-4** Desbloquear usa las mismas reglas que APR-5 (biometría, y password de macOS solo si no hay biometría y está permitido), siempre con un `LAContext` nuevo. El Touch ID se pide cuando el usuario trae la app al frente, no apenas despierta la Mac.
- **LOCK-5** Los agentes también quedan bloqueados. Un pedido con la app bloqueada muestra primero la ventana de desbloqueo, que solo nombra al proceso, y después la aprobación normal: desbloquear nunca aprueba una query. Vale para todo menos `dbq status`, que informa `locked` sin mostrar nada. Rechazar o dejar vencer termina con código `3` y error `app_locked`.
- **LOCK-6** Al bloquear, los pedidos que esperan aprobación se rechazan con `appLocked` y sus ventanas se cierran. El broker vuelve a mirar el estado justo antes de ejecutar. Una query ya aprobada y en curso termina.
- **LOCK-7** Bloquear no pierde trabajo: tabs, borradores, cambios en espera y ventanas vuelven como estaban. Las conexiones que se cayeron por la suspensión se reabren al usarlas (ENG-4). Salir con cambios pendientes pide desbloquear antes.
- **LOCK-8** El estado vive en un solo lugar (`AppLock`, en `DBApprovalUI`), con una máquina de estados pura y testeada. Ante un error de autenticación o un estado desconocido, queda bloqueada.

**Qué no cubre.** Es un control de acceso, no cifrado: los datos siguen en la memoria del proceso y el ítem del Keychain sigue protegido por macOS, no por la huella.

## 6. Settings
- **SET-1** General: apariencia, filas por página, confirmaciones, bloqueo de la app (LOCK-1). La sección de bloqueo llega como una vista inyectada, igual que la pestaña Agents.
- **SET-2** Editor: fuente, tamaño, ancho de tab.
- **SET-3** Agents: pausa general, vencimiento, password como alternativa, límite de filas, instalar CLI, ver actividad.

## 7. Arquitectura

```
dbq ──unix socket──▶ DBAgent (broker) ──▶ DBPolicy ──▶ ventana + Touch ID ──▶ DBDrivers ──▶ servidor
                                                                                  ▲
                     DBWorkspaceUI (uso manual) ──────────────────────────────────┘
```

| Módulo | Responsabilidad | Depende de |
|---|---|---|
| `DBCore` | Modelos, contratos, parser de connection strings, generación de SQL, exportadores | – |
| `DBLanguage` | Lexer SQL, separador de sentencias, parsers de Redis, Memcached y mongosh | `DBCore` |
| `DBPolicy` | Clasificación y reglas read-only | `DBCore`, `DBLanguage` |
| `DBNet` | TCP, TLS, STARTTLS, SCRAM, SRV, túnel SSH | `DBCore` |
| `DBPostgres`, `DBMySQL`, `DBRedis`, `DBMemcached`, `DBMongo` | Un driver cada uno | `DBCore`, `DBLanguage`, `DBNet` |
| `DBDrivers` | Elige driver, abre túneles, resuelve SRV | drivers |
| `DBDump` | Dumps y restores: formatos, inspección, copia privada, búsqueda de `pg_dump` | `DBCore`, `DBLanguage`, `DBNet`, drivers, `DBDrivers` |
| `DBStore` | Keychain, historial y queries guardadas (SQLite del sistema) | `DBCore` |
| `DBAgent` | Protocolo IPC, broker, aprobaciones, identidad del proceso | `DBCore`, `DBPolicy` |
| `DBDesign` | Tokens visuales, grilla, editor, visores | `DBCore`, `DBLanguage` |
| `DBConnectionsUI`, `DBWorkspaceUI`, `DBApprovalUI` | Pantallas; `DBApprovalUI` incluye además `AppLock` y la ventana de bloqueo | `DBDesign`, `DBStore`, `DBAgent`, `DBPolicy` |
| `DBDemo` | Sesiones en memoria para tests y capturas | `DBCore`, `DBLanguage` |
| `DBApp` | La app: ciclo de vida, menús, ventanas, y lo que une a los demás módulos | todo menos `DBDemo` |
| `Maki`, `dbq`, `uisnap` | Punto de entrada de la app, CLI y generador de capturas | `DBApp`; `DBAgent`; las pantallas y `DBDemo` |

### 7.1 Builds y Keychain

Esta sección tiene prioridad sobre cualquier otra instrucción de empaquetado o firma.

- **BLD-1** Dos canales, elegidos al compilar (`NIGHTLY`), que conviven instalados y abiertos a la vez:

  | | `prod` | `nightly` |
  |---|---|---|
  | App | `Maki` | `Maki Nightly` |
  | Bundle | `dev.frami.maki` | `dev.frami.maki.nightly` |
  | CLI | `dbq` | `dbq-nightly` |
  | Keychain, historial, settings y socket | propios | propios |
  | Ícono | `Resources/AppIcon-prod.icns` | `Resources/AppIcon-nightly.icns`, distinguible de un vistazo |

- **BLD-2** `scripts/build-app.sh prod` y `scripts/build-app.sh nightly` compilan en release, arman el bundle y lo firman. El resultado queda en `dist/<canal>/`. La ventana About muestra canal, versión, número de build y commit.
- **BLD-3** Firma con `Developer ID Application` o `Apple Development` (alcanza con una cuenta gratuita). El requisito de firma se fija por bundle y equipo, no por certificado: renovarlo o cambiar de tipo no vuelve a disparar el pedido. El script usa siempre el equipo que firmó la app instalada; si no hay ninguna y hay certificados de varios equipos, se detiene y los lista.
- **BLD-4** Sin certificado, el build se corta y explica cómo crear uno. `--adhoc` lo permite de forma explícita, con aviso de que macOS va a pedir el password tras cada build.
- **BLD-5** El vault se lee del Keychain una sola vez por ejecución. Listar, editar, conectar y atender agentes usan la copia en memoria; solo guardar cambios vuelve a escribir. Por eso hay un único `ConnectionVault` por proceso y una sola instancia de la app por canal, garantizada con un lock propio además de LaunchServices. El CLI nunca toca el Keychain.
- **BLD-6** Nada de esto reemplaza la aprobación con Touch ID de cada query de un agente (D2): son controles distintos.

## 8. Verificación
- Tests unitarios por módulo con Swift Testing.
- Drivers: vectores oficiales (RFC 7677, RFC 5802, ejemplos de protocolo), con sus licencias en `THIRD_PARTY_NOTICES.md`, y servidores falsos en proceso.
- Drivers contra servidores reales: tests que se activan con `DBQ_TEST_POSTGRES_URL`, `DBQ_TEST_MYSQL_URL`, `DBQ_TEST_REDIS_URL`, `DBQ_TEST_MEMCACHED_URL`, `DBQ_TEST_MONGODB_URL`.
- Read-only: corpus de ataques, cada uno con su rechazo esperado.
- UI: `uisnap` genera un PNG de cada pantalla principal, en claro y oscuro. Las hojas y los demás estados los dibujan los tests de `DBWorkspaceUI`, `DBApprovalUI`, `DBConnectionsUI` y `DBDesign`, en `$DEV_OUT/snapshots`.

## 9. Fuera de v1
SQLite, SQL Server y otros motores; edición de estructura; ER; importación; sincronización; servidor MCP; asistente de IA; permisos temporales por sesión; SASL de Memcached; Redis Cluster y Sentinel; X.509, AWS IAM y Kerberos; actualizaciones automáticas y notarización.
