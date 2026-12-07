#!/bin/bash
# ─────────────────────────────────────────────────────────────
# Script para instalar o Zabbix Server com PostgreSQL 16 + TimescaleDB
# Compatível com AlmaLinux 9/10 e Rocky Linux 9/10
# Autor: Gabriel B. Machado
# ─────────────────────────────────────────────────────────────

# ▶ Detecta distribuição (AlmaLinux ou Rocky) e versão (9 ou 10)
OS_ID=$(awk -F= '/^ID=/{gsub(/"/, "", $2); print $2}' /etc/os-release)
if [[ "$OS_ID" != "almalinux" && "$OS_ID" != "rocky" ]]; then
  echo "❌ Distribuição não suportada: $OS_ID"
  exit 1
fi

EL_MAJOR=$(awk -F= '/^VERSION_ID=/{gsub(/"/, "", $2); split($2, v, "."); print v[1]}' /etc/os-release)
if [[ "$EL_MAJOR" != "9" && "$EL_MAJOR" != "10" ]]; then
  echo "❌ Versão não suportada: $OS_ID $EL_MAJOR (suportadas: 9 e 10)"
  exit 1
fi

echo "➤ Distribuição detectada: $OS_ID $EL_MAJOR"

# ▶ Versão do TimescaleDB por plataforma
#   EL9 : 2.26.0 (versão já validada em produção)
#   EL10: 2.29.2 (o repositório EL10 só tem >= 2.27; 2.29.x é suportada pelo Zabbix 7.0 e 8.0)
if [[ "$EL_MAJOR" == "10" ]]; then
  TSDB_VERSION="2.29.2"
else
  TSDB_VERSION="2.26.0"
fi

# ▶ Solicita versão do Zabbix
read -p "Digite a versão do Zabbix que deseja instalar [padrão: 8.0]: " ZBX_VERSION
ZBX_VERSION=${ZBX_VERSION:-8.0}

