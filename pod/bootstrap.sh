#!/bin/bash
# Sets up the lab on the machine it runs on. Safe to run again.
#   --reset   drop the LiteLLM database and Open WebUI data first
set -euo pipefail

LAB=/workspace/lab
APP=$LAB/app
RUN=$LAB/run
RENDERED=$LAB/rendered
LOGS=/workspace/logs
SECRETS=$LAB/secrets.env
SUPERVISOR_CONF=$RENDERED/supervisord.conf
RESET=false
[[ ${1:-} == --reset ]] && RESET=true

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root"
mkdir -p "$LAB" "$RUN" "$RENDERED" "$LOGS" "$LAB/venvs" "$LAB/home"
umask 022

touch "$SECRETS"; chmod 600 "$SECRETS" "$LAB/lab.env"
load_env() { set -a; source "$SECRETS"; source "$LAB/lab.env"; set +a; }
load_env

step "System packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq python3 python3-venv python3-pip postgresql supervisor tmux jq \
  curl git nano htop tzdata zstd openssl >/dev/null
ln -fs "/usr/share/zoneinfo/$TZ" /etc/localtime

if ! command -v ollama >/dev/null; then
  step "Installing Ollama $OLLAMA_VERSION"
  curl -fsSL https://ollama.com/install.sh | OLLAMA_VERSION="$OLLAMA_VERSION" sh
fi

step "Secrets"
secret() { # name, value-generating command
  [[ -n ${!1:-} ]] && return 0
  printf '%s=%q\n' "$1" "$(eval "$2")" >> "$SECRETS"
  load_env
}
secret LITELLM_MASTER_KEY 'echo sk-$(openssl rand -hex 24)'
secret WEBUI_ADMIN_PASSWORD 'openssl rand -hex 8'
secret WEBUI_SECRET_KEY 'openssl rand -hex 32'
secret PG_PASSWORD 'openssl rand -hex 16'

if [[ ! -f $LAB/participants.csv ]]; then : > "$LAB/participants.csv"; fi
chmod 600 "$LAB/participants.csv"
for i in $(seq 1 "$PARTICIPANT_COUNT"); do
  email="participant$i@$PARTICIPANT_DOMAIN"
  grep -q "^$email," "$LAB/participants.csv" || echo "$email,$(openssl rand -hex 5)" >> "$LAB/participants.csv"
done

step "Python environments (slow the first time)"
venv() { # name, spec string, install command
  local dir=$LAB/venvs/$1 stamp=$LAB/venvs/$1/.spec
  [[ -f $stamp && $(<"$stamp") == "$2" ]] && { echo "$1: up to date"; return 0; }
  echo "$1: installing"
  rm -rf "$dir"
  python3 -m venv "$dir"
  "$dir/bin/pip" install -q --upgrade pip
  "$3" "$dir"
  echo "$2" > "$stamp"
}
install_litellm() {
  "$1/bin/pip" install -q "litellm[proxy]==$LITELLM_VERSION" "prisma==$PRISMA_PY_VERSION"
  local schema
  schema=$("$1/bin/python" -c 'import litellm_proxy_extras, os; print(os.path.join(os.path.dirname(litellm_proxy_extras.__file__), "schema.prisma"))')
  HOME=$LAB/home PATH=$1/bin:$PATH "$1/bin/prisma" generate --schema "$schema"
}
install_openwebui() {
  # Without a GPU, avoid downloading the much larger CUDA build of torch.
  command -v nvidia-smi >/dev/null || "$1/bin/pip" install -q torch --index-url https://download.pytorch.org/whl/cpu
  "$1/bin/pip" install -q "open-webui==$OPENWEBUI_VERSION" psycopg2-binary
}
install_demo() { "$1/bin/pip" install -q -r "$LAB/demo/requirements.txt"; }

venv litellm "litellm=$LITELLM_VERSION prisma=$PRISMA_PY_VERSION" install_litellm
venv openwebui "openwebui=$OPENWEBUI_VERSION" install_openwebui
if [[ $ENABLE_DEMO == true ]]; then
  [[ -d $LAB/demo/.git ]] || git clone -q "$DEMO_REPO" "$LAB/demo"
  git -C "$LAB/demo" fetch -q origin
  git -C "$LAB/demo" checkout -qf "$DEMO_REF"
  venv demo "demo=$DEMO_REF" install_demo
  cat > "$LAB/demo/llm-config.yaml" <<YAML
default_model: openai/model-derestricted
models:
  - model_name: lab
    model: openai/model-derestricted
YAML
fi

