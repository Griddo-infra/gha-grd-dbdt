# CLAUDE.md

Contexto del repositorio para futuras sesiones de Claude Code.

## Propósito

Este repo publica una **GitHub Action composite** (`gha-grd-dbdt`) que automatiza el volcado y la restauración de bases de datos **RDS MySQL/MariaDB y PostgreSQL** (incluidas las variantes Aurora) entre cuentas AWS, utilizando roles OIDC, AWS Secrets Manager y S3 para el intercambio del dump como URL pre-firmada. El motor de cada base se lee de su secreto.

La Action expone dos modos atómicos de base de datos (`extraer` y `restaurar`) y dos modos auxiliares de red (`preparar_red` y `limpiar_red`) que crean/destruyen un NAT gateway efímero para el runner de CodeBuild. Las migraciones extremo a extremo se orquestan a nivel de workflow encadenando los modos con su propio `configure-aws-credentials` (ver `.github/example.md`).

## Estructura del repo

| Archivo                  | Rol                                                                                   |
| ------------------------ | ------------------------------------------------------------------------------------- |
| `action.yml`             | Contrato público de la Action: `inputs`, `outputs`, `runs.steps`. **Fuente de verdad** de la interfaz. |
| `entrypoint.sh`          | Lógica real: `modo_extraer`, `modo_restaurar`, `modo_preparar_red`, `modo_limpiar_red`, lectura del secreto y del motor (`load_db_secret`), comprobación previa de conectividad, instalación bajo demanda del cliente de base de datos, dump/restore por motor (`mysqldump`/`mysql`, `pg_dump`/`psql`), gestión de S3 y URLs pre-firmadas. **Fuente de verdad** del comportamiento. |
| `.github/README.md`      | Documentación de usuario en español.                                                  |
| `.github/example.md`     | Ejemplo de workflow consumidor (incluye orquestación multi-cuenta).                   |
| `.github/SECURITY.md`    | Política de seguridad del repo.                                                       |
| `.github/CODEOWNERS`     | Code owners.                                                                          |
| `CHANGELOG.md`           | Registro de cambios en formato Keep a Changelog.                                      |
| `CLAUDE.md`              | Este archivo.                                                                         |
| `.claude/agents/`        | Sub-agentes de Claude Code (incluye `doc-updater`).                                   |

## Convenciones

- **Idioma**: español en código (mensajes, comentarios), README, CHANGELOG y commits.
- **Commits**: Conventional Commits — `feat:`, `fix:`, `docs:`, `chore:`, `refactor:`. Los cambios *breaking* se marcan con `!` (ej. `feat!: ...`).
- **Tags**:
  - **Tags exactas** por release: `vX.Y.Z` (inmutables, apuntan a un commit concreto).
  - **Tags flotantes** por minor: `vX.Y` (apuntan al último patch publicado dentro de ese minor; se mueven con `git tag -f` + `git push -f`).
  - Las tags exactas **nunca se mueven**; solo las flotantes.
- **README**:
  - Cabeceras con emojis temáticos (📘 ⚙️ 📤 📊 🔍 🟢 🟡 🌐 🧹 🟣 🧩 🔐 🏷️ 🛟 …) — mantener el set existente, no introducir emojis nuevos sin motivo.
  - Tablas markdown con `|` alineados visualmente.
  - Bloques de código con `~~~` (no triple backtick).

## Reglas operativas críticas

