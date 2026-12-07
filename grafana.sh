#!/bin/bash
# ─────────────────────────────────────────────────────────────
# Script para instalar o Grafana OSS + plugin Zabbix + Grafana MCP Server
# Compatível com AlmaLinux, Rocky Linux e RHEL (8/9/10)
# Autor: Gabriel B. Machado
# ─────────────────────────────────────────────────────────────

GRAFANA_URL="http://127.0.0.1:3000"
MCP_USER="mcp-grafana"
MCP_BIN="/usr/local/bin/mcp-grafana"
MCP_CONF_DIR="/etc/mcp-grafana"
MCP_SA_NAME="mcp-grafana"
ZBX_PLUGIN_ID="alexanderzobnin-zabbix-app"

# ▶ Precisa ser root
if [[ $EUID -ne 0 ]]; then
  echo "❌ Execute este script como root."
  exit 1
fi

# ▶ Detecta distribuição
OS_ID=$(awk -F= '/^ID=/{gsub(/"/, "", $2); print $2}' /etc/os-release)
if [[ "$OS_ID" != "almalinux" && "$OS_ID" != "rocky" && "$OS_ID" != "rhel" ]]; then
  echo "❌ Distribuição não suportada: $OS_ID"
  exit 1
fi
echo "➤ Distribuição detectada: $OS_ID"

# ─────────────────────────────────────────────────────────────
# Funções auxiliares
# ─────────────────────────────────────────────────────────────

# Lê uma senha com confirmação (não aceita vazia). Uso: read_password VAR "Mensagem"
read_password() {
  local __var="$1" __msg="$2" __p1 __p2
  while true; do
    read -r -s -p "$__msg: " __p1; echo
    [[ -z "$__p1" ]] && { echo "❌ A senha não pode ser vazia."; continue; }
    read -r -s -p "Confirme a senha: " __p2; echo
    [[ "$__p1" != "$__p2" ]] && { echo "❌ As senhas não conferem. Tente novamente."; continue; }
    break
  done
  printf -v "$__var" '%s' "$__p1"
}

# Pergunta sim/não. Uso: ask_yes_no "Pergunta" S|N  (retorna 0 = sim)
ask_yes_no() {
  local q="$1" def="$2" ans hint
  [[ "$def" == "S" ]] && hint="[S/n]" || hint="[s/N]"
  read -r -p "$q $hint: " ans
  ans=${ans:-$def}
  [[ "$ans" =~ ^[sS]$ ]]
}

# Chamada à API do Grafana com usuário/senha em GF_USER/GF_PASS.
# A autenticação e o corpo vão por arquivo/stdin, então a senha não aparece no 'ps'.
# Uso: gf_api METODO /caminho [json]  → imprime a resposta; retorna 1 se HTTP >= 400
gf_api() {
  local method="$1" path="$2" body="${3:-}" out code
  out=$(mktemp)
  if [[ -n "$body" ]]; then
    code=$(printf '%s' "$body" | curl -s -o "$out" -w '%{http_code}' -X "$method" \
      -H @<(printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$GF_USER" "$GF_PASS" | base64 -w0)") \
      -H 'Content-Type: application/json' --data-binary @- "${GRAFANA_URL}${path}")
  else
    code=$(curl -s -o "$out" -w '%{http_code}' -X "$method" \
      -H @<(printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$GF_USER" "$GF_PASS" | base64 -w0)") \
      "${GRAFANA_URL}${path}")
  fi
  cat "$out"; rm -f "$out"
  [[ "$code" =~ ^[0-9]+$ ]] && (( code > 0 && code < 400 ))
}

# Aguarda o Grafana responder em /api/health (até 120s)
wait_grafana() {
  echo "➤ Aguardando o Grafana ficar disponível..."
  for _ in $(seq 1 60); do
    curl -sf "${GRAFANA_URL}/api/health" >/dev/null && return 0
    sleep 2
  done
  echo "❌ O Grafana não respondeu em ${GRAFANA_URL}. Verifique: journalctl -u grafana-server"
  exit 1
}

# ─────────────────────────────────────────────────────────────
# Perguntas iniciais
# ─────────────────────────────────────────────────────────────
read_password GF_NEW_PASS "Defina a senha do usuário 'admin' do Grafana"

ask_yes_no "Instalar o plugin Zabbix (${ZBX_PLUGIN_ID})?" S && INSTALL_ZBX=1 || INSTALL_ZBX=0

