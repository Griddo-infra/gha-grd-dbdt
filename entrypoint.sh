#!/usr/bin/env bash
# Requiere: awscli, jq, gzip, curl. El cliente de base de datos (mysql/mysqldump o
# psql/pg_dump) se instala bajo demanda según el motor declarado en el secreto.
set -euo pipefail
if [[ "${DEBUG:-0}" == "1" ]]; then set -x; fi
export AWS_PAGER=""
_CLEANED_UP=0

print_usage() {
  echo "Uso:"
  echo "  $0 extraer <SECRETO_ORIGEN> [<TTL_SEGUNDOS>]"
  echo "  $0 restaurar <SECRETO_DESTINO> <URL_PRESIGNED> [<BACKUP_BEFORE_RESTORE>] [<TTL_SEGUNDOS>]"
  echo "  $0 preparar_red <NETWORK_SCOPE>"
  echo "  $0 limpiar_red <NETWORK_SCOPE>"
  exit 1
}

if [[ $# -lt 2 ]]; then
  print_usage
fi

MODE=$1
TMP_DIR=$(mktemp -d)
DUMP_FILE="$TMP_DIR/dump.sql"
DUMP_FILE_GZ="$DUMP_FILE.gz"
BACKUP_FILE="$TMP_DIR/backup.sql"
BACKUP_FILE_GZ="$BACKUP_FILE.gz"

trap clean_up EXIT

clean_up() {
  if [[ $_CLEANED_UP -eq 1 ]]; then
      return
  fi
  _CLEANED_UP=1
  if [[ -f "$DUMP_FILE" ]]; then rm -f "$DUMP_FILE"; fi
  if [[ -f "$DUMP_FILE_GZ" ]]; then rm -f "$DUMP_FILE_GZ"; fi
  if [[ -f "$BACKUP_FILE" ]]; then rm -f "$BACKUP_FILE"; fi
  if [[ -f "$BACKUP_FILE_GZ" ]]; then rm -f "$BACKUP_FILE_GZ"; fi
  rm -rf "$TMP_DIR"
}

# Tablas voluminosas o regenerables cuyos DATOS no viajan en el dump del origen, en
# ningún motor. Su ESTRUCTURA sí viaja, para que en el destino todas las tablas
# tengan el esquema del origen:
#   - MySQL: segundo mysqldump con --no-data, añadido al final del dump.
#   - PostgreSQL: --exclude-table-data.
# `migrations` NO está en la lista: viaja con sus datos, porque el historial de
# migraciones tiene que corresponder al esquema restaurado. Si el destino conservara
# el suyo, la API daría por aplicadas migraciones que el esquema del origen no tiene
# (o intentaría repetir otras que sí tiene).
DATALESS_TABLES=(revisions log_alerts distributor_cache distributor_cache_structured_data)

SUDO=""
if [[ ${EUID:-$(id -u)} -ne 0 ]] && command -v sudo >/dev/null 2>&1; then SUDO="sudo"; fi

get_secret() {
  local secret_name=$1
  aws secretsmanager get-secret-value --secret-id "$secret_name" --query SecretString --output text
}

# Normaliza el motor declarado en el secreto (admite los nombres de engine de RDS).
normalize_engine() {
  local raw
  raw=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
  case "$raw" in
    ""|mysql|mariadb|aurora-mysql) echo "mysql" ;;
    postgres|postgresql|aurora-postgresql) echo "postgres" ;;
    *) return 1 ;;
  esac
}

# Lee el secreto y deja la conexión en las variables globales DB_*.
# Campos: endpoint, username, password, database, s3_bucket y, opcionales,
# engine (mysql por defecto | postgres) y port (3306 / 5432 por defecto).
load_db_secret() {
  local secret_json raw_engine
  secret_json=$(get_secret "$1")
  DB_HOST=$(jq -r '.endpoint' <<<"$secret_json")
  DB_USER=$(jq -r '.username' <<<"$secret_json")
  DB_PASS=$(jq -r '.password' <<<"$secret_json")
  DB_NAME=$(jq -r '.database' <<<"$secret_json")
  DB_BUCKET=$(jq -r '.s3_bucket // empty' <<<"$secret_json")
  raw_engine=$(jq -r '.engine // empty' <<<"$secret_json")
  if ! DB_ENGINE=$(normalize_engine "$raw_engine"); then
    echo "❌ ERROR: motor no soportado en el secreto: '$raw_engine' (valores válidos: mysql, postgres)."
    exit 1
  fi
  DB_PORT=$(jq -r '.port // empty' <<<"$secret_json")
  if [[ -z "$DB_PORT" ]]; then
    if [[ "$DB_ENGINE" == "postgres" ]]; then DB_PORT=5432; else DB_PORT=3306; fi
  fi
  if [[ "$DB_ENGINE" == "postgres" ]]; then
    # libpq toma la conexión del entorno: la contraseña no viaja en la línea de comandos
    export PGHOST="$DB_HOST" PGPORT="$DB_PORT" PGUSER="$DB_USER" PGPASSWORD="$DB_PASS" PGDATABASE="$DB_NAME"
    export PGCONNECT_TIMEOUT=15
  fi
}

