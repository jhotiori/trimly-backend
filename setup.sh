#!/usr/bin/env bash
# Rodar como usuário normal (ubuntu), não root: bash setup.sh
# Idempotente: pode rodar várias vezes e pula o que já está pronto (swap, pacotes e bun).
set -eo pipefail

# ==============================================================================
# 0. VARIAVEIS E HELPERS (Valores fixos e funcoes de apoio)
# - Agrupa todos os valores que se repetem ou podem mudar.
# - Define as funcoes usadas pelos passos abaixo.
# - Garante que os clones sejam apagados mesmo se o script falhar.
# ==============================================================================

# Geral
TOTAL_STEPS=9

# Swap
SWAP_FILE=/swapfile
SWAP_SIZE=2G

# Pacotes
APT_PACKAGES="openjdk-17-jdk postgresql postgresql-contrib apache2 git curl unzip"
BUN_INSTALL_URL=https://bun.sh/install
export PATH="$HOME/.bun/bin:$PATH"

# Rede
PUBLIC_IP_URL=http://checkip.amazonaws.com

# Repositorios
BACKEND_REPO=https://github.com/jhotiori/trimly-backend.git
FRONTEND_REPO=https://github.com/jhotiori/trimly-frontend.git

# Pastas
BACKEND_SRC_DIR="$HOME/trimly-backend"
FRONTEND_SRC_DIR="$HOME/trimly-frontend"
BACKEND_APP_DIR="$HOME/app-backend"
FRONTEND_DIST_DIR=dist/trimly-frontend/browser
WEB_ROOT=/var/www/html

# Banco de dados
DB_NAME=trimly
DB_USER=trimly
DB_HOST=localhost
DB_PORT=5432

# Backend
APP_JAR_NAME=application.jar
APP_JAR="$BACKEND_APP_DIR/$APP_JAR_NAME"
APP_ENV_FILE="$BACKEND_APP_DIR/.env"
SPRING_PROFILE=production
JWT_ISSUER=trimly-auth-api
JWT_EXPIRY_SECONDS=28800

# Maven (pula testes, relatorios e verificacoes que nao mudam o jar)
MAVEN_FLAGS=(
  -Pproduction
  -Dmaven.test.skip=true -Dmaven.javadoc.skip=true -Dmaven.source.skip=true
  -Djacoco.skip=true -Dspotless.check.skip=true -Dcheckstyle.skip=true
  -Dspotbugs.skip=true -Dpmd.skip=true -Denforcer.skip=true
)

# Frontend (o Angular CLI nao precisa perguntar de analytics nem checar versao nova)
export NG_CLI_ANALYTICS=false
export NG_DISABLE_VERSION_CHECK=1

# Apache
APACHE_CONF=/etc/apache2/conf-available/trimly.conf
APACHE_CONF_NAME=trimly
APACHE_MODULES="headers deflate brotli"

# Servico
SERVICE_NAME=trimly
SERVICE_FILE="/etc/systemd/system/$SERVICE_NAME.service"
JAVA_BIN=/usr/bin/java
# JVM enxuta: SerialGC, 60% da RAM (sobra para Apache e PostgreSQL), reinicia via systemd em OOM
JAVA_OPTS="-XX:+UseSerialGC -Xss512k -XX:MaxRAMPercentage=60 -XX:+ExitOnOutOfMemoryError"

# log <mensagem>
log() { echo ">>> [$(basename "$0")]: $*"; }

# step <numero> <TAG> <mensagem>
step() { log "($1/$TOTAL_STEPS) | @$2: $3"; }

# mute <comando>: esconde saida e erros | mute_out <comando>: esconde so a saida
mute() { "$@" > /dev/null 2>&1; }
mute_out() { "$@" > /dev/null; }

# has_cmd <comando>: true se o comando existe
has_cmd() { mute command -v "$1"; }

# run_psql <args do psql>
run_psql() { (cd / && sudo -u postgres psql -q "$@"); }

# Apaga os clones mesmo se o script falhar no meio
cleanup_sources() { rm -rf "$BACKEND_SRC_DIR" "$FRONTEND_SRC_DIR"; }
trap cleanup_sources EXIT

# ==============================================================================
# 1. SWAP (Memoria extra para os builds nao travarem)
# - Confere se o swapfile ja esta ativo e pula se estiver.
# - Senao, cria o arquivo, formata e ativa.
# - Registra no fstab para voltar depois de reiniciar.
# ==============================================================================

step 1 "SWAP" "Verificando $SWAP_FILE ($SWAP_SIZE)"

if swapon --show=NAME --noheadings | grep -q "^$SWAP_FILE\$"; then
  step 1 "SWAP" "Ja ativo, pulando!"
