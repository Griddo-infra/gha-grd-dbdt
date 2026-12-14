<h1 align="center">
  <img src="banner.png" alt="gha-grd-dbdt · Infraestructura de Griddo" width="100%">
</h1>

<p align="center">
  <img src="https://img.shields.io/badge/tipo-action-5057ff?labelColor=001b3c" alt="Tipo: action">
  <img src="https://img.shields.io/badge/entorno-todos-199ab3?labelColor=001b3c" alt="Entorno: todos">
  <img src="https://img.shields.io/badge/equipo-infra-5057ff?labelColor=001b3c" alt="Equipo: infra">
</p>

GitHub Action de **Griddo** para el volcado y la restauración de bases de datos
RDS MySQL/MariaDB y PostgreSQL entre cuentas de AWS.

---

## 🎯 Qué es y para qué sirve ##

Esta GitHub Action permite realizar volcados y restauraciones de bases de datos **RDS MySQL/MariaDB y PostgreSQL** (incluidas sus variantes Aurora) entre cuentas AWS mediante roles OIDC y AWS Secrets Manager, de forma segura, auditada y automatizada.

El motor de cada base de datos **se lee de su secreto** (campo opcional `engine`; sin él se asume `mysql`, por lo que los secretos existentes siguen funcionando sin cambios). Origen y destino deben usar el **mismo motor**: un dump solo puede restaurarse sobre el motor del que salió.

La Action facilita **migraciones controladas** y **copias de seguridad automatizadas** entre cuentas o entornos AWS diferentes.

### Modos soportados ###

La Action expone dos modos atómicos de base de datos:

- `extraer`: genera un dump comprimido y lo sube a S3 con URL presignada.
- `restaurar`: descarga la URL presignada y restaura en la base destino.

Y dos modos auxiliares de red, pensados para VPCs **sin NAT gateway permanente**:

- `preparar_red`: crea (o reutiliza) un **NAT gateway efímero** con su Elastic IP y configura la ruta por defecto de la route table del runner, para que el runner de CodeBuild tenga salida a Internet y pueda registrarse en GitHub.
- `limpiar_red`: elimina la ruta por defecto, destruye los NAT gateways efímeros del scope y libera sus Elastic IPs al terminar el workflow.

Para una migración extremo a extremo, el workflow encadena ambos modos de base de datos en pasos separados con su propio `configure-aws-credentials`, lo que permite asumir roles distintos en origen y destino (multi-cuenta) o el mismo role en ambas fases (mono-cuenta). Los modos de red envuelven esa cadena: `preparar_red` corre **antes** de los jobs de CodeBuild (en un runner GitHub-hosted normal) y `limpiar_red` corre como job final con `if: always()`. El ejemplo en [example.md](example.md) implementa esta convención bajo la opción `completo` del `workflow_dispatch`.

---

## 📋 Requisitos ##

### Infraestructura y cuentas AWS ###

- **Dos cuentas AWS** si planeas extraer de una y restaurar en otra.
- **Un proyecto de AWS CodeBuild por cuenta configurado como GitHub Actions runner**, asociado a la VPC y subnets privadas del RDS y con su propio security group. Las instancias RDS son **privadas** (sin acceso público al endpoint), por lo que el runner debe tener acceso de red directo al endpoint.
- **Regla estática en el security group del RDS** que permita el puerto de la base de datos (3306 en MySQL/MariaDB, 5432 en PostgreSQL, o el `port` declarado en el secreto) desde el security group del runner de CodeBuild. La Action **no** crea, modifica ni elimina reglas de seguridad.
- **En PostgreSQL, un usuario de base de datos que pueda recrear el schema de la aplicación**: la Action trabaja sobre el schema que se llama igual que la base de datos, y `restaurar` lo elimina y lo vuelve a crear. El usuario del secreto de destino debe ser propietario de ese schema y tener permiso `CREATE` sobre la base de datos.
- **Recursos de red etiquetados para el NAT efímero** (solo si usas `preparar_red`/`limpiar_red`): las VPCs de los tenants no tienen NAT gateway permanente (coste fijo de ~35 $/mes), por lo que la Action crea y destruye uno por ejecución. La infraestructura base (creada por terraform, fuera de esta Action) debe exponer, etiquetados con `dbdt:scope=<network_scope>`:
  - La **route table de la subnet privada del runner**, con la tag `dbdt:role=runner-rt`.
  - La **subnet pública donde vivirá el NAT**, con la tag `dbdt:role=nat-subnet`.
- **Bucket S3** para los dumps: debe existir previamente y el rol asumido debe tener permisos para operar sobre él.
- **Roles IAM creados en cada cuenta**, con políticas necesarias para:
  - Acceder a Secrets Manager.
  - Ejecutar `s3:PutObject`, `s3:GetObject`, y `s3:CreatePresignedUrl`.
  - Ejecutar `sts:AssumeRole`.
  - Para los modos de red (`preparar_red`/`limpiar_red`), además: `ec2:DescribeRouteTables`, `ec2:DescribeSubnets`, `ec2:DescribeNatGateways`, `ec2:DescribeAddresses`, `ec2:AllocateAddress`, `ec2:ReleaseAddress`, `ec2:CreateNatGateway`, `ec2:DeleteNatGateway`, `ec2:CreateRoute`, `ec2:ReplaceRoute`, `ec2:DeleteRoute` y `ec2:CreateTags`.

