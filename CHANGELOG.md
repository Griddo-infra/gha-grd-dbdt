# Changelog

Todos los cambios relevantes de esta Action se documentan en este archivo.

El formato sigue [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/) y este proyecto se adhiere a [Semantic Versioning](https://semver.org/lang/es/).

## [Unreleased]

## [0.8.1] - 2026-12-14

### Changed

- MySQL/MariaDB, modo `extraer`: las tablas `revisions`, `log_alerts`, `distributor_cache` y `distributor_cache_structured_data` dejan de omitirse por completo y viajan **solo con su estructura, sin datos**, igual que ya ocurría en PostgreSQL. El dump se genera en dos pasadas de `mysqldump` sobre el mismo fichero: la primera con la estructura y los datos de todas las demás tablas; la segunda, con `--no-data`, añade al final la estructura de esas cuatro (las que existan en el origen: si falta alguna, se omite sin error).
- **Efecto en el destino**: al restaurar un dump generado con esta versión, todas las tablas del origen quedan con el esquema del origen y esas cuatro tablas quedan **vacías**. El destino **pierde en cada restauración los datos que tuviera en ellas** (antes las conservaba intactas, con su estructura y sus datos). El backup previo a la restauración (`backup_before_restore=true`, valor por defecto) es un `mysqldump` completo del destino y **conserva esos datos**. Las tablas que solo existían en el destino se siguen conservando.
- Las listas `MYSQL_IGNORED_TABLES` y `PG_DATALESS_TABLES` de `entrypoint.sh` se unifican en un único array `DATALESS_TABLES`: el criterio es ya el mismo en ambos motores. El comportamiento en PostgreSQL no cambia.
- El modo `restaurar` no cambia: un dump generado con una versión anterior se sigue restaurando igual.

### Fixed

- MySQL/MariaDB: la tabla `migrations` viaja ahora en el dump **con sus datos** (deja de estar excluida, como lo estaba desde la 0.5.1), de modo que el historial de migraciones del destino corresponde al esquema restaurado. Antes el destino conservaba su propia `migrations` y la API de Griddo, al arrancar tras una restauración, daba por aplicadas migraciones que el esquema del origen no tenía, o intentaba repetir otras que sí tenía.

## [0.8.0] - 2026-12-10

### Added

- Soporte de RDS/Aurora **PostgreSQL** en los modos `extraer` y `restaurar`, junto al MySQL/MariaDB existente. El motor se lee del secreto: nuevo campo opcional `engine` (sin él se asume `mysql`, por lo que los secretos existentes siguen funcionando sin cambios). Valores aceptados, sin distinguir mayúsculas: `mysql`, `mariadb`, `aurora-mysql` → MySQL/MariaDB; `postgres`, `postgresql`, `aurora-postgresql` → PostgreSQL; cualquier otro valor aborta. Nuevo campo opcional `port` (por defecto `3306` / `5432` según el motor). El terraform de `grd-toolbox-dbdumper` rellena ambos automáticamente a partir de la instancia RDS.
- Extracción PostgreSQL: `pg_dump` en SQL plano del **schema de la aplicación**, que es el que se llama igual que la base de datos (así lo crea la API de Griddo; si no existe, aborta), con `--no-owner --no-privileges --schema --extension='*'` (incluye los `CREATE EXTENSION`). Las tablas `revisions`, `log_alerts`, `distributor_cache` y `distributor_cache_structured_data` viajan **solo con su estructura, sin datos** (`--exclude-table-data`); `migrations` **sí viaja con datos**, a diferencia de MySQL: como la restauración reemplaza el schema entero, el historial de migraciones debe corresponder al esquema restaurado. El dump lleva dos líneas de metadatos al inicio (`-- dbdt:engine=postgres` y `-- dbdt:schema=<nombre>`).
- Restauración PostgreSQL **atómica en una única transacción** (`psql --single-transaction` con `ON_ERROR_STOP` y `lock_timeout` de 120s): `DROP SCHEMA <destino> CASCADE` → carga del dump → `ALTER SCHEMA ... RENAME` si el schema del origen se llama distinto al de destino (p. ej. `web_pro` → `web_pre`) → reaplicación de los valores preservados. Si algo falla, el destino queda intacto. A diferencia de MySQL, el destino queda como copia exacta del schema del origen: las tablas que solo existían en el destino desaparecen.
- Comprobaciones previas en la restauración PostgreSQL: aborta si no puede determinar el schema que trae el dump (metadato `-- dbdt:schema` o, en dumps hechos a mano, la primera sentencia `CREATE SCHEMA`) o si el destino ya tiene un schema con ese nombre cuando difiere del de destino; avisa (sin abortar) de los roles con `GRANT` sobre el schema de destino, que se pierden al recrearlo; si el destino aún no tiene el schema (base recién creada) se omiten el backup previo y la preservación de valores.
- Verificación cruzada de motor en `restaurar`: se detecta el tipo de dump por su cabecera y se aborta, antes de conectarse a la base de datos, si el dump y el destino no son del mismo motor.
- Cliente PostgreSQL instalado bajo demanda con la **misma versión mayor que el servidor** (`postgresql-client-NN` desde el repositorio PGDG en Ubuntu, paquetes `postgresqlNN` con `dnf`); la Action aborta si el cliente disponible es más antiguo que el servidor y avisa si es más nuevo.
- El backup previo a la restauración (`backup_before_restore`) en PostgreSQL es un `pg_dump` completo del schema de destino (todas las tablas con sus datos), restaurable con la propia Action.
- La preservación de valores del destino (`domain_url` por `domain_slug`; `email`/`password` de `Administrator` y de los usuarios `bot`) funciona igual en PostgreSQL.
- `extraer` aborta pronto, antes de conectarse a la base de datos, si el secreto de origen no tiene `s3_bucket`.

### Changed

- La instalación del cliente de base de datos pasa de `action.yml` a `entrypoint.sh`: se instala bajo demanda según el motor del secreto y solo si falta (`mysql-client` / `mariadb105` para MySQL). El paso «Instalar Dependencias» de `action.yml` ya solo instala las utilidades base (`jq`, `gzip`, `curl`, `unzip`) y AWS CLI v2 en todos los modos.
- `check_db_connectivity` usa el puerto del motor (`3306` / `5432`, o el `port` del secreto) en lugar de `3306` fijo: el security group del RDS debe permitir ese puerto desde el security group del runner.
- Los logs muestran el motor y `endpoint:puerto`; los comandos MySQL pasan el puerto de forma explícita (`-P`).
- Las tablas excluidas de la extracción se declaran en dos arrays al inicio de `entrypoint.sh` (`MYSQL_IGNORED_TABLES` y `PG_DATALESS_TABLES`). La lista de MySQL no cambia.

### Fixed

- MySQL: la reaplicación de los valores preservados fallaba si alguno contenía comillas o barras invertidas (el modo batch de `mysql` re-escapaba el literal generado por `QUOTE()`), y fallaba **después** de haber restaurado el dump, dejando el destino con los `domain_url` y las credenciales del origen. Corregido extrayendo los valores con `--raw`.
- El instalador de AWS CLI v2 se elige según la arquitectura del runner (`x86_64` o `aarch64`). Antes se descargaba siempre el de `x86_64`, que falla en runners ARM.

### Security

- Los inputs de la Action (`mode`, `secret_origin`, `secret_dest`, `presigned_url`, `backup_before_restore`, `ttl`, `network_scope`, `aws_region`) llegan a los scripts como variables de entorno en lugar de interpolarse en el texto del `run:`. Un valor con comillas o `$(...)` ya no puede ejecutar comandos en el job. El comportamiento con valores normales no cambia.

## [0.7.1] - 2026-10-22

### Fixed

- La instalación de dependencias con `apt-get` tolera fallos transitorios de `apt-get update`: se reintenta hasta 3 veces (con 10s de espera) y, si no se recupera, se continúa con los índices disponibles dejando que `apt-get install` decida si realmente faltan paquetes. Contexto: un mirror a mitad de sincronización de un repo de la imagen base de CodeBuild que la Action no usa (`packages.mozilla.org`) hacía fallar todo el job `extraer` con exit 100.

## [0.7.0] - 2026-07-27

### Breaking

- Se elimina el mecanismo de **acceso temporal al RDS vía security group**: las instancias RDS pasan a ser privadas (sin acceso público al endpoint) y la Action ya no abre ni revoca reglas de ingress en ningún momento (funciones `open_temporary_access`/`close_temporary_access` eliminadas de `entrypoint.sh`, incluida la revocación en el `trap` de limpieza y la dependencia de `checkip.amazonaws.com`).
- Los workflows consumidores deben ejecutarse en **runners de AWS CodeBuild asociados a las subnets privadas de la VPC del RDS** (`runs-on: codebuild-<proyecto>-${{ github.run_id }}-${{ github.run_attempt }}`), y el security group del RDS debe permitir el puerto 3306 desde el security group del runner (regla estática). En flujos multi-cuenta, `extraer` corre en el CodeBuild de la cuenta origen y `restaurar` en el de la cuenta destino.
- El campo `db_instance_identifier` del secreto **ya no se lee** (solo servía para descubrir el security group). Los secretos pueden conservarlo, pero deja de ser necesario.
- El rol OIDC ya **no** necesita los permisos `ec2:AuthorizeSecurityGroupIngress`, `ec2:RevokeSecurityGroupIngress`, `ec2:DescribeSecurityGroups` ni `rds:DescribeDBInstances`.

### Added

- Nuevo modo `preparar_red`: crea (o reutiliza, de forma idempotente) un **NAT gateway efímero** con Elastic IP para dar salida a Internet al runner de CodeBuild en VPCs sin NAT permanente. Descubre por tags (`dbdt:scope=<network_scope>`) la route table del runner (`dbdt:role=runner-rt`) y la subnet pública del NAT (`dbdt:role=nat-subnet`), etiqueta los recursos creados con `dbdt:managed=true` + `dbdt:scope`, espera a que el NAT esté disponible (~2 min) y crea/reemplaza la ruta por defecto `0.0.0.0/0`. Se ejecuta en un runner GitHub-hosted, antes de los jobs de CodeBuild.
- Nuevo modo `limpiar_red`: elimina la ruta por defecto, borra todos los NAT gateways etiquetados con el scope (esperando su borrado) y libera las Elastic IPs etiquetadas no asociadas. Idempotente y tolerante a la ausencia de recursos; pensado para un job final con `if: always()`.
- Nuevo input `network_scope`: identificador de la red del runner (valor de la tag `dbdt:scope`), obligatorio en los modos `preparar_red` y `limpiar_red`.
- Nuevo output `nat_gateway_id`: ID del NAT gateway efímero creado o reutilizado (solo en modo `preparar_red`).
- El rol OIDC necesita permisos EC2 adicionales para los modos de red: `ec2:DescribeRouteTables`, `ec2:DescribeSubnets`, `ec2:DescribeNatGateways`, `ec2:DescribeAddresses`, `ec2:AllocateAddress`, `ec2:ReleaseAddress`, `ec2:CreateNatGateway`, `ec2:DeleteNatGateway`, `ec2:CreateRoute`, `ec2:ReplaceRoute`, `ec2:DeleteRoute` y `ec2:CreateTags`.
- Nueva comprobación previa de conectividad (`check_db_connectivity`): test TCP con timeout de 10s contra `endpoint:3306` al inicio de ambos modos (`extraer` y `restaurar`); si el runner no tiene conectividad, la Action aborta con un mensaje que indica que debe ejecutarse en un runner de CodeBuild dentro de la VPC y que el SG del RDS debe permitir 3306 desde el SG del runner.
- Soporte para runners **Amazon Linux de CodeBuild**: el paso «Instalar Dependencias» de `action.yml` detecta el gestor de paquetes (`apt-get` en Ubuntu, `dnf` en Amazon Linux, donde el cliente MySQL es el paquete `mariadb105`) y falla con un mensaje claro si no encuentra ninguno.

### Changed

- La instalación de dependencias es ahora condicional por modo: el cliente MySQL (`mysql-client`/`mariadb105`) solo se instala en `extraer` y `restaurar`; los modos de red solo instalan las utilidades base (`jq`, `gzip`, `curl`, `unzip`) y AWS CLI v2.

### Fixed

- El modo `restaurar` valida que `presigned_url` no llegue vacío y aborta con un mensaje explicativo **antes de tocar la base de datos**. Contexto: GitHub Actions descarta los outputs de job que contienen valores enmascarados (`Skip output ... since it may contain secret`), y la URL pre-firmada incluye credenciales de la sesión OIDC — entre jobs debe pasarse como artefacto (ver `example.md`).
- `limpiar_red` reintenta la liberación de las Elastic IPs (hasta 6 intentos con 10s de espera): tras borrarse el NAT gateway, la asociación de la EIP tarda unos segundos en soltarse y el filtro anterior por `AssociationId==null` podía dejar la EIP huérfana.

## [0.6.0] - 2026-06-22

### Added

- Nuevo input `backup_before_restore` (default `true`, opcional, solo aplica en modo `restaurar`): cuando está activo se genera un backup completo del destino con `mysqldump` antes de aplicar el dump del origen, se sube al bucket S3 del secreto de destino como `backup_pre_restore_<timestamp>.sql.gz` y se expone su URL pre-firmada.
- Nuevo output `backup_presigned_url` con la URL pre-firmada del backup pre-restauración. Solo se exporta cuando `backup_before_restore=true`.
- Nueva fase de ejecución en el modo `restaurar`: **BACKUP PRE-RESTAURACIÓN DEL DESTINO**, registrada con logs propios en `entrypoint.sh`.

### Changed

- El modo `restaurar` ahora acepta dos parámetros posicionales adicionales: `<BACKUP_BEFORE_RESTORE>` y `<TTL_SEGUNDOS>` (ambos opcionales con defaults `true` y `7200`).
- El input `ttl` ahora también gobierna la expiración de la URL pre-firmada del backup pre-restauración.

### Security

- Si `backup_before_restore=true` y el secreto de destino no expone `s3_bucket`, la Action **aborta antes de tocar la base de datos** para no restaurar sin red de seguridad.

## [0.5.1] - 2026-06-08

### Fixed

- Se añade la tabla `migrations` a la lista de tablas ignoradas en `mysqldump` durante la extracción.

## [0.5.0] - 2026-05-27

### Breaking

- Se elimina el modo `completo` de la Action. Para una migración extremo a extremo el workflow debe encadenar dos invocaciones (`extraer` + `restaurar`) con sus propios `configure-aws-credentials`, permitiendo flujos multi-cuenta. Ver `example.md`.

### Added

- Logs verbosos por fases en `entrypoint.sh` con cabeceras delimitadoras para facilitar el seguimiento del run.

## [0.4.1] - 2026-05-27

### Added

- Logs verbosos por fases en `entrypoint.sh`.

### Documentation

- Se documenta el uso de tags flotantes por minor (`vX.Y`) y el procedimiento para moverlas tras publicar un nuevo patch.

## [0.4.0] - 2026-05-11

### Added

- Preservación automática en el destino durante una restauración de: `domain_url` por `domain_slug` (tabla `domains`) y credenciales (`email`, `password`) del usuario `Administrator` y de los usuarios marcados como `bot`. Las sentencias se extraen antes de aplicar el dump del origen y se reaplican al terminar.

### Fixed

- Instalación de AWS CLI v2 desde el instalador oficial dentro del runner.

## [0.3.1] - 2025-12-03

### Added

- Se añade la tabla `log_alerts` a la lista de tablas ignoradas en `mysqldump` durante la extracción.

### Documentation

- Actualizaciones varias del README.

## [0.3] - 2025-07-18

### Added

- Mensajes adicionales en logs al cerrar el acceso temporal al security group.

## [0.2] - 2025-07-18

### Changed

- Reducción del ruido en logs del modo `restaurar`.

## [0.1] - 2025-07-18

### Added

- Primera versión publicada de la Action: modos `extraer` y `restaurar` para volcado/restauración de RDS MySQL/MariaDB entre cuentas AWS vía Secrets Manager y S3, apertura/cierre temporal del security group de la instancia RDS, generación de URL pre-firmada y bloqueo de restauraciones contra entornos `*_pro`.

[Unreleased]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.8.1...HEAD
[0.8.1]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.7.1...v0.8.0
[0.7.1]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.4.1...v0.5.0
[0.4.1]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.3...v0.3.1
[0.3]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.2...v0.3
[0.2]: https://github.com/Griddo-infra/gha-grd-dbdt/compare/v0.1...v0.2
[0.1]: https://github.com/Griddo-infra/gha-grd-dbdt/releases/tag/v0.1