- **Bloqueo de `*_pro`**: el modo `restaurar` aborta si el nombre del secreto de destino contiene `_pro`. No se permite restaurar sobre producción.
- **Red de seguridad en restauración**: el input `backup_before_restore` (default `true`) fuerza un dump completo del destino (`mysqldump` de la base en MySQL/MariaDB, `pg_dump` del schema de destino en PostgreSQL) subido a S3 antes de aplicar el dump del origen, y exporta su URL pre-firmada como output `backup_presigned_url`. Si el flag está activo y el secreto de destino no tiene `s3_bucket`, la Action **aborta antes de tocar la base de datos**.
- **Preservación de valores del destino**: durante la restauración se extraen y reaplican `domain_url` por `domain_slug` (tabla `domains`) y credenciales (`email`, `password`) del usuario `Administrator` y de los usuarios `bot`. Esto sobrevive al dump del origen y funciona igual en ambos motores (`preserve_mysql` / `preserve_postgres`).
- **Motor leído del secreto**: `load_db_secret` lee los campos opcionales `engine` y `port` del secreto. Sin `engine` se asume `mysql` (compatibilidad total con los secretos existentes); los valores aceptados y su normalización están en `normalize_engine` (cualquier otro aborta). Sin `port` se usa el del motor (3306 / 5432). El terraform de `grd-toolbox-dbdumper` rellena ambos a partir de la instancia RDS. Origen y destino deben ser del mismo motor: `restaurar` detecta el tipo de dump por su cabecera (`detect_dump_engine`) y aborta antes de tocar la base si no coincide con el del destino.
- **PostgreSQL**: la Action trabaja sobre el **schema de la aplicación**, que se llama igual que la base de datos (así lo crea la API de Griddo); `extraer` aborta si no existe. La restauración es **atómica en una única transacción** (`restore_postgres`): `DROP SCHEMA` del destino → carga del dump → `ALTER SCHEMA ... RENAME` si el schema del origen se llama distinto → reaplicación de valores preservados; si algo falla, el destino queda intacto. A diferencia de MySQL, el destino queda como copia exacta del origen (las tablas que solo existían en el destino desaparecen y los `GRANT` de otros roles sobre el schema se pierden, con aviso previo). Si el destino aún no tiene el schema se omiten backup y preservación.
- **Acceso de red al RDS**: la Action **no toca security groups**. Las instancias RDS son privadas: los jobs deben ejecutarse en un runner con acceso de red a la VPC del RDS (típicamente un runner de AWS CodeBuild asociado a sus subnets privadas, `runs-on: codebuild-<proyecto>-...`), y el SG del RDS debe permitir el puerto de la base de datos (3306 en MySQL/MariaDB, 5432 en PostgreSQL, o el `port` del secreto) desde el SG del runner mediante una regla estática. `check_db_connectivity` verifica el acceso TCP a `endpoint:puerto` al inicio de ambos modos y aborta si no hay conectividad. El campo `db_instance_identifier` del secreto ya no se lee y el rol OIDC no necesita permisos `ec2:*SecurityGroup*` ni `rds:DescribeDBInstances`.
- **Red efímera (NAT gestionado por la Action)**: las VPCs de los tenants **no tienen NAT gateway permanente** (evita ~35 $/mes de coste fijo). Como el runner de CodeBuild necesita salida a Internet para registrarse en GitHub, la Action expone `preparar_red` (runner GitHub-hosted, **antes** de los jobs de CodeBuild) y `limpiar_red` (job final con `if: always()`), ambos con el input obligatorio `network_scope`:
  - **Descubrimiento por tags**: `dbdt:scope=<network_scope>` identifica la red; `dbdt:role=runner-rt` la route table del runner y `dbdt:role=nat-subnet` la subnet pública del NAT. Los recursos que crea la Action (NAT + EIP) llevan `dbdt:managed=true` + `dbdt:scope`.
  - **Idempotencia**: `preparar_red` reutiliza un NAT gestionado existente del scope (estados `pending`/`available`) y hace `create-route` con fallback a `replace-route`; `limpiar_red` tolera la ausencia de recursos y solo borra lo etiquetado como gestionado (EIPs solo si no están asociadas). `preparar_red` exporta el output `nat_gateway_id`.
  - **Quién crea qué**: la infraestructura permanente (subnet privada, route table, subnet pública del NAT, proyecto CodeBuild, SG, regla del puerto de la base de datos, conexión CodeConnections y las tags `dbdt:*`) la crea el **terraform del repo `grd-toolbox-dbdumper`**; la Action solo gestiona NAT + EIP + ruta por defecto.
  - **Riesgo conocido**: si el workflow se cancela y `limpiar_red` no corre, el NAT queda vivo facturando (~0,05-0,10 $ por ejecución en condiciones normales) hasta borrarlo a mano o relanzar `limpiar_red`. Mitigación: `if: always()` + tags identificativas + `concurrency group` en el workflow consumidor.
  - **Permisos IAM de los modos de red**: `ec2:DescribeRouteTables`, `ec2:DescribeSubnets`, `ec2:DescribeNatGateways`, `ec2:DescribeAddresses`, `ec2:AllocateAddress`, `ec2:ReleaseAddress`, `ec2:CreateNatGateway`, `ec2:DeleteNatGateway`, `ec2:CreateRoute`, `ec2:ReplaceRoute`, `ec2:DeleteRoute`, `ec2:CreateTags`.