modo_preparar_red() {
  local SCOPE=$1

  echo ""
  echo "══════════════════════════════════════════════════════════"
  echo "🌐 FASE: PREPARAR RED (scope: $SCOPE)"
  echo "══════════════════════════════════════════════════════════"

  echo "🔍 Descubriendo recursos de red por tags (dbdt:scope=$SCOPE)..."
  RT_ID=$(aws ec2 describe-route-tables \
    --filters "Name=tag:dbdt:role,Values=runner-rt" "Name=tag:dbdt:scope,Values=$SCOPE" \
    --query 'RouteTables[0].RouteTableId' --output text)
  NAT_SUBNET_ID=$(aws ec2 describe-subnets \
    --filters "Name=tag:dbdt:role,Values=nat-subnet" "Name=tag:dbdt:scope,Values=$SCOPE" \
    --query 'Subnets[0].SubnetId' --output text)
  if [[ -z "$RT_ID" || "$RT_ID" == "None" || -z "$NAT_SUBNET_ID" || "$NAT_SUBNET_ID" == "None" ]]; then
    echo "❌ ERROR: No se encontraron la route table (dbdt:role=runner-rt) y/o la subnet del NAT (dbdt:role=nat-subnet) para el scope '$SCOPE'."
    echo "   Despliega primero la infraestructura base (terraform) de este tenant."
    exit 1
  fi
  echo "   • Route table del runner: $RT_ID"
  echo "   • Subnet pública para el NAT: $NAT_SUBNET_ID"

  NAT_ID=$(aws ec2 describe-nat-gateways \
    --filter "Name=tag:dbdt:managed,Values=true" "Name=tag:dbdt:scope,Values=$SCOPE" "Name=state,Values=pending,available" \
    --query 'NatGateways[0].NatGatewayId' --output text)

  if [[ -n "$NAT_ID" && "$NAT_ID" != "None" ]]; then
    echo "ℹ️  Reutilizando NAT gateway existente: $NAT_ID"
  else
    echo "📡 Reservando Elastic IP..."
    ALLOC_ID=$(aws ec2 allocate-address --domain vpc \
      --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=Name,Value=dbdt-$SCOPE},{Key=dbdt:managed,Value=true},{Key=dbdt:scope,Value=$SCOPE}]" \
      --query 'AllocationId' --output text)
    echo "   • Allocation ID: $ALLOC_ID"
    echo "🚧 Creando NAT gateway..."
    NAT_ID=$(aws ec2 create-nat-gateway --subnet-id "$NAT_SUBNET_ID" --allocation-id "$ALLOC_ID" \
      --tag-specifications "ResourceType=natgateway,Tags=[{Key=Name,Value=dbdt-$SCOPE},{Key=dbdt:managed,Value=true},{Key=dbdt:scope,Value=$SCOPE}]" \
      --query 'NatGateway.NatGatewayId' --output text)
    echo "   • NAT gateway: $NAT_ID"
  fi

  echo "⏳ Esperando a que el NAT gateway esté disponible (~2 min)..."
  aws ec2 wait nat-gateway-available --nat-gateway-ids "$NAT_ID"
  echo "✅ NAT gateway disponible"

  echo "🛣️  Configurando ruta por defecto 0.0.0.0/0 → $NAT_ID..."
  if ! aws ec2 create-route --route-table-id "$RT_ID" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$NAT_ID" --output text >/dev/null 2>&1; then
    aws ec2 replace-route --route-table-id "$RT_ID" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$NAT_ID" --output text >/dev/null
    echo "   • Ruta existente reemplazada"
  else
    echo "   • Ruta creada"
  fi

  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "nat_gateway_id=$NAT_ID" >> "$GITHUB_OUTPUT"
  fi
  echo "══════════════════════════════════════════════════════════"
  echo "✅ FASE PREPARAR RED COMPLETADA"
  echo "══════════════════════════════════════════════════════════"
}