> [!IMPORTANT]
> El rol OIDC ya **no** necesita los permisos `ec2:AuthorizeSecurityGroupIngress`, `ec2:RevokeSecurityGroupIngress`, `ec2:DescribeSecurityGroups` ni `rds:DescribeDBInstances` que requerían versiones anteriores de la Action.

Ejemplo de **ARN del rol** esperado:

~~~ruby
arn:aws:iam::<ACCOUNT_ID>:role/DBDumpRoleGH
~~~

El usuario o rol que ejecuta esta Action en GitHub debe contar con permisos para **asumir este rol** vía `sts:AssumeRole`.

### Runners ###

El job que use los modos `extraer` o `restaurar` debe:

- Ejecutarse en un **runner de CodeBuild dentro de la VPC del RDS**, usando la etiqueta del proyecto:

~~~yaml
runs-on: codebuild-<proyecto>-${{ github.run_id }}-${{ github.run_attempt }}
~~~

- Configurar credenciales AWS (por ejemplo, con `aws-actions/configure-aws-credentials`).

Los jobs que usen los modos `preparar_red` y `limpiar_red`, en cambio, se ejecutan en un **runner GitHub-hosted normal** (`runs-on: ubuntu-latest`): solo hablan con la API de AWS y no necesitan acceso a la VPC. De hecho, `preparar_red` **debe** correr antes que los jobs de CodeBuild, porque sin NAT el runner de CodeBuild no puede registrarse en GitHub.

En flujos multi-cuenta, el job de `extraer` debe correr en el runner de CodeBuild de la **cuenta origen** y el job de `restaurar` en el de la **cuenta destino** (un proyecto CodeBuild por cuenta), cada uno con su pareja de jobs `preparar_red`/`limpiar_red` sobre el `network_scope` de su cuenta.

### Dependencias ###

La Action instala sus dependencias automáticamente (`jq`, `gzip`, `curl`, `unzip` y AWS CLI v2), detectando el gestor de paquetes del runner: `apt-get` en Ubuntu (GitHub-hosted o imagen standard de CodeBuild) o `dnf` en Amazon Linux de CodeBuild. Si no encuentra ninguno de los dos, falla con un mensaje claro.

El **cliente de base de datos** no forma parte de esa instalación base: lo instala `entrypoint.sh` bajo demanda, solo en los modos que tocan la base de datos (`extraer` y `restaurar`), según el motor declarado en el secreto y solo si el runner no lo trae ya:

- **MySQL/MariaDB**: paquete `mysql-client` con `apt-get` o `mariadb105` con `dnf`.
- **PostgreSQL**: `psql`/`pg_dump` de la **misma versión mayor que el servidor** (paquete `postgresql-client-NN` del repositorio oficial PGDG con `apt-get`, o `postgresqlNN` con `dnf`). Si no se consigue esa versión se usa el cliente disponible en el runner: la Action **aborta** si es más antiguo que el servidor (`pg_dump` no puede volcarlo) y **avisa** si es más nuevo (el dump podría no restaurarse en un servidor de versión anterior).

---

## 🚀 Uso ##

### Referencia recomendada ###

Usa la tag flotante de la minor, que recibe los parches sin tener que abrir un PR por cada uno (ver «Despliegue»):

~~~yaml
uses: Griddo-infra/gha-grd-dbdt@v0.8
~~~

### Ejemplo mínimo ###

Un paso de extracción, después de asumir el rol de la cuenta origen:

~~~yaml
- name: Configurar AWS via OIDC para el Origen
  uses: aws-actions/configure-aws-credentials@v4
  with:
    role-to-assume: ${{ secrets.IAM_ROLE_STG }}
    aws-region: eu-south-2

- name: Volcado RDS
  id: dump
  uses: Griddo-infra/gha-grd-dbdt@v0.8
  with:
    mode: extraer
    secret_origin: ${{ secrets.SECRET_NAME_STG }}
    aws_region: eu-south-2
~~~

El workflow necesita los permisos `id-token: write` y `contents: read`.

### Ejemplo completo ###

En este [enlace](example.md) se encuentra un ejemplo completo del workflow tal y como se aplicaría en un repositorio real. Si los secretos del apartado «Configuración: variables y secretos» están configurados correctamente, funciona sin cambios.

| Origen | Destino | Modo workflow | Comentario                                                                         |
| ------ | ------- | ------------- | ---------------------------------------------------------------------------------- |
| `pro`  | N/A     | `extraer`     | Dump de Producción                                                                 |
| `stg`  | `dev`   | `completo`    | Mover datos de staging a desarrollo (encadena extraer + restaurar en un solo run)  |
| `dev`  | `stg`   | `restaurar`   | Restaurar dump dev en staging manualmente a partir de una URL presignada existente |