else
  sudo rm -f "$SWAP_FILE"
  sudo fallocate -l "$SWAP_SIZE" "$SWAP_FILE"
  sudo chmod 600 "$SWAP_FILE"

  mute_out sudo mkswap "$SWAP_FILE"
  sudo swapon "$SWAP_FILE"

  grep -q "^$SWAP_FILE " /etc/fstab || echo "$SWAP_FILE none swap sw 0 0" | sudo tee -a /etc/fstab > /dev/null
  step 1 "SWAP" "Criado $SWAP_FILE com $SWAP_SIZE & ativado!"
fi

# ==============================================================================
# 2. LIMPEZA (Para o servico e apaga restos da ultima vez)
# - Para a API e mata qualquer processo solto do jar.
# - Apaga os clones, a pasta do jar e os arquivos do site.
# ==============================================================================

step 2 "LIMPEZA" "Parando a API e apagando pastas antigas (clones, jar e site)"

mute sudo systemctl stop "$SERVICE_NAME" || true
mute pkill -f "$APP_JAR_NAME" || true

cleanup_sources
rm -rf "$BACKEND_APP_DIR"
sudo rm -rf "${WEB_ROOT:?}"/*

step 2 "LIMPEZA" "Concluida!"

# ==============================================================================
# 3. PACOTES (Instala o que estiver faltando)
# - Lista quais pacotes apt ainda nao estao instalados.
# - So roda apt update e install se faltar algum.
# - Instala o bun se ele ainda nao existir.
# ==============================================================================

step 3 "PACOTES" "Verificando pacotes apt ($APT_PACKAGES)"

MISSING_PACKAGES=""
for package in $APT_PACKAGES; do
  mute dpkg -s "$package" || MISSING_PACKAGES="$MISSING_PACKAGES $package"
done

if [ -n "$MISSING_PACKAGES" ]; then
  step 3 "PACOTES" "Instalando faltantes:$MISSING_PACKAGES"
  sudo apt-get update -qq
  mute_out sudo apt-get install -y -qq --no-install-recommends $MISSING_PACKAGES
  sudo apt-get clean
  step 3 "PACOTES" "Pacotes apt instalados!"
else
  step 3 "PACOTES" "Pacotes apt ja instalados, pulando!"
fi

if has_cmd bun; then
  step 3 "PACOTES" "bun ja instalado, pulando!"
else
  step 3 "PACOTES" "Instalando bun"
  curl -fsSL "$BUN_INSTALL_URL" | mute_out bash
  step 3 "PACOTES" "bun instalado!"
fi

# ==============================================================================
# 4. BANCO (Cria o usuario e recria o database)
# - Gera uma senha nova para o usuario do banco.
# - Cria o usuario ou atualiza a senha se ele ja existir.
# - Recria o database do zero para o Flyway aplicar as migrations limpas.
# ==============================================================================

step 4 "BANCO" "Gerando senha do usuario '$DB_USER' (nova a cada execucao)"

DB_PASSWORD=$(openssl rand -hex 16)

if [ "$(run_psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'")" = 1 ]; then
  run_psql -c "ALTER USER $DB_USER WITH PASSWORD '$DB_PASSWORD';"
  step 4 "BANCO" "Usuario '$DB_USER' ja existia, senha atualizada!"
else
  run_psql -c "CREATE USER $DB_USER WITH PASSWORD '$DB_PASSWORD';"
  step 4 "BANCO" "Usuario '$DB_USER' criado!"
fi

# O Flyway falha com "checksum mismatch" se uma migration ja aplicada mudar, entao o banco volta do zero
run_psql -c "DROP DATABASE IF EXISTS $DB_NAME;"
run_psql -c "CREATE DATABASE $DB_NAME OWNER $DB_USER;"
step 4 "BANCO" "Database '$DB_NAME' recriado do zero!"

# ==============================================================================
# 5. IP PUBLICO (Descobre o IP da instancia)
# - Consulta o IP publico da instancia.
# - Usa o IP depois no CORS do backend e na mensagem final.
# ==============================================================================

step 5 "IP" "Consultando IP publico ($PUBLIC_IP_URL)"

PUBLIC_IP=$(curl -fs --max-time 10 --retry 2 "$PUBLIC_IP_URL")

step 5 "IP" "IP publico: $PUBLIC_IP"

# ==============================================================================
# 6. BACKEND (Baixa, compila e configura a API)
# - Clona o repositorio e compila o jar com o Maven.
# - Copia so o jar final e apaga o clone.
# - Gera o .env com as credenciais do banco e um JWT novo.
# ==============================================================================

step 6 "BACKEND" "Clonando e compilando (pode demorar alguns minutos)"

git clone -q --depth 1 "$BACKEND_REPO" "$BACKEND_SRC_DIR"
chmod +x "$BACKEND_SRC_DIR/mvnw"

(cd "$BACKEND_SRC_DIR" && ./mvnw -B -q package "${MAVEN_FLAGS[@]}")
mkdir -p "$BACKEND_APP_DIR"

cp "$BACKEND_SRC_DIR"/target/*.jar "$APP_JAR"
rm -rf "$BACKEND_SRC_DIR"

step 6 "BACKEND" "Compilado em $APP_JAR!"

cat > "$APP_ENV_FILE" <<EOF
SPRING_PROFILES_ACTIVE=$SPRING_PROFILE
DB_URL=jdbc:postgresql://$DB_HOST:$DB_PORT/$DB_NAME
DB_USER=$DB_USER
DB_PASSWORD=$DB_PASSWORD
JWT_SECRET=$(openssl rand -hex 32)
JWT_ISSUER=$JWT_ISSUER
JWT_EXPIRY=$JWT_EXPIRY_SECONDS
CORS_ORIGIN=http://$PUBLIC_IP
EOF
chmod 600 "$APP_ENV_FILE"

step 6 "BACKEND" "Gerado $APP_ENV_FILE!"

# ==============================================================================
# 7. FRONTEND (Baixa, compila e publica o site)
# - Clona o repositorio e instala as dependencias com o bun.
# - Compila o Angular em modo producao.
# - Copia o resultado para o Apache e apaga o clone.
# ==============================================================================

step 7 "FRONTEND" "Clonando e compilando (pode demorar alguns minutos)"

git clone -q --depth 1 "$FRONTEND_REPO" "$FRONTEND_SRC_DIR"
(cd "$FRONTEND_SRC_DIR" && bun install --frozen-lockfile --no-progress --no-summary && bun run build)

sudo cp -r "$FRONTEND_SRC_DIR/$FRONTEND_DIST_DIR"/* "$WEB_ROOT/"
rm -rf "$FRONTEND_SRC_DIR"

step 7 "FRONTEND" "Compilado e copiado para $WEB_ROOT!"

# ==============================================================================
# 8. APACHE (Serve o site com cache e compressao)
# - Ativa os modulos de header e compressao.
# - Grava a config: rotas do Angular, cache longo e compressao de texto.
# - Valida a config e reinicia o Apache.
# ==============================================================================

step 8 "APACHE" "Configurando modulos ($APACHE_MODULES) e cache"

mute_out sudo a2enmod -q $APACHE_MODULES
sudo tee "$APACHE_CONF" > /dev/null <<EOF
# Manda arquivos direto pelo kernel, sem copiar para a memoria do Apache
EnableSendfile On

<Directory $WEB_ROOT>
    # Rotas do Angular caem no index.html
    FallbackResource /index.html

    # Site estatico: sem listagem de pasta e sem procurar .htaccess a cada request
    Options -Indexes +FollowSymLinks
    AllowOverride None

    # Compressao de texto
    AddOutputFilterByType BROTLI_COMPRESS;DEFLATE text/html text/css text/javascript application/javascript application/json application/manifest+json image/svg+xml

    # Arquivos com hash no nome nunca mudam; index.html sempre revalida
    <FilesMatch "\.(js|css|woff2?|ttf|svg|png|jpe?g|webp|avif|ico)$">
        Header set Cache-Control "public, max-age=31536000, immutable"
    </FilesMatch>
    <Files "index.html">
        Header set Cache-Control "no-cache"
    </Files>
</Directory>
EOF

mute_out sudo a2enconf "$APACHE_CONF_NAME"
sudo apache2ctl configtest
sudo systemctl restart apache2

step 8 "APACHE" "Reiniciado!"

# ==============================================================================
# 9. SERVICO (Sobe a API por ultimo, com a RAM livre)
# - Cria o servico systemd da API.
# - Habilita para iniciar junto com a maquina.
# - Inicia por ultimo, depois que os builds liberaram a memoria.
# ==============================================================================

step 9 "SERVICO" "Criando $SERVICE_NAME.service"

sudo tee "$SERVICE_FILE" > /dev/null <<EOF
[Unit]
Description=Trimly backend
After=postgresql.service

[Service]
User=$USER
WorkingDirectory=$BACKEND_APP_DIR
EnvironmentFile=$APP_ENV_FILE
ExecStart=$JAVA_BIN $JAVA_OPTS -jar $APP_JAR
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl --quiet enable --now "$SERVICE_NAME"

step 9 "SERVICO" "Iniciado (logs: journalctl -u $SERVICE_NAME -f)!"

log "SETUP FEITO COM SUCESSO! Hosteado em: http://$PUBLIC_IP"