if [[ ! "$ZBX_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "❌ Versão inválida: '$ZBX_VERSION' (use o formato X.Y, ex: 8.0)"
  exit 1
fi
ZBX_MAJOR=${ZBX_VERSION%%.*}

# ▶ Solicita senha do PostgreSQL (com confirmação; caracteres especiais são permitidos)
#   Deixando em branco, uma senha forte é gerada automaticamente e exibida na tela.
ZBX_DB_PASS_GENERATED=0
while true; do
  read -r -s -p "Digite a senha para o usuário 'zabbix' no PostgreSQL (Enter = gerar automaticamente): " ZBX_DB_PASS
  echo
  if [[ -z "$ZBX_DB_PASS" ]]; then
    ZBX_DB_PASS=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)
    ZBX_DB_PASS_GENERATED=1
    echo ""
    echo "════════════════════════════════════════════════════════════"
    echo "  🔑 Senha gerada para o usuário 'zabbix' do PostgreSQL:"
    echo ""
    echo "      $ZBX_DB_PASS"
    echo ""
    echo "  Guarde esta senha em local seguro!"
    echo "════════════════════════════════════════════════════════════"
    read -r -p "Pressione Enter após salvar a senha para continuar..." _
    break
  fi
  read -r -s -p "Confirme a senha: " ZBX_DB_PASS_CONFIRM
  echo
  if [[ "$ZBX_DB_PASS" != "$ZBX_DB_PASS_CONFIRM" ]]; then
    echo "❌ As senhas não conferem. Tente novamente."
    continue
  fi
  break
done
unset ZBX_DB_PASS_CONFIRM

# ▶ Utilitários básicos
echo "➤ Instalando utilitários básicos..."
dnf install -y --skip-broken net-snmp net-snmp-utils glibc-langpack-pt whois

# ▶ Adiciona repositório Zabbix de acordo com a distro detectada
#   O caminho do pacote zabbix-release varia conforme a versão:
#     novo   (7.4, 8.0+): /zabbix/X.Y/release/<os>/<el>/noarch/
#     antigo (7.0 LTS)  : /zabbix/X.Y/<os>/<el>/x86_64/
[[ "$OS_ID" == "almalinux" ]] && ZBX_OS="alma" || ZBX_OS="rocky"
ZBX_RPM="zabbix-release-latest-$ZBX_VERSION.el$EL_MAJOR.noarch.rpm"
REPO_URL=""
for candidate in \
  "https://repo.zabbix.com/zabbix/$ZBX_VERSION/release/$ZBX_OS/$EL_MAJOR/noarch/$ZBX_RPM" \
  "https://repo.zabbix.com/zabbix/$ZBX_VERSION/$ZBX_OS/$EL_MAJOR/x86_64/$ZBX_RPM"; do
  if curl -sfI "$candidate" >/dev/null; then
    REPO_URL="$candidate"
    break
  fi
done
if [[ -z "$REPO_URL" ]]; then
  echo "❌ Repositório do Zabbix $ZBX_VERSION não encontrado para $OS_ID $EL_MAJOR."
  exit 1
fi

echo "➤ Adicionando repositório Zabbix versão $ZBX_VERSION para $OS_ID $EL_MAJOR..."
# Remove zabbix-release anterior (outra versão do Zabbix ou de outra versão do EL)
if rpm -q zabbix-release &>/dev/null; then
  dnf remove -y zabbix-release
fi
dnf install -y "$REPO_URL" || {
  echo "❌ Erro ao adicionar o repositório. Verifique se a versão está correta."
  exit 1
}

# ▶ PHP: Zabbix 8.0+ exige PHP >= 8.2
#   EL9 : padrão é PHP 8.0 → habilita o módulo php:8.3
#   EL10: não usa módulos; o PHP padrão do AppStream já é 8.3
if (( ZBX_MAJOR >= 8 )) && [[ "$EL_MAJOR" == "9" ]]; then
  echo "➤ Zabbix $ZBX_VERSION exige PHP >= 8.2 — habilitando módulo PHP 8.3..."
  dnf -y module reset php
  dnf -y module enable php:8.3 || dnf -y module enable php:8.2 || {
    echo "❌ Não foi possível habilitar PHP 8.3/8.2. Atualize o sistema (dnf update) e tente novamente."
    exit 1
  }
fi

# ▶ Instalação do Zabbix Server
echo "➤ Instalando pacotes principais do Zabbix..."
dnf clean all
dnf makecache -y

# No EL10 a política SELinux do Zabbix passou a se chamar zabbix-selinux-policy-main
if [[ -n "$(dnf -q repoquery zabbix-selinux-policy-main 2>/dev/null)" ]]; then
  ZBX_SELINUX_PKG="zabbix-selinux-policy-main"
else
  ZBX_SELINUX_PKG="zabbix-selinux-policy"
fi

dnf install -y \
  zabbix-server-pgsql \
  zabbix-web-pgsql \
  zabbix-apache-conf \
  zabbix-sql-scripts \
  "$ZBX_SELINUX_PKG" \
  zabbix-agent2 || {
  echo "❌ Erro ao instalar os pacotes do Zabbix."
  exit 1
}

# ▶ PostgreSQL 16: repositório e instalação
echo "➤ Configurando repositório do PostgreSQL 16..."
dnf install -y "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${EL_MAJOR}-x86_64/pgdg-redhat-repo-latest.noarch.rpm" || {
  echo "❌ Erro ao adicionar o repositório do PostgreSQL."
  exit 1
}
# EL10 não usa módulos: só desabilita o módulo postgresql no EL9
[[ "$EL_MAJOR" == "9" ]] && dnf -qy module disable postgresql

echo "➤ Instalando PostgreSQL 16..."
dnf install -y postgresql16 postgresql16-server || {
  echo "❌ Erro ao instalar o PostgreSQL 16."
  exit 1
}

echo "➤ Inicializando PostgreSQL 16..."
/usr/pgsql-16/bin/postgresql-16-setup initdb
systemctl enable --now postgresql-16
systemctl restart postgresql-16

# ▶ TimescaleDB: repositório manual (evita repo gerado incorretamente)
echo "➤ Configurando repositório do TimescaleDB..."
rm -f /etc/yum.repos.d/timescale_timescaledb.repo
rm -f /etc/yum.repos.d/timescale_timescaledb-source.repo

cat > /etc/yum.repos.d/timescaledb.repo << EOF
[timescale_timescaledb]
name=timescale_timescaledb
baseurl=https://packagecloud.io/timescale/timescaledb/el/${EL_MAJOR}/\$basearch
repo_gpgcheck=1
gpgcheck=0
enabled=1
gpgkey=https://packagecloud.io/timescale/timescaledb/gpgkey
sslverify=1
sslcacert=/etc/pki/tls/certs/ca-bundle.crt
metadata_expire=300
EOF

rpm --import https://packagecloud.io/timescale/timescaledb/gpgkey
dnf makecache -y

echo "➤ Instalando TimescaleDB $TSDB_VERSION para PostgreSQL 16..."
dnf install -y timescaledb-2-postgresql-16-$TSDB_VERSION timescaledb-2-loader-postgresql-16-$TSDB_VERSION timescaledb-tools || {
  echo "❌ Erro ao instalar o TimescaleDB $TSDB_VERSION."
  exit 1
}

echo "➤ Corrigindo control file do TimescaleDB para versão $TSDB_VERSION..."
sed -i -E "s/^default_version = '[^']*'/default_version = '$TSDB_VERSION'/" /usr/pgsql-16/share/extension/timescaledb.control

# ▶ Trava a versão do TimescaleDB para que um 'dnf update' não instale
#   uma versão fora da faixa suportada pelo Zabbix
echo "➤ Travando versão do TimescaleDB ($TSDB_VERSION) com dnf versionlock..."
dnf install -y python3-dnf-plugin-versionlock
dnf versionlock add timescaledb-2-postgresql-16 timescaledb-2-loader-postgresql-16 || \
  echo "⚠️ Não foi possível aplicar o versionlock no TimescaleDB — trave manualmente."

# ▶ Tuning automático do PostgreSQL via timescaledb-tune
echo "➤ Aplicando tuning do PostgreSQL com timescaledb-tune..."
timescaledb-tune --pg-config=/usr/pgsql-16/bin/pg_config --max-conns=300 --quiet --yes
systemctl restart postgresql-16

echo "➤ Aguardando PostgreSQL ficar disponível..."
until sudo -u postgres /usr/pgsql-16/bin/pg_isready -q; do sleep 1; done

# ▶ Banco de dados
echo "➤ Criando usuário e banco de dados 'zabbix' no PostgreSQL 16..."
# Senha enviada via stdin (não aparece no 'ps') com aspas simples escapadas para SQL
ZBX_DB_PASS_SQL=${ZBX_DB_PASS//\'/\'\'}
printf "CREATE USER zabbix WITH PASSWORD '%s';\n" "$ZBX_DB_PASS_SQL" \
  | sudo -u postgres /usr/pgsql-16/bin/psql -v ON_ERROR_STOP=1 -q || {
  echo "❌ Erro ao criar o usuário 'zabbix' no PostgreSQL."
  exit 1
}
unset ZBX_DB_PASS_SQL
sudo -u postgres /usr/pgsql-16/bin/psql -c "CREATE DATABASE zabbix OWNER zabbix ENCODING 'UTF8' LC_COLLATE='C' LC_CTYPE='C' TEMPLATE template0;"

# ▶ Habilita extensão TimescaleDB no banco zabbix
echo "➤ Habilitando extensão TimescaleDB no banco zabbix..."
echo "CREATE EXTENSION IF NOT EXISTS timescaledb CASCADE;" | sudo -u postgres /usr/pgsql-16/bin/psql zabbix

# ▶ Importa schema do Zabbix
echo "➤ Importando schema do Zabbix para o banco de dados..."
zcat /usr/share/zabbix/sql-scripts/postgresql/server.sql.gz | sudo -u zabbix /usr/pgsql-16/bin/psql zabbix

# ▶ Aplica schema TimescaleDB por cima
echo "➤ Aplicando schema TimescaleDB..."
sudo -u zabbix /usr/pgsql-16/bin/psql zabbix < /usr/share/zabbix/sql-scripts/postgresql/timescaledb/schema.sql

# ▶ Configuração do Zabbix Server
ZBX_CONF="/etc/zabbix/zabbix_server.conf"

# Define um parâmetro no arquivo de configuração.
# O valor é passado ao awk via variável de ambiente, portanto qualquer caractere
# (/, &, \, ', espaços etc.) é gravado literalmente — seguro para senhas.
set_zbx_param() {
    local param="$1"
    local value="$2"
    local file="$3"
    local mode tmp

    if grep -qE "^[[:space:]]*${param}=" "$file"; then
        mode="active"     # Já existe linha ativa: atualiza a primeira e remove duplicadas
    elif grep -qE "^[[:space:]]*#[[:space:]]*${param}=" "$file"; then
        mode="comment"    # Só existe comentada: ativa apenas a primeira ocorrência
    else
        printf '%s=%s\n' "$param" "$value" >> "$file"
        echo "  ➕ ${param} adicionado (não existia no arquivo)"
        return
    fi

    tmp=$(mktemp)
    ZBX_P="$param" ZBX_V="$value" awk -v mode="$mode" '
        BEGIN { p = ENVIRON["ZBX_P"]; v = ENVIRON["ZBX_V"]; done = 0 }
        {
            t = $0
            if (mode == "active") {
                sub(/^[ \t]+/, "", t)
                if (index(t, p "=") == 1) {
                    if (!done) { print p "=" v; done = 1 }
                    next
                }
            } else if (!done && sub(/^[ \t]*#[ \t]*/, "", t) && index(t, p "=") == 1) {
                print p "=" v; done = 1
                next
            }
            print
        }' "$file" > "$tmp" && cat "$tmp" > "$file"   # cat preserva dono, permissões e contexto SELinux
    rm -f "$tmp"

    if [[ "$mode" == "active" ]]; then
        echo "  ✔ ${param} atualizado (linha existente)"
    else
        echo "  ✔ ${param} atualizado (linha comentada ativada)"
    fi
}

echo "➤ Configurando $ZBX_CONF..."

set_zbx_param "DBPassword" "$ZBX_DB_PASS" "$ZBX_CONF"

TOTAL_RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
CACHE_SIZE_MB=$((TOTAL_RAM_MB / 3))
echo "➤ RAM total: ${TOTAL_RAM_MB}MB — CacheSize definido para ${CACHE_SIZE_MB}MB (1/3 da RAM)"

echo "➤ Ajustando parâmetros de performance do Zabbix Server..."
set_zbx_param "CacheSize"               "${CACHE_SIZE_MB}M" "$ZBX_CONF"
set_zbx_param "StartPingers"            "10"                "$ZBX_CONF"
set_zbx_param "StartPollers"            "10"                "$ZBX_CONF"
set_zbx_param "StartPollersUnreachable" "8"                 "$ZBX_CONF"
set_zbx_param "StartTrappers"           "5"                 "$ZBX_CONF"
set_zbx_param "StartDBSyncers"          "8"                 "$ZBX_CONF"
set_zbx_param "StartDiscoverers"        "3"                 "$ZBX_CONF"
set_zbx_param "HistoryCacheSize"        "128M"              "$ZBX_CONF"
set_zbx_param "HistoryIndexCacheSize"   "32M"               "$ZBX_CONF"
set_zbx_param "TrendCacheSize"          "64M"               "$ZBX_CONF"
set_zbx_param "ValueCacheSize"          "128M"              "$ZBX_CONF"
set_zbx_param "Timeout"                 "30"                "$ZBX_CONF"

# ▶ Pollers assíncronos (existem a partir do Zabbix 7.0)
# Cada poller assíncrono processa até MaxConcurrentChecksPerPoller (padrão 1000) checagens simultâneas.
if (( ZBX_MAJOR >= 7 )); then
  echo "➤ Ajustando pollers assíncronos (SNMP / Agent / HTTP)..."
  set_zbx_param "StartSNMPPollers"      "5" "$ZBX_CONF"
  set_zbx_param "StartAgentPollers"     "3" "$ZBX_CONF"
  set_zbx_param "StartHTTPAgentPollers" "2" "$ZBX_CONF"
fi

# ▶ Housekeeper
echo "➤ Ajustando parâmetros do Housekeeper..."
set_zbx_param "HousekeepingFrequency" "12"      "$ZBX_CONF"
set_zbx_param "MaxHousekeeperDelete"  "1000000" "$ZBX_CONF"

# ▶ Plugins adicionais
echo "➤ Instalando plugins adicionais do zabbix-agent2..."
dnf install -y zabbix-agent2-plugin-postgresql

# ▶ Ativação de serviços
echo "➤ Habilitando e iniciando serviços..."
systemctl restart zabbix-server zabbix-agent2 httpd php-fpm
systemctl enable zabbix-server zabbix-agent2 httpd php-fpm

# ▶ Manutenção automática do banco
echo "➤ Configurando manutenção automática do banco de dados..."

# Reindex sem bloquear gravações: REINDEX TABLE CONCURRENTLY apenas nas tabelas comuns.
# Hypertables do TimescaleDB (history*, trends*, auditlog) ficam de fora: seus chunks são
# rotacionados/compactados/descartados com o tempo, então o inchaço de índice é limitado,
# e o REINDEX CONCURRENTLY não é suportado/documentado para hypertables.
cat <<'EOF' > /usr/local/sbin/zabbix-db-reindex.sh
#!/bin/bash
/usr/pgsql-16/bin/psql -X -q -v ON_ERROR_STOP=0 zabbix <<'SQL'
SELECT format('REINDEX TABLE CONCURRENTLY %I.%I', n.nspname, c.relname)
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind = 'r'
  AND NOT EXISTS (
    SELECT 1 FROM timescaledb_information.hypertables h
    WHERE h.hypertable_schema = n.nspname AND h.hypertable_name = c.relname
  )
ORDER BY c.relname
\gexec
SQL
EOF
chmod 755 /usr/local/sbin/zabbix-db-reindex.sh

cat <<'EOF' > /etc/cron.d/zabbix_db_maintenance
# Otimização automática do banco Zabbix
30 2 * * 4 postgres /usr/pgsql-16/bin/vacuumdb --analyze zabbix
30 4 * * 0 postgres /usr/local/sbin/zabbix-db-reindex.sh >> /var/lib/pgsql/zabbix-db-reindex.log 2>&1
EOF
chmod 644 /etc/cron.d/zabbix_db_maintenance

# ▶ PHP OPcache
dnf install -y php-opcache
cat <<'EOF' > /etc/php.d/10-opcache.ini
zend_extension=opcache.so
opcache.enable=1
opcache.enable_cli=1
opcache.memory_consumption=256
opcache.interned_strings_buffer=16
opcache.max_accelerated_files=10000
opcache.revalidate_freq=60
opcache.validate_timestamps=1
EOF
echo "➤ Reiniciando serviços web (php-fpm e httpd)..."
systemctl restart php-fpm httpd

# ▶ Backup automático do banco de dados
read -p "Deseja configurar o backup automático do banco de dados do Zabbix? [s/N]: " CONFIG_DUMP
if [[ "$CONFIG_DUMP" =~ ^[sS]$ ]]; then
  echo "➤ Executando script de configuração de backup..."
  bash <(curl -s https://raw.githubusercontent.com/0LB-i/menu/main/dump-zabbix.sh)
else
  echo "ℹ️ Configuração de backup ignorada."
fi

echo ""
echo "✅ Instalação concluída: Zabbix $ZBX_VERSION + PostgreSQL 16 + TimescaleDB $TSDB_VERSION em $OS_ID $EL_MAJOR!"
if (( ZBX_DB_PASS_GENERATED )); then
  echo ""
  echo "  🔑 Senha (gerada) do usuário 'zabbix' no PostgreSQL: $ZBX_DB_PASS"
  echo "     (use-a também no assistente web do Zabbix, na etapa do banco de dados)"
fi