### Modo `extraer` ###

  1. Usa las credenciales del rol que el workflow ha asumido en la cuenta origen.
  2. Recupera las credenciales y detalles de conexión desde Secrets Manager, incluidos el motor (`engine`, por defecto `mysql`) y el puerto (`port`, por defecto 3306 en MySQL/MariaDB y 5432 en PostgreSQL). Si el motor declarado no está soportado, aborta.
  3. Exige que el secreto de origen tenga `s3_bucket`; si falta, aborta antes de conectarse a la base de datos.
  4. Comprueba la conectividad de red con el endpoint (test TCP al puerto de la base de datos, timeout 10s); si el runner no alcanza la base, aborta indicando que debe ejecutarse en un runner de CodeBuild dentro de la VPC.
  5. Instala el cliente de base de datos del motor si el runner no lo tiene (en PostgreSQL, de la misma versión mayor que el servidor).
  6. Genera el dump según el motor:
     - **MySQL/MariaDB**: `mysqldump` de la base de datos en **dos pasadas** sobre el mismo fichero. La primera vuelca la estructura y los datos de todas las tablas salvo `revisions`, `log_alerts`, `distributor_cache` y `distributor_cache_structured_data`; la segunda, con `--no-data`, añade al final **solo la estructura, sin datos**, de esas cuatro (las que existan en el origen: si falta alguna, se omite sin error). `migrations` **sí viaja con sus datos**.
     - **PostgreSQL**: `pg_dump` en SQL plano del **schema de la aplicación** (el que se llama igual que la base de datos; si no existe, aborta), sin propietarios ni privilegios (`--no-owner --no-privileges`) e incluyendo los `CREATE EXTENSION`. Las tablas `revisions`, `log_alerts`, `distributor_cache` y `distributor_cache_structured_data` viajan **solo con su estructura, sin datos**; `migrations` **sí viaja con sus datos**. El dump empieza con dos líneas de metadatos (`-- dbdt:engine=postgres` y `-- dbdt:schema=<nombre>`); la restauración lee de ahí el nombre del schema.
  7. Comprime el dump en Gzip.
  8. Sube el archivo al bucket S3 con el nombre `dump_<timestamp>.sql.gz`.
  9. Genera una URL pre-firmada (válida durante `ttl` segundos).
  10. Devuelve la URL en el output `presigned_url`.

### Modo `restaurar` ###

  1. Usa las credenciales del rol que el workflow ha asumido en la cuenta destino.
  2. Valida que el secreto de destino **no** corresponda a un entorno `*_pro` (si lo es, aborta).
  3. Valida que `presigned_url` no llegue vacía (si lo está, aborta antes de tocar la base de datos).
  4. Recupera credenciales y detalles de conexión del destino desde Secrets Manager, incluidos el motor (`engine`), el puerto (`port`) y `s3_bucket` si está presente. Si el motor declarado no está soportado, aborta.
  5. Descarga el dump desde la URL presignada y lo descomprime.
  6. **Verificación cruzada de motor**: detecta el tipo de dump por su cabecera y aborta, antes de conectarse a la base de datos, si el dump y el destino no son del mismo motor (un destino PostgreSQL solo acepta dumps reconocidos como de PostgreSQL; un destino MySQL/MariaDB rechaza los dumps de PostgreSQL).
  7. Comprueba la conectividad de red con el endpoint destino (test TCP al puerto de la base de datos, timeout 10s); si el runner no alcanza la base, aborta indicando que debe ejecutarse en un runner de CodeBuild dentro de la VPC.
  8. Instala el cliente de base de datos del motor si el runner no lo tiene (en PostgreSQL, de la misma versión mayor que el servidor).
  9. Solo en **PostgreSQL**, comprobaciones previas sobre el schema:
     - Determina el schema que trae el dump (metadato `-- dbdt:schema` o, en dumps hechos a mano, su primera sentencia `CREATE SCHEMA`); si no puede determinarlo, aborta. El schema de destino es el que se llama igual que la base de datos de destino.
     - Si el destino ya tiene su schema, **avisa** (sin abortar) de los roles distintos del que restaura que tienen permisos sobre él: esos `GRANT` se pierden al recrear el schema y hay que reaplicarlos después.
     - Si el destino **aún no tiene** su schema (base recién creada), no hay nada que respaldar ni preservar: se omiten el backup del paso 10 (no se exporta `backup_presigned_url`, aunque la exigencia de `s3_bucket` se mantiene) y el paso 11.
     - Si el schema del dump se llama distinto al de destino y el destino ya tiene un schema con el nombre que trae el dump, **aborta**: la restauración necesita ese nombre libre.
  10. 🛟 **Backup pre-restauración** (si `backup_before_restore=true`, valor por defecto):
      - Exige que el secreto de destino tenga `s3_bucket`; si falta, aborta **antes** de tocar la base de datos.
      - Genera un dump completo del destino y lo comprime con Gzip: `mysqldump` de la base de datos en MySQL/MariaDB, o `pg_dump` del schema de destino (con todas sus tablas y datos) en PostgreSQL. En ambos casos es restaurable con la propia Action.
      - Lo sube al bucket S3 del destino con el nombre `backup_pre_restore_<timestamp>.sql.gz`.
      - Genera una URL pre-firmada del backup y la expone en el output `backup_presigned_url`.
  11. Extrae del destino los valores a preservar: `domain_url` por `domain_slug` de la tabla `domains`, y credenciales (`email`, `password`) del usuario `Administrator` y de los usuarios marcados como `bot`.
  12. Restaura el dump del origen según el motor:
      - **MySQL/MariaDB**: aplica el dump sobre la base destino y, a continuación, reaplica las sentencias preservadas en el paso 11 (sobrescribiendo lo que el dump pudiera haber traído). Las tablas que trae el dump se recrean con el esquema del origen (las que viajan sin datos quedan **vacías**); las tablas que solo existían en el destino se conservan.
      - **PostgreSQL**: restauración **atómica en una única transacción** (`psql --single-transaction` con `ON_ERROR_STOP` y `lock_timeout` de 120s): `DROP SCHEMA <destino> CASCADE` → carga del dump → `ALTER SCHEMA ... RENAME` si el schema del origen se llama distinto al de destino (p. ej. `web_pro` → `web_pre`) → reaplicación de los valores preservados en el paso 11. Si algo falla, la transacción se revierte y el destino queda intacto. El destino queda como **copia exacta** del schema del origen: las tablas que solo existían en el destino desaparecen.