modo_limpiar_red() {
  local SCOPE=$1

  echo ""
  echo "══════════════════════════════════════════════════════════"
  echo "🧹 FASE: LIMPIAR RED (scope: $SCOPE)"
  echo "══════════════════════════════════════════════════════════"

  RT_ID=$(aws ec2 describe-route-tables \
    --filters "Name=tag:dbdt:role,Values=runner-rt" "Name=tag:dbdt:scope,Values=$SCOPE" \
    --query 'RouteTables[0].RouteTableId' --output text)
  if [[ -n "$RT_ID" && "$RT_ID" != "None" ]]; then
    echo "🛣️  Eliminando ruta por defecto de $RT_ID..."
    if aws ec2 delete-route --route-table-id "$RT_ID" --destination-cidr-block 0.0.0.0/0 --output text >/dev/null 2>&1; then
      echo "   • Ruta eliminada"
    else
      echo "   • No había ruta por defecto (nada que eliminar)"
    fi
  else
    echo "ℹ️  No se encontró route table con scope '$SCOPE'"
  fi

  NAT_IDS=$(aws ec2 describe-nat-gateways \
    --filter "Name=tag:dbdt:managed,Values=true" "Name=tag:dbdt:scope,Values=$SCOPE" "Name=state,Values=pending,available" \
    --query 'NatGateways[].NatGatewayId' --output text)
  if [[ -n "$NAT_IDS" ]]; then
    for nat in $NAT_IDS; do
      echo "🗑️  Eliminando NAT gateway $nat..."
      aws ec2 delete-nat-gateway --nat-gateway-id "$nat" --output text >/dev/null
    done
    echo "⏳ Esperando el borrado de los NAT gateways (~1-2 min)..."
    # shellcheck disable=SC2086
    aws ec2 wait nat-gateway-deleted --nat-gateway-ids $NAT_IDS
    echo "✅ NAT gateways eliminados"
  else
    echo "ℹ️  No hay NAT gateways gestionados con scope '$SCOPE'"
  fi

  # Ojo: tras borrarse el NAT, la asociación de la EIP tarda unos segundos
  # más en soltarse — por eso se reintenta en lugar de filtrar por AssociationId.
  ALLOC_IDS=$(aws ec2 describe-addresses \
    --filters "Name=tag:dbdt:managed,Values=true" "Name=tag:dbdt:scope,Values=$SCOPE" \
    --query 'Addresses[].AllocationId' --output text)
  if [[ -n "$ALLOC_IDS" ]]; then
    for alloc in $ALLOC_IDS; do
      echo "📡 Liberando Elastic IP $alloc..."
      LIBERADA=0
      for intento in 1 2 3 4 5 6; do
        if aws ec2 release-address --allocation-id "$alloc" --output text >/dev/null 2>&1; then
          LIBERADA=1
          break
        fi
        echo "   • Aún asociada, reintentando en 10s (intento $intento/6)..."
        sleep 10
      done
      if [[ $LIBERADA -eq 1 ]]; then
        echo "   • Liberada"
      else
        echo "⚠️  No se pudo liberar $alloc tras 6 intentos — revísala manualmente"
      fi
    done
  else
    echo "ℹ️  No hay Elastic IPs gestionadas con scope '$SCOPE'"
  fi

  echo "══════════════════════════════════════════════════════════"
  echo "✅ FASE LIMPIAR RED COMPLETADA"
  echo "══════════════════════════════════════════════════════════"
}

check_db_connectivity() {
  local endpoint=$1
  local port=${2:-3306}
  echo "🔌 Comprobando conectividad de red con $endpoint:$port..."
  if ! timeout 10 bash -c ">/dev/tcp/$endpoint/$port" 2>/dev/null; then
    echo "❌ ERROR: No hay conectividad con $endpoint:$port."
    echo "   El runner debe ejecutarse dentro de la VPC del RDS (runner de CodeBuild asociado a sus subnets)"
    echo "   y el security group del RDS debe permitir el puerto $port desde el security group del runner."
    exit 1
  fi
  echo "✅ Conectividad verificada"
}

###############################################################################
# CLIENTES DE BASE DE DATOS (se instalan solo si faltan)
###############################################################################

ensure_mysql_client() {
  if command -v mysql >/dev/null 2>&1 && command -v mysqldump >/dev/null 2>&1; then
    return 0
  fi
  echo "📦 Instalando cliente MySQL..."
  if command -v apt-get >/dev/null 2>&1; then
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y mysql-client
  elif command -v dnf >/dev/null 2>&1; then
    $SUDO dnf install -y mariadb105
  else
    echo "❌ ERROR: no hay cliente MySQL y el gestor de paquetes no está soportado (se esperaba apt-get o dnf)."
    exit 1
  fi
}

# Repositorio oficial de PostgreSQL (PGDG): las distribuciones solo empaquetan una
# versión mayor del cliente y pg_dump exige una versión >= que la del servidor.
setup_pgdg_apt() {
  if compgen -G "/etc/apt/sources.list.d/pgdg*" >/dev/null; then return 0; fi
  local codename
  codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
  [[ -n "$codename" ]] || return 1
  $SUDO install -d /usr/share/postgresql-common/pgdg
  $SUDO curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
    https://www.postgresql.org/media/keys/ACCC4CF8.asc || return 1
  echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${codename}-pgdg main" \
    | $SUDO tee /etc/apt/sources.list.d/pgdg.list >/dev/null
  # Solo se refresca el índice de PGDG: los demás ya los actualizó action.yml
  $SUDO apt-get update -o Dir::Etc::sourcelist="sources.list.d/pgdg.list" \
    -o Dir::Etc::sourceparts="-" -o APT::Get::List-Cleanup="0"
}

# $1 = versión mayor (vacío = la más reciente disponible)
install_pg_client() {
  local major=${1:-}
  if command -v apt-get >/dev/null 2>&1; then
    setup_pgdg_apt || echo "⚠️  No se pudo configurar el repositorio PGDG; se usan los paquetes de la distribución"
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "postgresql-client${major:+-$major}"
  elif command -v dnf >/dev/null 2>&1; then
    if [[ -n "$major" ]]; then
      $SUDO dnf install -y --allowerasing "postgresql${major}"
    else
      $SUDO dnf install -y postgresql17 || $SUDO dnf install -y postgresql16 || $SUDO dnf install -y postgresql15
    fi
  else
    echo "⚠️  Gestor de paquetes no soportado para instalar el cliente PostgreSQL (se esperaba apt-get o dnf)"
    return 1
  fi
}