INSTALL_MCP=0
if ask_yes_no "Instalar o Grafana MCP Server (acesso de assistentes de IA ao Grafana)?" S; then
  INSTALL_MCP=1
  if ask_yes_no "  MCP em modo somente leitura (recomendado)?" S; then
    MCP_READONLY=1; MCP_SA_ROLE="Viewer"
  else
    MCP_READONLY=0; MCP_SA_ROLE="Editor"
  fi
  read -r -p "  Porta do MCP Server [padrão: 8000]: " MCP_PORT
  MCP_PORT=${MCP_PORT:-8000}
  if [[ ! "$MCP_PORT" =~ ^[0-9]+$ ]] || (( MCP_PORT < 1 || MCP_PORT > 65535 )); then
    echo "❌ Porta inválida: $MCP_PORT"
    exit 1
  fi
  if ask_yes_no "  Expor o MCP na rede (acesso de outras máquinas)? Se não, fica só em localhost" N; then
    MCP_EXPOSE=1
  else
    MCP_EXPOSE=0
  fi
fi

# ─────────────────────────────────────────────────────────────
# Instalação do Grafana
# ─────────────────────────────────────────────────────────────
echo "➤ Instalando dependências..."
dnf install -y curl jq tar openssl || { echo "❌ Erro ao instalar dependências."; exit 1; }

echo "➤ Configurando repositório oficial do Grafana..."
rpm --import https://rpm.grafana.com/gpg.key
cat > /etc/yum.repos.d/grafana.repo << 'EOF'
[grafana]
name=grafana
baseurl=https://rpm.grafana.com
repo_gpgcheck=1
enabled=1
gpgcheck=1
gpgkey=https://rpm.grafana.com/gpg.key
sslverify=1
sslcacert=/etc/pki/tls/certs/ca-bundle.crt
EOF

echo "➤ Instalando Grafana OSS..."
dnf install -y grafana || { echo "❌ Erro ao instalar o Grafana."; exit 1; }

systemctl daemon-reload
systemctl enable --now grafana-server
wait_grafana

# ▶ Senha do admin
GF_USER="admin"
GF_PASS="admin"
if gf_api GET /api/user >/dev/null; then
  echo "➤ Definindo a senha do usuário admin..."
  BODY=$(OLD="admin" NEW="$GF_NEW_PASS" jq -n '{oldPassword: env.OLD, newPassword: env.NEW, confirmNew: env.NEW}')
  if gf_api PUT /api/user/password "$BODY" >/dev/null; then
    GF_PASS="$GF_NEW_PASS"
    echo "  ✔ Senha do admin alterada."
  else
    echo "❌ Não foi possível alterar a senha do admin (verifique a política de senhas do Grafana)."
    exit 1
  fi
else
  # Grafana já existia com senha diferente da padrão
  echo "ℹ️ O admin do Grafana já não usa a senha padrão (instalação existente)."
  for _ in 1 2 3; do
    read -r -s -p "Digite a senha ATUAL do admin do Grafana: " GF_PASS; echo
    gf_api GET /api/user >/dev/null && break
    echo "❌ Senha incorreta."
    GF_PASS=""
  done
  [[ -z "$GF_PASS" ]] && { echo "❌ Não foi possível autenticar no Grafana."; exit 1; }
  echo "ℹ️ A senha atual foi mantida (a nova senha informada foi ignorada)."
fi
unset GF_NEW_PASS BODY

# ─────────────────────────────────────────────────────────────
# Plugin Zabbix
# ─────────────────────────────────────────────────────────────
if (( INSTALL_ZBX )); then
  echo "➤ Instalando plugin Zabbix para Grafana..."
  # 'grafana cli' (o antigo 'grafana-cli' foi descontinuado e falha no Grafana 13)
  if grafana cli plugins install "$ZBX_PLUGIN_ID" || grafana-cli plugins install "$ZBX_PLUGIN_ID"; then
    chown -R grafana:grafana /var/lib/grafana/plugins
    systemctl restart grafana-server
    wait_grafana
    if gf_api POST "/api/plugins/${ZBX_PLUGIN_ID}/settings" '{"enabled":true,"pinned":true}' >/dev/null; then
      echo "  ✔ Plugin Zabbix instalado e habilitado."
    else
      echo "⚠️ Plugin instalado, mas não foi possível habilitá-lo via API — habilite em Administração → Plugins."
    fi
  else
    echo "⚠️ Falha ao instalar o plugin Zabbix — a instalação do Grafana continua."
  fi
fi