### Diferencias de comportamiento por motor ###

| Aspecto                                         | MySQL / MariaDB                                       | PostgreSQL                                                   |
| ----------------------------------------------- | ----------------------------------------------------- | ------------------------------------------------------------ |
| Qué se vuelca                                   | La base de datos (`mysqldump`)                        | El schema llamado igual que la base de datos (`pg_dump`)     |
| `revisions`, `log_alerts`, `distributor_cache*` | Viaja su estructura, sin datos                        | Viaja su estructura, sin datos                               |
| `migrations`                                    | Viaja con sus datos                                   | Viaja con sus datos                                          |
| Restauración                                    | Aplica el dump y después los valores preservados      | Reemplaza el schema entero en una única transacción          |
| Tablas que solo existían en el destino          | Se conservan                                          | Desaparecen: el destino queda como copia exacta del origen   |
| Nombre distinto en origen y destino             | Indiferente (el dump no lleva el nombre de la base)   | El schema se renombra al de destino dentro de la transacción |
| Si la restauración falla a mitad                | El destino puede quedar a medias (recurrir al backup) | El destino queda intacto                                     |
| Puerto por defecto                              | `3306`                                                | `5432`                                                       |

`migrations` viaja con sus datos en ambos motores de forma deliberada: el historial de migraciones debe corresponder al esquema restaurado. Si el destino conservara el suyo, la API de Griddo, al arrancar tras una restauración, daría por aplicadas migraciones que el esquema del origen no tiene, o intentaría repetir otras que sí tiene.

> [!WARNING]
> **Las tablas que viajan sin datos quedan vacías en el destino**: tras restaurar un dump generado con `extraer`, las tablas `revisions`, `log_alerts`, `distributor_cache` y `distributor_cache_structured_data` que existan en el origen tienen su estructura y ninguna fila, también en MySQL/MariaDB (donde versiones anteriores de la Action no las incluían en el dump y el destino conservaba las suyas, igual que su propia `migrations`). El backup pre-restauración (`backup_before_restore=true`, valor por defecto) es un dump completo del destino y conserva esos datos.

### Modo `preparar_red` ###

Corre en un runner GitHub-hosted (`ubuntu-latest`), **antes** de los jobs de CodeBuild, con las credenciales de la cuenta cuya red hay que preparar. Es **idempotente**: puede relanzarse sin crear recursos duplicados.

  1. Descubre por tags (`dbdt:scope=<network_scope>`) la route table del runner (`dbdt:role=runner-rt`) y la subnet pública para el NAT (`dbdt:role=nat-subnet`). Si falta alguna, aborta indicando que hay que desplegar primero la infraestructura base (terraform).
  2. Busca un NAT gateway ya gestionado (`dbdt:managed=true`) para ese scope en estado `pending`/`available`; si existe, lo **reutiliza**.
  3. Si no existe, reserva una Elastic IP y crea el NAT gateway en la subnet pública, ambos etiquetados con `dbdt:managed=true` y `dbdt:scope=<network_scope>`.
  4. Espera a que el NAT gateway esté disponible (~2 minutos).
  5. Crea la ruta por defecto `0.0.0.0/0 → NAT` en la route table del runner (o la reemplaza si ya existía).
  6. Devuelve el ID del NAT en el output `nat_gateway_id`.

### Modo `limpiar_red` ###