- **Instalación condicional de dependencias**: `action.yml` solo instala las utilidades base (`jq`, `gzip`, `curl`, `unzip`) y AWS CLI v2, en todos los modos. El cliente de base de datos lo instala `entrypoint.sh` bajo demanda (`ensure_db_client`), solo en `extraer`/`restaurar`, según el motor del secreto y solo si falta. En PostgreSQL se busca un cliente de la **misma versión mayor que el servidor** (repositorio PGDG con `apt-get`, paquetes `postgresqlNN` con `dnf`): aborta si el cliente es más antiguo que el servidor y avisa si es más nuevo.
- **Tablas sin datos en extracción**: hay una única lista canónica, el array `DATALESS_TABLES` declarado al inicio de `entrypoint.sh`, con el mismo criterio en ambos motores: de esas tablas viaja la **estructura pero no los datos**. En MySQL el dump se genera en dos pasadas (`dump_mysql`): la primera con estructura y datos de todo lo demás (`--ignore-table` para las de la lista) y la segunda con `--no-data` para las de la lista que existan en el origen (`mysql_existing_dataless_tables`), añadida al final del mismo fichero. En PostgreSQL se usa `--exclude-table-data` (`dump_postgres`). Consecuencia: tras restaurar, esas tablas quedan en el destino con el esquema del origen y **vacías** (el backup previo, que es un dump completo del destino, sí conserva sus datos). `migrations` **no** está en la lista de forma deliberada: viaja con sus datos para que el historial de migraciones corresponda al esquema restaurado (ver el comentario que acompaña al array). La lista puede cambiar entre versiones — **no hardcodearla en `CLAUDE.md`**, leer el archivo.
- **Limpieza local**: el `trap clean_up` borra todos los ficheros temporales (`dump`, `backup`) y el `TMP_DIR` al salir.

## Sub-agente `doc-updater`

Cuando edites `action.yml`, `entrypoint.sh`, o cambies el comportamiento del action (nuevos inputs/outputs, modos, validaciones, fases), invoca **proactivamente** al sub-agente `doc-updater` (definido en `.claude/agents/doc-updater.md`) para mantener sincronizados:

- `.github/README.md` (tabla de entradas, tabla de outputs, combinaciones por modo, flujos detallados por modo, sección de seguridad).
- `CHANGELOG.md` (sección `[Unreleased]` con los cambios desde el último tag).
- `CLAUDE.md` (este archivo, si cambian reglas operativas o estructura).

El sub-agente **no commitea ni mueve tags**, solo modifica archivos y reporta el diff propuesto. La decisión de release y de mover la tag flotante queda en manos del usuario.

## Flujo típico de release

1. Editar `action.yml` y/o `entrypoint.sh` con el cambio de comportamiento.
2. Invocar el sub-agente `doc-updater` para regenerar README, CHANGELOG (`[Unreleased]`) y CLAUDE.md si procede.
3. Revisar el diff, ajustar manualmente lo necesario.
4. Commit con Conventional Commits (`feat:`, `fix:`, `feat!:` …).
5. Crear tag exacta `vX.Y.Z` y mover la tag flotante `vX.Y` al mismo commit (`git tag -f vX.Y vX.Y.Z && git push -f origin vX.Y`).
6. Convertir la sección `[Unreleased]` del CHANGELOG en `[X.Y.Z] - YYYY-MM-DD` en un commit posterior si se prefiere mantener el histórico limpio.