pg_client_major() {
  "$1" --version | awk '{print $3}' | grep -oE '^[0-9]+'
}

# Selecciona psql/pg_dump de la versión mayor indicada. Devuelve 1 si no están.
select_pg_bin() {
  local major=$1 dir
  for dir in "/usr/lib/postgresql/$major/bin" "/usr/pgsql-$major/bin"; do
    if [[ -x "$dir/pg_dump" && -x "$dir/psql" ]]; then
      PSQL="$dir/psql"; PG_DUMP="$dir/pg_dump"
      return 0
    fi
  done
  if command -v pg_dump >/dev/null 2>&1 && command -v psql >/dev/null 2>&1 \
     && [[ "$(pg_client_major pg_dump)" == "$major" ]]; then
    PSQL="psql"; PG_DUMP="pg_dump"
    return 0
  fi
  return 1
}

# Garantiza psql/pg_dump de la misma versión mayor que el servidor: un pg_dump más
# antiguo que el servidor se niega a volcar, y uno más nuevo puede generar sentencias
# que el servidor de destino no entiende.
ensure_pg_client() {
  PSQL="psql"; PG_DUMP="pg_dump"
  if ! command -v psql >/dev/null 2>&1; then
    echo "📦 Instalando cliente PostgreSQL..."
    if ! install_pg_client ""; then
      echo "❌ ERROR: no se pudo instalar el cliente PostgreSQL (psql/pg_dump)."
      exit 1
    fi
  fi

  local server_num server_major client_major
  server_num=$(psql -X -A -t -q -v ON_ERROR_STOP=1 -c 'SHOW server_version_num')
  server_major=$(( server_num / 10000 ))
  echo "   • Versión del servidor PostgreSQL: $server_major"

  if ! select_pg_bin "$server_major"; then
    echo "📦 Instalando cliente PostgreSQL $server_major..."
    if ! install_pg_client "$server_major" || ! select_pg_bin "$server_major"; then
      echo "⚠️  No se pudo instalar el cliente PostgreSQL $server_major; se usa el disponible en el PATH"
      PSQL="psql"; PG_DUMP="pg_dump"
    fi
  fi

  client_major=$(pg_client_major "$PG_DUMP")
  if (( client_major < server_major )); then
    echo "❌ ERROR: pg_dump $client_major es más antiguo que el servidor ($server_major) y no puede volcarlo."
    exit 1
  elif (( client_major > server_major )); then
    echo "⚠️  pg_dump $client_major es más nuevo que el servidor ($server_major): el dump puede no restaurarse en un servidor $server_major"
  fi
  echo "   • Cliente PostgreSQL: $("$PG_DUMP" --version)"
}

ensure_db_client() {
  if [[ "$DB_ENGINE" == "postgres" ]]; then ensure_pg_client; else ensure_mysql_client; fi
}

###############################################################################
# POSTGRESQL
###############################################################################

# Ejecuta el SQL recibido por stdin y devuelve filas sin adornos.
# (Por stdin y no con -c para poder interpolar variables de psql con -v.)
pg_query() {
  "$PSQL" -X -A -t -q -v ON_ERROR_STOP=1 "$@"
}

pg_quote_ident() {
  printf '"%s"' "${1//\"/\"\"}"
}

# Devuelve t/f. Se invoca siempre fuera de un `if` para que un fallo de conexión
# aborte el script en vez de confundirse con «no existe».
pg_schema_exists() {
  pg_query -v s="$1" <<<"SELECT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = :'s');"
}

# Vuelca el schema de la aplicación (la API de Griddo crea sus tablas en un schema
# con el nombre de la base de datos). $1 = fichero de salida; $2 = "sin_datos" para
# omitir los datos de DATALESS_TABLES.
# --extension='*' (pg_dump >= 14) añade los CREATE EXTENSION que --schema omitiría
# (p. ej. pgvector instalado en el schema de la aplicación).
# Las dos primeras líneas son metadatos que lee la restauración (el schema de origen
# puede no llamarse igual que el de destino).
dump_postgres() {
  local out=$1 modo=${2:-}
  local qschema t
  qschema=$(pg_quote_ident "$PG_SCHEMA")
  local args=(--verbose --no-owner --no-privileges --schema="$qschema" --extension='*')
  if [[ "$modo" == "sin_datos" ]]; then
    for t in "${DATALESS_TABLES[@]}"; do
      args+=(--exclude-table-data="${qschema}.${t}")
    done
  fi
  {
    echo "-- dbdt:engine=postgres"
    echo "-- dbdt:schema=$PG_SCHEMA"
    "$PG_DUMP" "${args[@]}"
  } > "$out"
}

# Schema que contiene el dump: metadato de la Action o, si el dump se hizo a mano,
# la primera sentencia CREATE SCHEMA.
pg_dump_schema_name() {
  local name
  name=$(head -n 20 "$1" | sed -n 's/^-- dbdt:schema=//p' | head -n 1)
  if [[ -z "$name" ]]; then
    name=$(grep -m1 -E '^CREATE SCHEMA ' "$1" | sed -E 's/^CREATE SCHEMA (IF NOT EXISTS )?//; s/;[[:space:]]*$//; s/^"(.*)"$/\1/; s/""/"/g' || true)
  fi
  printf '%s' "$name"
}