Corre en un runner GitHub-hosted (`ubuntu-latest`) como **job final con `if: always()`**, para que el NAT efímero se destruya aunque los jobs anteriores fallen. Es idempotente y tolerante a la ausencia de recursos (no falla si no hay nada que limpiar).

  1. Localiza la route table del runner por tags y elimina su ruta por defecto `0.0.0.0/0` (si existe).
  2. Elimina **todos** los NAT gateways etiquetados con `dbdt:managed=true` y `dbdt:scope=<network_scope>` y espera a que su borrado termine (~1-2 minutos).
  3. Libera las Elastic IPs etiquetadas con ese scope, reintentando hasta 6 veces mientras sigan asociadas.

### Convención `completo` (a nivel de workflow) ###

La Action en sí no expone un modo `completo`: para una migración extremo a extremo el workflow encadena los cuatro modos en **jobs separados**, cada uno con su propio `configure-aws-credentials`. La orquestación típica es:

  1. Los jobs `preparar-red-*` corren en runners GitHub-hosted (`ubuntu-latest`), uno por cuenta implicada, y ejecutan `preparar_red` con el `network_scope` de cada red para levantar el NAT efímero.
  2. El job `extraer` corre en el runner de CodeBuild de la cuenta **origen** (necesita su `preparar-red`), asume su role y ejecuta `extraer`. Guarda la URL presignada en un artefacto.
  3. El job `restaurar` corre en el runner de CodeBuild de la cuenta **destino** (necesita su `preparar-red` y el job `extraer`), asume su role y ejecuta `restaurar` con la URL presignada del artefacto.
  4. Un job final `limpiar-red` con `if: always()` ejecuta `limpiar_red` por cada scope preparado, destruyendo los NAT efímeros aunque los jobs anteriores hayan fallado.

Se recomienda además un `concurrency group` a nivel de workflow para evitar ejecuciones simultáneas que compitan por la misma red. Si origen y destino están en la misma cuenta, ambos jobs de base de datos usan el mismo proyecto CodeBuild y el mismo role. Si están en cuentas distintas, cada job corre en el runner de su cuenta y obtiene su propio token OIDC para el role correspondiente. El [example.md](example.md) muestra cómo exponer esta opción al usuario bajo la entrada `completo` del `workflow_dispatch`.

> [!TIP]
> Usa entornos aislados o cuentas dedicadas para operaciones de restauración y validación de integridad.

---

## ⚙️ Configuración: variables y secretos ##

### Entradas de la Action ###

| Nombre                  | Requerido   | Descripción                                                                                                                  |
| ----------------------- | ----------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `mode`                  |    ✅ Sí    | Modo de operación: `extraer`, `restaurar`, `preparar_red` o `limpiar_red`.                                                   |
| `secret_origin`         | Condicional | Nombre del secreto de origen (obligatorio en `extraer`).                                                                     |
| `secret_dest`           | Condicional | Nombre del secreto de destino (obligatorio en `restaurar`).                                                                  |
| `presigned_url`         | Condicional | URL presignada del dump a restaurar (obligatorio en `restaurar`).                                                            |
| `ttl`                   | Opcional    | Tiempo en segundos de validez de la URL pre-firmada (por defecto `7200`).                                                    |
| `backup_before_restore` | Opcional    | Si `true`, antes de restaurar genera un backup completo del destino, lo sube a S3 y expone su URL presignada. Default `true`. Solo aplica en `restaurar`. |
| `network_scope`         | Condicional | Identificador de la red del runner: valor de la tag `dbdt:scope` de los recursos de red. Obligatorio en `preparar_red` y `limpiar_red`. |
| `aws_region`            |    ✅ Sí    | Región AWS donde residen los recursos.                                                                                       |

### Salidas de la Action ###

| Nombre                 | Modo         | Descripción                                                                                                          |
| ---------------------- | ------------ | -------------------------------------------------------------------------------------------------------------------- |
| `presigned_url`        | extraer      | URL pre-firmada del dump recién subido a S3 (válida durante `ttl` segundos).                                         |
| `backup_presigned_url` | restaurar    | URL pre-firmada del backup pre-restauración del destino. Solo se exporta cuando `backup_before_restore=true`.        |
| `nat_gateway_id`       | preparar_red | ID del NAT gateway efímero creado o reutilizado para el `network_scope` indicado.                                    |

> [!WARNING]
> **Las URLs pre-firmadas no pueden viajar como output de job**: contienen las credenciales de la sesión OIDC (enmascaradas en logs), y GitHub descarta silenciosamente cualquier output de job que contenga un secreto (`Skip output ... since it may contain secret`). Dentro del mismo job (`steps.<id>.outputs.*`) funcionan sin problema; **entre jobs deben pasarse como artefacto** (ver [example.md](example.md)).

### Combinaciones requeridas por modo ###

| Modo         | secret_origin | secret_dest | presigned_url | ttl      | backup_before_restore     | network_scope |
| ------------ | ------------- | ----------- | ------------- | -------- | ------------------------- | ------------- |
| extraer      |      ✅       |             |               | opcional |                           |               |
| restaurar    |               |     ✅      |      ✅       | opcional | opcional (default `true`) |               |
| preparar_red |               |             |               |          |                           |      ✅       |
| limpiar_red  |               |             |               |          |                           |      ✅       |