# ─────────────────────────────────────────────────────────────
# Grafana MCP Server
# ─────────────────────────────────────────────────────────────
if (( INSTALL_MCP )); then
  echo "➤ Instalando Grafana MCP Server..."

  case "$(uname -m)" in
    x86_64)  ARCH_RE='(x86_64|amd64)' ;;
    aarch64) ARCH_RE='(arm64|aarch64)' ;;
    *) echo "❌ Arquitetura não suportada: $(uname -m)"; exit 1 ;;
  esac

  # Busca a última release e escolhe o pacote Linux da arquitetura atual
  REL_JSON=$(curl -fsSL https://api.github.com/repos/grafana/mcp-grafana/releases/latest) || {
    echo "❌ Não foi possível consultar as releases do mcp-grafana no GitHub."; exit 1; }
  MCP_TAG=$(jq -r '.tag_name' <<< "$REL_JSON")
  ASSET_NAME=$(jq -r --arg re "linux.*${ARCH_RE}.*\\.tar\\.gz$" \
    '[.assets[] | select(.name | test($re; "i"))][0].name // empty' <<< "$REL_JSON")
  ASSET_URL=$(jq -r --arg n "$ASSET_NAME" '.assets[] | select(.name == $n) | .browser_download_url' <<< "$REL_JSON")
  SUM_URL=$(jq -r '[.assets[] | select(.name | test("checksums.*\\.txt$"; "i"))][0].browser_download_url // empty' <<< "$REL_JSON")

  if [[ -z "$ASSET_NAME" || -z "$ASSET_URL" ]]; then
    echo "❌ Pacote Linux/$(uname -m) não encontrado na release $MCP_TAG do mcp-grafana."
    exit 1
  fi

  TMP_DIR=$(mktemp -d)
  echo "➤ Baixando $ASSET_NAME ($MCP_TAG)..."
  curl -fsSL -o "$TMP_DIR/$ASSET_NAME" "$ASSET_URL" || { echo "❌ Falha no download."; rm -rf "$TMP_DIR"; exit 1; }

  if [[ -n "$SUM_URL" ]]; then
    echo "➤ Verificando checksum SHA256..."
    curl -fsSL -o "$TMP_DIR/checksums.txt" "$SUM_URL"
    if ! (cd "$TMP_DIR" && grep -E "[[:space:]]\*?${ASSET_NAME}\$" checksums.txt | sha256sum -c -); then
      echo "❌ Checksum inválido para $ASSET_NAME — abortando."
      rm -rf "$TMP_DIR"; exit 1
    fi
  else
    echo "⚠️ Release sem arquivo de checksums — verificação SHA256 ignorada."
  fi

  mkdir -p "$TMP_DIR/x"
  tar -xzf "$TMP_DIR/$ASSET_NAME" -C "$TMP_DIR/x"
  BIN_PATH=$(find "$TMP_DIR/x" -type f -name mcp-grafana | head -n 1)
  [[ -z "$BIN_PATH" ]] && { echo "❌ Binário mcp-grafana não encontrado no pacote."; rm -rf "$TMP_DIR"; exit 1; }
  install -m 0755 "$BIN_PATH" "$MCP_BIN"
  rm -rf "$TMP_DIR"
  echo "  ✔ $("$MCP_BIN" --version 2>/dev/null || echo "mcp-grafana $MCP_TAG") instalado em $MCP_BIN"

  # ▶ Usuário de sistema dedicado
  id "$MCP_USER" &>/dev/null || useradd --system --no-create-home --shell /sbin/nologin "$MCP_USER"

  # ▶ Service account no Grafana (reaproveita se já existir)
  echo "➤ Configurando service account '$MCP_SA_NAME' (papel: $MCP_SA_ROLE)..."
  SA_ID=$(gf_api GET "/api/serviceaccounts/search?query=${MCP_SA_NAME}" \
    | jq -r --arg n "$MCP_SA_NAME" '.serviceAccounts[]? | select(.name == $n) | .id' | head -n 1)
  if [[ -n "$SA_ID" ]]; then
    gf_api PATCH "/api/serviceaccounts/${SA_ID}" "{\"role\":\"${MCP_SA_ROLE}\"}" >/dev/null
    echo "  ✔ Service account existente reaproveitada (id $SA_ID)."
  else
    SA_ID=$(gf_api POST /api/serviceaccounts \
      "{\"name\":\"${MCP_SA_NAME}\",\"role\":\"${MCP_SA_ROLE}\",\"isDisabled\":false}" | jq -r '.id // empty')
    [[ -z "$SA_ID" ]] && { echo "❌ Não foi possível criar a service account no Grafana."; exit 1; }
    echo "  ✔ Service account criada (id $SA_ID)."
  fi

  SA_TOKEN=$(gf_api POST "/api/serviceaccounts/${SA_ID}/tokens" \
    "{\"name\":\"${MCP_SA_NAME}-$(date +%Y%m%d%H%M%S)\",\"secondsToLive\":0}" | jq -r '.key // empty')
  [[ -z "$SA_TOKEN" ]] && { echo "❌ Não foi possível gerar o token da service account."; exit 1; }

  # ▶ Arquivos de configuração (token do Grafana + token de acesso ao MCP)
  install -d -m 0750 -o root -g "$MCP_USER" "$MCP_CONF_DIR"
  ( umask 027; printf '%s\n' "$SA_TOKEN" > "$MCP_CONF_DIR/token" )
  chown root:"$MCP_USER" "$MCP_CONF_DIR/token"; chmod 0640 "$MCP_CONF_DIR/token"
  unset SA_TOKEN

  # Reaproveita o token de acesso ao MCP se já existir (não quebra clientes já configurados)
  MCP_SERVER_TOKEN=""
  [[ -f "$MCP_CONF_DIR/mcp-grafana.env" ]] && \
    MCP_SERVER_TOKEN=$(awk -F= '/^MCP_GRAFANA_SERVER_TOKEN=/{print $2}' "$MCP_CONF_DIR/mcp-grafana.env")
  [[ -z "$MCP_SERVER_TOKEN" ]] && MCP_SERVER_TOKEN=$(openssl rand -hex 32)

  ( umask 077; cat > "$MCP_CONF_DIR/mcp-grafana.env" << EOF
GRAFANA_URL=${GRAFANA_URL}
GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE=${MCP_CONF_DIR}/token
MCP_GRAFANA_SERVER_TOKEN=${MCP_SERVER_TOKEN}
EOF
  )

  # ▶ Flags do serviço
  if (( MCP_EXPOSE )); then
    MCP_ADDRESS="0.0.0.0:${MCP_PORT}"
    # Acesso por IP/hostname: libera o Host header (o acesso continua exigindo o Bearer token)
    MCP_FLAGS="--allowed-hosts *"
  else
    MCP_ADDRESS="127.0.0.1:${MCP_PORT}"
    MCP_FLAGS=""
  fi
  (( MCP_READONLY )) && MCP_FLAGS="$MCP_FLAGS --disable-write"

  echo "➤ Criando serviço systemd mcp-grafana..."
  cat > /etc/systemd/system/mcp-grafana.service << EOF