detect_dump_engine() {
  local cabecera
  cabecera=$(head -n 20 "$1")
  if grep -q 'PostgreSQL database dump' <<<"$cabecera"; then
    echo "postgres"
  elif grep -qE '(MySQL|MariaDB) dump' <<<"$cabecera"; then
    echo "mysql"
  else
    echo "desconocido"
  fi
}
modo_extraer() {
  local SECRET_NAME=$1
  local TTL=${2:-7200}

  echo ""
  echo "══════════════════════════════════════════════════════════"
  echo "📤 FASE: EXTRACCIÓN"
  echo "══════════════════════════════════════════════════════════"
  echo "🔑 Recuperando secreto de origen: $SECRET_NAME"
  load_db_secret "$SECRET_NAME"
  echo "   • Motor: $DB_ENGINE"
  echo "   • Endpoint: $DB_HOST:$DB_PORT"
  echo "   • Base de datos: $DB_NAME"
  echo "   • Bucket S3: $DB_BUCKET"
  echo "   • TTL del enlace: ${TTL}s"

  if [[ -z "$DB_BUCKET" ]]; then
    echo "❌ ERROR: el secreto de origen no tiene 's3_bucket'; no hay dónde subir el dump."
    exit 1
  fi

  check_db_connectivity "$DB_HOST" "$DB_PORT"
  ensure_db_client

  echo ""
  if [[ "$DB_ENGINE" == "postgres" ]]; then
    PG_SCHEMA="$DB_NAME"
    local existe
    existe=$(pg_schema_exists "$PG_SCHEMA")
    if [[ "$existe" != "t" ]]; then
      echo "❌ ERROR: la base de datos '$DB_NAME' no tiene un schema '$PG_SCHEMA' (la API de Griddo crea"
      echo "   sus tablas en un schema con el nombre de la base de datos). No hay nada que volcar."
      exit 1
    fi
    echo "🗄️  Generando dump SQL con pg_dump (schema \"$PG_SCHEMA\")..."
    echo "   • Tablas sin datos (solo estructura): ${DATALESS_TABLES[*]}"
    dump_postgres "$DUMP_FILE" sin_datos
  else
    echo "🗄️  Generando dump SQL con mysqldump..."
    echo "   • Tablas sin datos (solo estructura): ${DATALESS_TABLES[*]}"
    dump_mysql "$DUMP_FILE"
  fi
  echo "✅ Dump generado: $(du -h "$DUMP_FILE" | cut -f1)"

  echo ""
  echo "🗜️  Comprimiendo dump con gzip..."
  gzip "$DUMP_FILE"
  echo "✅ Dump comprimido: $(du -h "$DUMP_FILE_GZ" | cut -f1)"

  FILENAME="dump_$(date +%Y%m%d_%H%M%S).sql.gz"
  echo ""
  echo "☁️  Subiendo dump a S3: s3://$DB_BUCKET/$FILENAME"
  aws s3 cp "$DUMP_FILE_GZ" "s3://$DB_BUCKET/$FILENAME" \
    --region "$AWS_REGION" --metadata-directive REPLACE \
    --content-disposition "attachment; filename=\"$FILENAME\""
  echo "✅ Subida completada"

  echo ""
  echo "🔗 Generando URL presignada (expira en ${TTL}s)..."
  PRESIGNED_URL=$(aws s3 presign "s3://$DB_BUCKET/$FILENAME" --endpoint-url "https://s3.${AWS_REGION}.amazonaws.com" --expires-in "$TTL" --region "$AWS_REGION" --output text)
  echo "presigned_url=$PRESIGNED_URL" >> $GITHUB_OUTPUT
  echo "✅ URL presignada generada y exportada a GITHUB_OUTPUT"
  echo "══════════════════════════════════════════════════════════"
  echo "✅ FASE EXTRACCIÓN COMPLETADA"
  echo "══════════════════════════════════════════════════════════"
}

# Lista (una por línea) las tablas de DATALESS_TABLES que existen en la base de datos
# de origen: mysqldump aborta si se le pide una tabla que no existe.
mysql_existing_dataless_tables() {
  local in_list="" t
  for t in "${DATALESS_TABLES[@]}"; do
    in_list+="${in_list:+,}'${t}'"
  done
  mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" -B -N -e \
    "SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE' AND table_name IN (${in_list}) ORDER BY table_name;" "$DB_NAME"
}