### Secretos del repositorio que usa la Action ###

El repositorio desde el que se ejecute la Action debe tener configurados los siguientes secretos por cada entorno disponible: `IAM_ROLE_<ENTORNO>`, `SECRET_NAME_<ENTORNO>` y, si se usan los modos de red, `NETWORK_SCOPE_<ENTORNO>`. A continuación, un ejemplo con tres entornos:

| Entorno      | Secreto             | Descripción                                                       |
| ------------ | ------------------- | ----------------------------------------------------------------- |
| PRO          | `SECRET_NAME_PRO`   | Nombre del secreto de AWS Secrets Manager para usar               |
|              | `IAM_ROLE_PRO`      | ARN completo del role a asumir en este entorno                    |
|              | `NETWORK_SCOPE_PRO` | Valor de la tag `dbdt:scope` de la red del runner de este entorno |
| STG          | `SECRET_NAME_STG`   | Nombre del secreto de AWS Secrets Manager para usar               |
|              | `IAM_ROLE_STG`      | ARN completo del role a asumir en este entorno                    |
|              | `NETWORK_SCOPE_STG` | Valor de la tag `dbdt:scope` de la red del runner de este entorno |
| DEV          | `SECRET_NAME_DEV`   | Nombre del secreto de AWS Secrets Manager para usar               |
|              | `IAM_ROLE_DEV`      | ARN completo del role a asumir en este entorno                    |
|              | `NETWORK_SCOPE_DEV` | Valor de la tag `dbdt:scope` de la red del runner de este entorno |

### Secretos en AWS Secrets Manager ###

Cada base de datos requiere un secreto con este **formato JSON**:

~~~json
{
  "endpoint": "mi-base.abcdefghijk.us-west-2.rds.amazonaws.com",
  "username": "admin",
  "password": "supersecreto",
  "database": "nombre_base",
  "engine": "mysql",
  "port": 3306,
  "db_instance_identifier": "mi-base-id",
  "s3_bucket": "mi-bucket-s3"
}
~~~

| Campo                    | Descripción                                                                                          |
| ------------------------ | ---------------------------------------------------------------------------------------------------- |
| `endpoint`               | Endpoint DNS de la base RDS                                                                          |
| `username`               | Usuario con permisos de lectura y escritura                                                          |
| `password`               | Contraseña del usuario                                                                               |
| `database`               | Nombre de la base de datos                                                                           |
| `engine`                 | **Opcional**. Motor de la base de datos: `mysql` (valor por defecto si falta) o `postgres`           |
| `port`                   | **Opcional**. Puerto de la base de datos. Por defecto `3306` en MySQL/MariaDB y `5432` en PostgreSQL |
| `db_instance_identifier` | **Ya no es necesario**: la Action no lo lee. Puede conservarse en el secreto por compatibilidad      |
| `s3_bucket`              | Bucket S3 donde se suben el dump (origen) y el backup pre-restauración (destino)                     |

Sobre el campo `engine`:

- Admite los nombres de motor de RDS, sin distinguir mayúsculas: `mysql`, `mariadb` y `aurora-mysql` se tratan como **MySQL/MariaDB**; `postgres`, `postgresql` y `aurora-postgresql` como **PostgreSQL**. Cualquier otro valor aborta la ejecución.
- Si el secreto no lo trae se asume `mysql`: los secretos anteriores al soporte de PostgreSQL no necesitan cambios.
- El terraform de la infraestructura base (fuera de esta Action) rellena `engine` y `port` automáticamente a partir de la instancia RDS.

En **PostgreSQL**, la Action trabaja sobre el **schema de la aplicación**, que es el que se llama igual que la base de datos (`database`): así lo crea la API de Griddo. Ejemplo de secreto:

~~~json
{
  "endpoint": "mi-base.abcdefghijk.eu-south-2.rds.amazonaws.com",
  "username": "admin",
  "password": "supersecreto",
  "database": "nombre_base",
  "engine": "postgres",
  "port": 5432,
  "s3_bucket": "mi-bucket-s3"
}
~~~

El secreto de origen **debe** incluir `s3_bucket` (sin él `extraer` aborta); el de destino lo necesita cuando `backup_before_restore=true`.

---

## 🚢 Despliegue ##

La Action se publica con tags de git. No hay nada que desplegar en AWS desde este repo.

- **Tags exactas por release** (ej. `v0.7.0`, `v0.7.1`): apuntan a un commit concreto y son inmutables. Úsalas si necesitas reproducibilidad estricta.
- **Tags flotantes por minor** (ej. `v0.7`): apuntan al último patch publicado dentro de ese minor. Úsalas en los workflows de los clientes para recibir parches automáticamente sin tener que abrir un PR por cada bump.

### Mantenimiento de tags flotantes ###

Cuando se publica una nueva versión patch (por ejemplo `v0.7.1`), hay que **mover la tag flotante** correspondiente al commit del nuevo release, desde el repo de la Action:

~~~bash
# desde el repo del action
git tag -f v0.7 v0.7.1
git push -f origin v0.7
~~~