[Unit]
Description=Grafana MCP Server
After=network-online.target grafana-server.service
Wants=network-online.target

[Service]
Type=simple
User=${MCP_USER}
Group=${MCP_USER}
EnvironmentFile=${MCP_CONF_DIR}/mcp-grafana.env
ExecStart=${MCP_BIN} -t streamable-http --address ${MCP_ADDRESS} ${MCP_FLAGS}
StateDirectory=mcp-grafana
WorkingDirectory=/var/lib/mcp-grafana
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable mcp-grafana
  systemctl restart mcp-grafana

  echo "➤ Verificando o MCP Server..."
  MCP_OK=0
  for _ in $(seq 1 15); do
    curl -sf "http://127.0.0.1:${MCP_PORT}/healthz" >/dev/null && { MCP_OK=1; break; }
    sleep 1
  done
  if (( MCP_OK )); then
    echo "  ✔ MCP Server respondendo na porta ${MCP_PORT}."
  else
    echo "⚠️ O MCP Server não respondeu em /healthz. Últimas linhas do log:"
    journalctl -u mcp-grafana -n 20 --no-pager
  fi
fi

# ─────────────────────────────────────────────────────────────
# Resumo
# ─────────────────────────────────────────────────────────────
SERVER_IP=$(hostname -I | awk '{print $1}')
echo ""
echo "✅ Instalação concluída em $OS_ID!"
echo ""
echo "  Grafana:   http://${SERVER_IP}:3000   (usuário: admin)"
(( INSTALL_ZBX )) && echo "  Plugin Zabbix: configure o datasource em Conexões → Data sources → Zabbix"

if (( INSTALL_MCP )); then
  (( MCP_EXPOSE )) && MCP_HOST="$SERVER_IP" || MCP_HOST="127.0.0.1"
  (( MCP_READONLY )) && MCP_MODE="somente leitura" || MCP_MODE="leitura e escrita"
  echo ""
  echo "  MCP Server: http://${MCP_HOST}:${MCP_PORT}/mcp   ($MCP_MODE)"
  echo "  Token de acesso (Bearer): ${MCP_SERVER_TOKEN}"
  echo "  (guardado em ${MCP_CONF_DIR}/mcp-grafana.env)"
  echo ""
  echo "  Exemplo para adicionar no Claude Code:"
  echo "    claude mcp add --transport http grafana http://${MCP_HOST}:${MCP_PORT}/mcp \\"
  echo "      --header \"Authorization: Bearer ${MCP_SERVER_TOKEN}\""
  if (( MCP_EXPOSE )); then
    echo ""
    echo "  ⚠️ O MCP está exposto em HTTP sem TLS: use apenas em rede interna/VPN"
    echo "     ou coloque um proxy reverso com HTTPS na frente."
  fi
fi