# Vuelca la base de datos de origen en $1, en dos pasadas:
#   1. Estructura y datos de todas las tablas salvo las de DATALESS_TABLES.
#   2. Solo la estructura (--no-data) de las de DATALESS_TABLES que existan.
# Cada pasada lleva su propia cabecera y su pie de mysqldump (FOREIGN_KEY_CHECKS=0
# durante la carga), así que el fichero concatenado se restaura de una vez.
dump_mysql() {
  local out=$1
  local ignore_args=() dataless=() t
  for t in "${DATALESS_TABLES[@]}"; do
    ignore_args+=(--ignore-table="${DB_NAME}.${t}")
  done
  mysqldump --verbose --single-transaction --quick --skip-lock-tables --set-gtid-purged=OFF \
    "${ignore_args[@]}" \
    -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" > "$out"

  local existentes
  existentes=$(mysql_existing_dataless_tables)
  while IFS= read -r t; do
    [[ -n "$t" ]] && dataless+=("$t")
  done <<< "$existentes"
  if (( ${#dataless[@]} > 0 )); then
    echo "   • Añadiendo la estructura (sin datos) de: ${dataless[*]}"
    mysqldump --verbose --no-data --single-transaction --skip-lock-tables --set-gtid-purged=OFF \
      -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" "${dataless[@]}" >> "$out"
  else
    echo "   • Ninguna de las tablas sin datos existe en el origen"
  fi
}

# Sentencias UPDATE que reaplican en el destino, tras restaurar, su domain_url por
# domain_slug y las credenciales de Administrator y de los usuarios bot.
# --raw: en modo batch mysql escapa las barras invertidas de la salida, lo que rompía
# el literal que genera QUOTE() cuando un valor contiene comillas o barras.
preserve_mysql() {
  echo "   • Extrayendo domain_url de tabla domains..."
  mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" -B -N --raw -e \
    "SELECT CONCAT('UPDATE domains SET domain_url = ', QUOTE(domain_url), ' WHERE domain_slug = ', QUOTE(domain_slug), ';') FROM domains WHERE domain_slug IS NOT NULL AND domain_url IS NOT NULL;" >> "$PRESERVE_SQL"
  echo "   • Extrayendo credenciales de Administrator y bots..."
  mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" -B -N --raw -e \
    "SELECT CONCAT('UPDATE user SET email = ', IFNULL(QUOTE(email), 'NULL'), ', password = ', IFNULL(QUOTE(password), 'NULL'), ' WHERE name = ''Administrator'';') FROM user WHERE name = 'Administrator';
     SELECT CONCAT('UPDATE user SET email = ', IFNULL(QUOTE(email), 'NULL'), ', password = ', IFNULL(QUOTE(password), 'NULL'), ' WHERE bot = 1;') FROM user WHERE bot = 1;" >> "$PRESERVE_SQL"
}

# Igual que preserve_mysql, con nombres cualificados por schema: el dump de pg_dump
# deja el search_path vacío y las sentencias se ejecutan en su misma sesión.
# (`bot` es boolean en PostgreSQL; `bot::int = 1` vale también si fuera smallint.)
preserve_postgres() {
  echo "   • Extrayendo domain_url de tabla domains..."
  pg_query -v s="$PG_SCHEMA" >> "$PRESERVE_SQL" <<'SQL'
SELECT format('UPDATE %I.domains SET domain_url = %L WHERE domain_slug = %L;', :'s', domain_url, domain_slug)
  FROM :"s".domains WHERE domain_slug IS NOT NULL AND domain_url IS NOT NULL;
SQL
  echo "   • Extrayendo credenciales de Administrator y bots..."
  pg_query -v s="$PG_SCHEMA" >> "$PRESERVE_SQL" <<'SQL'
SELECT format('UPDATE %I."user" SET email = %L, password = %L WHERE name = ''Administrator'';', :'s', email, password)
  FROM :"s"."user" WHERE name = 'Administrator';
SELECT format('UPDATE %I."user" SET email = %L, password = %L WHERE bot::int = 1;', :'s', email, password)
  FROM :"s"."user" WHERE bot::int = 1;
SQL
}

# Avisa de los roles (distintos del que restaura) con permisos sobre el schema de
# destino: la restauración recrea el schema y esos GRANT no sobreviven.
pg_warn_grants() {
  local roles
  roles=$(pg_query -v s="$PG_SCHEMA" <<'SQL'
SELECT string_agg(DISTINCT r.rolname, ', ')
  FROM (
    SELECT (aclexplode(c.relacl)).grantee
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = :'s'
    UNION ALL
    SELECT (aclexplode(n.nspacl)).grantee FROM pg_namespace n WHERE n.nspname = :'s'
  ) a
  JOIN pg_roles r ON r.oid = a.grantee
 WHERE r.rolname <> current_user;
SQL
)
  if [[ -n "$roles" ]]; then
    echo "⚠️  Estos roles tienen permisos sobre el schema \"$PG_SCHEMA\" y los perderán al recrearse: $roles"
    echo "   Reaplica sus GRANT después de la restauración."
  fi
}

# Restauración atómica: en una única transacción se elimina el schema de destino,
# se carga el dump, se renombra el schema si el origen lo llamaba distinto y se
# reaplican los valores preservados. Si algo falla, el destino queda intacto.
restore_postgres() {
  local qdest qorig pre_sql post_sql
  qdest=$(pg_quote_ident "$PG_SCHEMA")
  qorig=$(pg_quote_ident "$PG_DUMP_SCHEMA")
  pre_sql="$TMP_DIR/pre_restore.sql"
  post_sql="$TMP_DIR/post_restore.sql"

  {
    echo "SET client_min_messages = warning;"
    echo "SET lock_timeout = '120s';"
    echo "DROP SCHEMA IF EXISTS $qdest CASCADE;"
  } > "$pre_sql"
  : > "$post_sql"
  if [[ "$PG_DUMP_SCHEMA" != "$PG_SCHEMA" ]]; then
    echo "ALTER SCHEMA $qorig RENAME TO $qdest;" > "$post_sql"
  fi

  "$PSQL" -X -q -o /dev/null -v ON_ERROR_STOP=1 --single-transaction \
    -f "$pre_sql" -f "$DUMP_FILE" -f "$post_sql" -f "$PRESERVE_SQL"
}

modo_restaurar() {
  local SECRET_NAME=$1
  local URL_PRESIGNED=$2
  local BACKUP_BEFORE_RESTORE=${3:-true}
  local TTL=${4:-7200}

  echo ""
  echo "══════════════════════════════════════════════════════════"
  echo "📥 FASE: RESTAURACIÓN"
  echo "══════════════════════════════════════════════════════════"

  if [[ "$SECRET_NAME" == *_pro* ]]; then
    echo "❌ ERROR: No está permitido usar un entorno _pro como destino de restauración."
    exit 1
  fi

  if [[ -z "$URL_PRESIGNED" ]]; then
    echo "❌ ERROR: presigned_url está vacío. Si viene del output de otro job, recuerda que GitHub"
    echo "   descarta outputs que contienen secretos (la URL pre-firmada incluye credenciales):"
    echo "   pásala entre jobs mediante un artefacto."
    exit 1
  fi

  echo "🔑 Recuperando secreto de destino: $SECRET_NAME"
  load_db_secret "$SECRET_NAME"
  echo "   • Motor destino: $DB_ENGINE"
  echo "   • Endpoint destino: $DB_HOST:$DB_PORT"
  echo "   • Base de datos destino: $DB_NAME"
  echo "   • Backup previo: $BACKUP_BEFORE_RESTORE"

  echo ""
  echo "⬇️  Descargando dump desde URL presignada..."
  curl -s -o "$DUMP_FILE_GZ" "$URL_PRESIGNED"
  echo "✅ Dump descargado: $(du -h "$DUMP_FILE_GZ" | cut -f1)"

  echo ""
  echo "🗜️  Descomprimiendo dump..."
  gzip -d "$DUMP_FILE_GZ"
  echo "✅ Dump descomprimido: $(du -h "$DUMP_FILE" | cut -f1)"

  # Un dump solo puede restaurarse sobre el mismo motor del que salió
  local DUMP_ENGINE
  DUMP_ENGINE=$(detect_dump_engine "$DUMP_FILE")
  if [[ "$DB_ENGINE" == "postgres" && "$DUMP_ENGINE" != "postgres" ]] \
     || [[ "$DB_ENGINE" == "mysql" && "$DUMP_ENGINE" == "postgres" ]]; then
    echo "❌ ERROR: el dump es de tipo '$DUMP_ENGINE' y el destino es '$DB_ENGINE'."
    echo "   Origen y destino deben usar el mismo motor de base de datos."
    exit 1
  fi

  check_db_connectivity "$DB_HOST" "$DB_PORT"
  ensure_db_client

  # En PostgreSQL el destino puede no tener aún el schema (base recién creada):
  # entonces no hay nada que respaldar ni que preservar.
  local DEST_HAS_DATA=true
  if [[ "$DB_ENGINE" == "postgres" ]]; then
    PG_SCHEMA="$DB_NAME"
    PG_DUMP_SCHEMA=$(pg_dump_schema_name "$DUMP_FILE")
    if [[ -z "$PG_DUMP_SCHEMA" ]]; then
      echo "❌ ERROR: no se pudo determinar el schema que contiene el dump."
      exit 1
    fi
    echo "   • Schema del dump: \"$PG_DUMP_SCHEMA\" → schema destino: \"$PG_SCHEMA\""

    local existe
    existe=$(pg_schema_exists "$PG_SCHEMA")
    case "$existe" in
      t) pg_warn_grants ;;
      f) DEST_HAS_DATA=false
         echo "ℹ️  El destino aún no tiene el schema \"$PG_SCHEMA\": no hay nada que respaldar ni preservar" ;;
      *) echo "❌ ERROR: no se pudo comprobar el schema de destino."; exit 1 ;;
    esac

    if [[ "$PG_DUMP_SCHEMA" != "$PG_SCHEMA" ]]; then
      existe=$(pg_schema_exists "$PG_DUMP_SCHEMA")
      if [[ "$existe" != "f" ]]; then
        echo "❌ ERROR: el destino ya tiene un schema \"$PG_DUMP_SCHEMA\" (el nombre que trae el dump)."
        echo "   La restauración lo necesita libre para cargar el dump y renombrarlo a \"$PG_SCHEMA\"."
        exit 1
      fi
    fi
  fi

  if [[ "$BACKUP_BEFORE_RESTORE" == "true" ]]; then
    if [[ -z "$DB_BUCKET" ]]; then
      echo "❌ ERROR: backup_before_restore=true pero el secret de destino no tiene 's3_bucket'. Abortando para no restaurar sin red de seguridad."
      exit 1
    fi
  fi

  if [[ "$BACKUP_BEFORE_RESTORE" == "true" && "$DEST_HAS_DATA" == "true" ]]; then
    echo ""
    echo "══════════════════════════════════════════════════════════"
    echo "🛟 FASE: BACKUP PRE-RESTAURACIÓN DEL DESTINO"
    echo "══════════════════════════════════════════════════════════"
    if [[ "$DB_ENGINE" == "postgres" ]]; then
      echo "🗄️  Generando dump SQL del destino con pg_dump..."
      dump_postgres "$BACKUP_FILE"
    else
      echo "🗄️  Generando dump SQL del destino con mysqldump..."
      mysqldump --verbose --single-transaction --quick --skip-lock-tables --set-gtid-purged=OFF \
        -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" > "$BACKUP_FILE"
    fi
    echo "✅ Backup generado: $(du -h "$BACKUP_FILE" | cut -f1)"

    echo ""
    echo "🗜️  Comprimiendo backup con gzip..."
    gzip "$BACKUP_FILE"
    echo "✅ Backup comprimido: $(du -h "$BACKUP_FILE_GZ" | cut -f1)"

    BACKUP_FILENAME="backup_pre_restore_$(date +%Y%m%d_%H%M%S).sql.gz"
    echo ""
    echo "☁️  Subiendo backup a S3: s3://$DB_BUCKET/$BACKUP_FILENAME"
    aws s3 cp "$BACKUP_FILE_GZ" "s3://$DB_BUCKET/$BACKUP_FILENAME" \
      --region "$AWS_REGION" --metadata-directive REPLACE \
      --content-disposition "attachment; filename=\"$BACKUP_FILENAME\""
    echo "✅ Backup subido"

    echo ""
    echo "🔗 Generando URL presignada del backup (expira en ${TTL}s)..."
    BACKUP_PRESIGNED_URL=$(aws s3 presign "s3://$DB_BUCKET/$BACKUP_FILENAME" --endpoint-url "https://s3.${AWS_REGION}.amazonaws.com" --expires-in "$TTL" --region "$AWS_REGION" --output text)
    echo "backup_presigned_url=$BACKUP_PRESIGNED_URL" >> $GITHUB_OUTPUT
    echo "✅ URL presignada del backup exportada a GITHUB_OUTPUT"

    rm -f "$BACKUP_FILE_GZ"
    echo "══════════════════════════════════════════════════════════"
    echo "✅ BACKUP PRE-RESTAURACIÓN COMPLETADO"
    echo "══════════════════════════════════════════════════════════"
  elif [[ "$BACKUP_BEFORE_RESTORE" != "true" ]]; then
    echo ""
    echo "ℹ️  backup_before_restore=false → se omite el backup previo del destino"
  fi

  PRESERVE_SQL="$TMP_DIR/preserve.sql"
  : > "$PRESERVE_SQL"

  if [[ "$DEST_HAS_DATA" == "true" ]]; then
    echo ""
    echo "💾 Guardando valores a preservar del destino..."
    if [[ "$DB_ENGINE" == "postgres" ]]; then preserve_postgres; else preserve_mysql; fi
    echo "✅ Valores preservados guardados ($(wc -l < "$PRESERVE_SQL") sentencias)"
  fi

  echo ""
  if [[ "$DB_ENGINE" == "postgres" ]]; then
    echo "🚀 Iniciando restauración del dump en destino (transacción única)..."
    echo "   • Se reemplaza el schema \"$PG_SCHEMA\" y se reaplican los valores preservados (domain_url, admin/bot)"
    restore_postgres
    echo "✅ Restauración completada y valores preservados reaplicados"
  else
    echo "🚀 Iniciando restauración del dump en destino..."
    mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" --show-warnings < "$DUMP_FILE"
    echo "✅ Restauración completada"

    echo ""
    echo "🔁 Reaplicando valores preservados (domain_url, admin/bot)..."
    mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASS" "$DB_NAME" --show-warnings < "$PRESERVE_SQL"
    echo "✅ Valores preservados reaplicados"
  fi

  echo "══════════════════════════════════════════════════════════"
  echo "✅ FASE RESTAURACIÓN COMPLETADA"
  echo "══════════════════════════════════════════════════════════"
}

echo "🟢 Iniciando entrypoint en modo: $MODE"

case "$MODE" in
  extraer)
    if [[ $# -lt 2 ]]; then print_usage; fi
    modo_extraer "$2" "${3:-7200}"
    ;;
  restaurar)
    if [[ $# -lt 3 ]]; then print_usage; fi
    modo_restaurar "$2" "$3" "${4:-true}" "${5:-7200}"
    ;;
  preparar_red)
    if [[ $# -lt 2 ]]; then print_usage; fi
    modo_preparar_red "$2"
    ;;
  limpiar_red)
    if [[ $# -lt 2 ]]; then print_usage; fi
    modo_limpiar_red "$2"
    ;;
  *)
    print_usage
    ;;
esac

echo "🏁 Ejecución finalizada"