Al crear una nueva versión minor (por ejemplo `v0.8.0`), se crea una nueva tag flotante:

~~~bash
git tag v0.8 v0.8.0
git push origin v0.8
~~~

> [!WARNING]
> Las tags flotantes se mueven con `--force`; las tags exactas (`vX.Y.Z`) **nunca** deben moverse.

> [!NOTE]
> Una regla del repo reserva crear, mover y borrar tags a los administradores de la organización.

---

## 🗂️ Estructura del repositorio ##

- `action.yml` → contrato público de la Action: entradas, salidas y pasos.
- `entrypoint.sh` → la lógica de los cuatro modos.
- `CHANGELOG.md` → registro de cambios.
- `.github/README.md` y `.github/banner.png` → este documento y su cabecera.
- `.github/example.md` → ejemplo de workflow que usa la Action, con la orquestación multi-cuenta.
- `.github/SECURITY.md` → política de seguridad.
- `.github/CODEOWNERS` y `.github/PULL_REQUEST_TEMPLATE.md` → propietarios del código y plantilla de PR.
- `CLAUDE.md` y `.claude/agents/` → contexto y sub-agentes para Claude Code.

---

## 🛠️ Operación y resolución de problemas ##

### `restaurar` aborta porque `presigned_url` está vacía ###

GitHub descarta los outputs de job que contienen secretos, y la URL pre-firmada incluye credenciales. Pásala entre jobs como artefacto (ver [example.md](example.md)).

### No hay conectividad con el endpoint de la base de datos ###

El job tiene que ejecutarse en un runner de CodeBuild dentro de la VPC del RDS, y el security group del RDS debe permitir el puerto de la base de datos (3306 en MySQL/MariaDB, 5432 en PostgreSQL, o el `port` del secreto) desde el security group del runner. El mensaje de error indica el `endpoint:puerto` que se ha probado.

### La Action aborta con «motor no soportado en el secreto» ###

El campo `engine` del secreto tiene un valor que la Action no reconoce. Los valores admitidos están en «Secretos en AWS Secrets Manager»; si el campo falta se asume `mysql`.

### `restaurar` aborta porque el dump y el destino son de motores distintos ###

Origen y destino deben usar el mismo motor de base de datos. Revisa el campo `engine` del secreto de destino (si falta se asume `mysql`) y que la URL presignada corresponde al dump que quieres restaurar. Un destino PostgreSQL solo acepta dumps de `pg_dump` en SQL plano.

### `extraer` aborta en PostgreSQL porque la base de datos no tiene el schema ###

La Action vuelca el schema que se llama igual que la base de datos (campo `database` del secreto). Si la base no tiene un schema con ese nombre, no hay nada que volcar: revisa el campo `database`.

### `restaurar` no puede determinar el schema que contiene el dump (PostgreSQL) ###

La Action lee el nombre del schema del metadato `-- dbdt:schema=<nombre>`, que debe estar en las primeras 20 líneas del dump, o, si falta, de su primera sentencia `CREATE SCHEMA`. Los dumps generados con `extraer` siempre llevan el metadato; un dump hecho a mano debe incluir una de las dos cosas.

### `restaurar` aborta porque el destino ya tiene un schema con el nombre que trae el dump (PostgreSQL) ###

Cuando el schema del origen se llama distinto al de destino, la restauración carga el dump con su nombre original y después lo renombra al de destino, por lo que ese nombre tiene que estar libre en la base de datos de destino.

### `restaurar` avisa de roles que perderán sus permisos (PostgreSQL) ###

Es un aviso, no un error: la restauración recrea el schema de destino y los `GRANT` de otros roles sobre él no sobreviven. El aviso lista los roles afectados; reaplica sus `GRANT` después de la restauración.

### El cliente PostgreSQL no es de la misma versión que el servidor ###

La Action intenta instalar `psql`/`pg_dump` de la misma versión mayor que el servidor. Si no lo consigue usa el cliente disponible en el runner: si es **más antiguo** que el servidor, aborta (`pg_dump` no puede volcarlo); si es **más nuevo**, solo avisa de que el dump puede no restaurarse en un servidor de versión anterior. Revisa en el log por qué falló la instalación del paquete (`postgresql-client-NN` con `apt-get`, `postgresqlNN` con `dnf`) o usa una imagen de runner que ya traiga ese cliente.

### `preparar_red` no encuentra la route table o la subnet del NAT ###

Faltan los recursos etiquetados con `dbdt:scope=<network_scope>` (`dbdt:role=runner-rt` y `dbdt:role=nat-subnet`). Despliega primero la infraestructura base (terraform).

### El NAT efímero se ha quedado vivo ###

Si el workflow se cancela y el job de limpieza no llega a ejecutarse, el NAT sigue facturando hasta que alguien lo borre. Relanza `limpiar_red` con el mismo `network_scope` o localiza los recursos por las tags `dbdt:managed=true` y `dbdt:scope` y elimínalos a mano.

### `limpiar_red` avisa de una Elastic IP sin liberar ###