step "Configuration"
cp "$APP/litellm.yaml" "$RENDERED/litellm.yaml"
rm -rf "$RENDERED/__pycache__"
cp "$APP"/hooks/*.py "$RENDERED/"   # LiteLLM loads callbacks from beside its config

runner() { # service name; script body on stdin
  local files="source $SECRETS; source $LAB/lab.env"
  # The deliberately vulnerable demo gets no secrets in its environment.
  [[ $1 == demo ]] && files="source $LAB/lab.env; unset LITELLM_MASTER_KEY WEBUI_ADMIN_PASSWORD"
  { printf '#!/bin/bash\nset -euo pipefail\nset -a; %s; set +a\n' "$files"; cat; } > "$RUN/$1.sh"
  chmod 700 "$RUN/$1.sh"
}
PG_BIN=$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)
PG_VER=$(basename "$(dirname "$PG_BIN")")

runner ollama <<'SH'
export OLLAMA_HOST=127.0.0.1:11434 OLLAMA_MODELS=/workspace/lab/ollama
exec ollama serve
SH
runner litellm <<'SH'
export HOME=/workspace/lab/home PATH=/workspace/lab/venvs/litellm/bin:$PATH
export DATABASE_URL="postgresql://litellm:${PG_PASSWORD}@127.0.0.1:5432/litellm"
export PYTHONPATH=/workspace/lab/rendered PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
extra=()
[[ $LITELLM_VERBOSE == true ]] && extra=(--detailed_debug)
cd /workspace/lab/rendered
exec litellm --config litellm.yaml --host 0.0.0.0 --port "$LITELLM_PORT" "${extra[@]}"
SH
runner openwebui <<'SH'
export HOME=/workspace/lab/home DATA_DIR=/workspace/lab/openwebui-data PYTHONUNBUFFERED=1
export OPENAI_API_BASE_URL="http://127.0.0.1:${LITELLM_PORT}/v1"
export OPENAI_API_KEY="$(cat /workspace/lab/openwebui.key)"
export OLLAMA_BASE_URL=http://127.0.0.1:11434
export ENABLE_PERSISTENT_CONFIG=False ENABLE_SIGNUP=False BYPASS_MODEL_ACCESS_CONTROL=True
export WEBUI_ADMIN_NAME=Admin
cd /workspace/lab
exec /workspace/lab/venvs/openwebui/bin/open-webui serve --host 0.0.0.0 --port "$OPENWEBUI_PORT"
SH
runner demo <<'SH'
export HOME=/workspace/lab/home model_name=lab PYTHONUNBUFFERED=1
export OPENAI_API_BASE="http://127.0.0.1:${LITELLM_PORT}/v1"
export OPENAI_API_KEY="$(cat /workspace/lab/openwebui.key)"
cd /workspace/lab/demo
exec /workspace/lab/venvs/demo/bin/streamlit run main.py --server.headless true \
  --server.address "$DEMO_BIND" --server.port "$DEMO_PORT"
SH

SERVICES=(postgres ollama litellm openwebui)
[[ $ENABLE_DEMO == true ]] && SERVICES+=(demo)
{
  cat <<CONF
[unix_http_server]
file=/run/lab-supervisor.sock
chmod=0700
[supervisord]
logfile=$LOGS/supervisord.log
pidfile=/run/lab-supervisor.pid
[rpcinterface:supervisor]
supervisor.rpcinterface_factory=supervisor.rpcinterface:make_main_rpcinterface
[supervisorctl]
serverurl=unix:///run/lab-supervisor.sock
CONF
  for s in "${SERVICES[@]}"; do
    if [[ $s == postgres ]]; then
      cmd="$PG_BIN/postgres -D /var/lib/postgresql/$PG_VER/main -c config_file=/etc/postgresql/$PG_VER/main/postgresql.conf"
      user=postgres
    else
      cmd="$RUN/$s.sh"; user=root
    fi
    cat <<CONF
[program:$s]
command=$cmd
user=$user
autostart=false
autorestart=true
startsecs=3
stopasgroup=true
killasgroup=true
stopsignal=INT
redirect_stderr=true
stdout_logfile=$LOGS/$s.log
stdout_logfile_maxbytes=20MB
stdout_logfile_backups=3
CONF
  done
} > "$SUPERVISOR_CONF"

ctl() { supervisorctl -c "$SUPERVISOR_CONF" "$@"; }
if ctl pid >/dev/null 2>&1; then
  ctl stop all >/dev/null
  ctl reread >/dev/null; ctl update >/dev/null
else
  install -d -o postgres -g postgres /var/run/postgresql
  env -i PATH="$PATH" HOME=/root LANG=C.UTF-8 supervisord -c "$SUPERVISOR_CONF"
fi
start() { ctl start "$1" || { tail -n 30 "$LOGS/$1.log"; die "$1 did not start"; }; }
wait_for() { # service, seconds, command...
  local s=$1 n=$2; shift 2
  for ((i = 0; i < n; i += 2)); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done
  tail -n 40 "$LOGS/$s.log"; die "$s not ready after ${n}s (see $LOGS/$s.log)"
}

step "PostgreSQL"
start postgres
wait_for postgres 60 pg_isready -h 127.0.0.1
psql_admin() { su postgres -c "psql -v ON_ERROR_STOP=1 -qAt"; }
if $RESET; then
  echo "reset: dropping database and Open WebUI data"
  echo "DROP DATABASE IF EXISTS litellm;" | psql_admin
  rm -rf "$LAB/openwebui-data" "$LAB/openwebui.key"
fi
echo "SELECT 1 FROM pg_roles WHERE rolname='litellm'" | psql_admin | grep -q 1 || echo "CREATE ROLE litellm LOGIN;" | psql_admin
echo "ALTER ROLE litellm PASSWORD '$PG_PASSWORD';" | psql_admin
echo "SELECT 1 FROM pg_database WHERE datname='litellm'" | psql_admin | grep -q 1 || echo "CREATE DATABASE litellm OWNER litellm;" | psql_admin

step "Ollama and models"
start ollama
export OLLAMA_HOST=127.0.0.1:11434
wait_for ollama 60 ollama list
quiet() { # run a command with progress bars; show its output only if it fails
  "$@" > "$LOGS/models.log" 2>&1 || { tail -c 2000 "$LOGS/models.log"; die "failed: $*"; }
}
model() { # lab name, source model
  echo "$1 <- $2"
  quiet ollama pull "$2"
  printf 'FROM %s\nPARAMETER num_ctx %s\n' "$2" "$NUM_CTX" > "$RENDERED/Modelfile.$1"
  quiet ollama create "$1" -f "$RENDERED/Modelfile.$1"
}
model lab-main "$MODEL_MAIN"
model lab-uncensored "$MODEL_UNCENSORED"
model lab-guard "$MODEL_GUARD"

step "LiteLLM"
start litellm
wait_for litellm 600 curl -fsS "http://127.0.0.1:$LITELLM_PORT/health/liveliness"
api() { # path, json body
  curl -fsS -X POST "http://127.0.0.1:$LITELLM_PORT$1" -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' -d "$2"
}
key_works() { [[ -s $LAB/openwebui.key ]] && curl -fsS "http://127.0.0.1:$LITELLM_PORT/v1/models" -H "Authorization: Bearer $(<"$LAB/openwebui.key")" >/dev/null 2>&1; }
if ! key_works; then
  api /key/delete '{"key_aliases":["openwebui"]}' >/dev/null 2>&1 || true
  (umask 077; api /key/generate '{"key_alias":"openwebui"}' | jq -er .key > "$LAB/openwebui.key")
fi

step "Open WebUI (first start downloads extra files)"
start openwebui
WEBUI=http://127.0.0.1:$OPENWEBUI_PORT
wait_for openwebui 900 curl -fsS "$WEBUI/health"
token=$(curl -fsS -X POST "$WEBUI/api/v1/auths/signin" -H 'Content-Type: application/json' \
  -d "$(jq -n --arg e "$WEBUI_ADMIN_EMAIL" --arg p "$WEBUI_ADMIN_PASSWORD" '{email:$e,password:$p}')" | jq -er .token) \
  || die "could not sign in to Open WebUI as $WEBUI_ADMIN_EMAIL (try --reset)"
n=0
while IFS=, read -r email password; do
  n=$((n + 1))
  body=$(jq -n --arg e "$email" --arg p "$password" --arg n "Participant $n" '{email:$e,password:$p,name:$n,role:"user"}')
  code=$(curl -s -o /tmp/add.json -w '%{http_code}' -X POST "$WEBUI/api/v1/auths/add" -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d "$body")
  [[ $code == 200 ]] || grep -qiE 'taken|already' /tmp/add.json || die "adding $email failed: HTTP $code $(cat /tmp/add.json)"
done < "$LAB/participants.csv"
echo "$n participant accounts present"

if [[ $ENABLE_DEMO == true ]]; then
  step "Demo agent"
  start demo
  wait_for demo 180 curl -fsS "http://127.0.0.1:$DEMO_PORT/_stcore/health"
fi

step "Log viewer"
tmux kill-session -t workshop 2>/dev/null || true
tmux new-session -d -s workshop -n all "tail -n 50 -F $LOGS/litellm.log"
tmux split-window -t workshop:all -v "tail -n 50 -F $LOGS/openwebui.log"
tmux split-window -t workshop:all -v "tail -n 20 -F $LOGS/ollama.log"
tmux select-layout -t workshop:all even-vertical
for s in "${SERVICES[@]}"; do tmux new-window -t workshop -n "$s" "tail -n 200 -F $LOGS/$s.log"; done
tmux set-option -t workshop mouse on
tmux set-option -t workshop history-limit 5000
tmux select-window -t workshop:all

step "Done"
ctl status