Tras borrarse el NAT, la asociación de la Elastic IP tarda unos segundos en soltarse. La Action lo reintenta 6 veces con 10 segundos de espera; si aun así no lo consigue, avisa para revisarla a mano.

### `apt-get update` falla ###

La instalación es tolerante a fallos transitorios de los mirrors: `apt-get update` se reintenta hasta 3 veces y, si no se recupera, se instala con los índices disponibles.

---

## 🔒 Consideraciones de seguridad ##

La política de seguridad del repo está en [SECURITY.md](SECURITY.md).

- ✅ **No se permiten restauraciones en entornos de producción** (`*_pro`), están bloqueadas por defecto.
- ✅ **Red de seguridad antes de restaurar**: por defecto (`backup_before_restore=true`) se genera y sube a S3 un backup completo del destino **antes** de aplicar el dump, y se expone en el output `backup_presigned_url` para una eventual reversión. Incluye los datos de las tablas que el dump del origen trae sin datos y que la restauración deja vacías. Si el secreto de destino no tiene `s3_bucket`, la Action **aborta antes de tocar la base de datos**.
- ✅ Se **preservan automáticamente** valores críticos del destino que no deben ser sobreescritos por el dump del origen: `domain_url` por `domain_slug` y credenciales (`email`, `password`) de `Administrator` y de los usuarios `bot`. Funciona igual en MySQL/MariaDB y en PostgreSQL.
- ✅ **Verificación cruzada de motor**: antes de conectarse al destino se comprueba que el dump y la base de destino son del mismo motor; si no coinciden, la Action aborta sin tocar nada.
- ✅ **Restauración atómica en PostgreSQL**: el reemplazo del schema, la carga del dump, el renombrado y la reaplicación de los valores preservados ocurren en una única transacción; si algo falla, el destino queda exactamente como estaba.
- ✅ El **acceso mediante OIDC** está limitado a los repositorios configurados.
- ✅ Se usa un **bucket S3 dedicado** a estos backups en la cuenta de origen, con ciclo de vida de objetos.
- ✅ El **rol asumido en AWS tiene limitaciones** sobre lo que puede hacer y a lo que puede acceder dentro de la cuenta.
- ✅ **No se almacenan credenciales** en código fuente.
- ✅ Los **secretos del repositorio no se exponen** en la salida de la Action ni en los logs.
- ✅ **Los volcados quedan en S3** solo durante el tiempo definido por el TTL y **máximo por 24 horas**.
- ✅ **La Action no modifica security groups**: las instancias RDS son privadas y el acceso de red es responsabilidad de la infraestructura (runner de CodeBuild asociado a las subnets privadas de la VPC + regla estática del puerto de la base de datos, 3306 o 5432 según el motor, desde el security group del runner). No existen reglas dinámicas que puedan quedar residuales.
- ✅ **Comprobación previa de conectividad**: antes de tocar la base de datos se verifica el acceso TCP al endpoint (puerto del motor: 3306 en MySQL/MariaDB, 5432 en PostgreSQL, o el `port` del secreto) y se aborta con un mensaje claro si el runner no tiene conectividad.
- ✅ **NAT efímero, no permanente**: las VPCs no necesitan un NAT gateway fijo (~35 $/mes); la Action lo crea y destruye por ejecución (coste aproximado de 0,05-0,10 $ por NAT y ejecución, al facturarse por hora; coste fijo mensual ≈ 0). Todos los recursos que crea (NAT gateway y Elastic IP) quedan etiquetados con `dbdt:managed=true` y `dbdt:scope=<network_scope>`, de forma que son identificables y `limpiar_red` solo borra lo que la Action gestiona.
- ✅ Los ficheros locales se eliminan y los runners son efímeros.

> [!WARNING]
> **En PostgreSQL la restauración reemplaza el schema entero**: las tablas que solo existían en el destino desaparecen, y los `GRANT` de otros roles sobre el schema se pierden (la Action avisa de qué roles son para reaplicarlos después). El backup pre-restauración permite revertir.

> [!WARNING]
> **Riesgo conocido del NAT efímero**: si el workflow se cancela y el job de limpieza no llega a ejecutarse, el NAT queda vivo (y facturando) hasta que alguien lo borre. Mitígalo ejecutando `limpiar_red` en un job final con `if: always()`; en el peor caso, las tags `dbdt:*` permiten localizar y eliminar los recursos huérfanos a mano (o relanzando `limpiar_red`).

---

## 📬 Contacto y responsables ##

- **Responsable:** Equipo de Infra de Griddo.
- **Dudas o fallos:** abre una issue en este repo.
- **Vulnerabilidades:** no abras una issue pública; sigue lo que indica [SECURITY.md](SECURITY.md).

---

## 📝 Historial de cambios ##

- [`CHANGELOG.md`](../CHANGELOG.md), en formato Keep a Changelog.
- [Releases publicadas](https://github.com/Griddo-infra/gha-grd-dbdt/releases).

---

## 👤 Autor ##

- ✍️ Equipo de Infra Griddo (OJRR) - Con asistencia de Claude
- 📅 Última actualización: Diciembre 2026
