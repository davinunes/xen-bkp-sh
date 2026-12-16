#!/bin/bash
#
# Função: envia ao FTP os XVA já exportados no staging (sob demanda).
#
# O exporta-vm-stream-silent.sh com XEN_UPLOAD_AFTER_EXPORT=0 grava apenas o
# .xva local e um .xva.meta. Este script lista/valida esses arquivos e faz o
# upload com retry, retomada (curl -C -) e conferência de tamanho.
#
# Uso:
#   ./envia-staging.sh [opções]
#
# Opções:
#   --list                Lista os XVA prontos no staging e sai.
#   --all                 Envia todos os XVA prontos.
#   --file NOME           Envia apenas um arquivo (pode repetir). Aceita com
#                         ou sem o sufixo .xva.
#   --dir DIR             Pasta do staging (padrão: STAGING_DIR, XEN_TMP_DIR
#                         ou /mnt/xva-staging).
#   --config ARQUIVO      Carrega FTP_IP, FTP_PORT, FTP_USER, FTP_PASS, etc.
#   --yes, -y             Não pede confirmação.
#   --dry-run             Mostra o que seria enviado, sem enviar nada.
#   --stop-on-error       Para no primeiro erro.
#   --allow-unmarked      Aceita XVA antigo sem .meta (legado).
#   --no-sync             Não executa sync do arquivo antes do envio.
#   --help, -h            Mostra esta ajuda.
#
# Sem --list/--all/--file: lista e pergunta se envia todos (se houver terminal).
#
# Variáveis:
#   FTP_IP FTP_PORT FTP_USER FTP_PASS FTP_DIR FTP_IP_FAMILY
#   STAGING_DIR (ou XEN_TMP_DIR) XEN_REPO_DIR
#   FTP_CONNECT_WAIT UPLOAD_RETRY_WAIT FTP_RETRY_DELAY FTP_RETRY_MAX_DELAY
#   STAGING_MIN_AGE  segundos mínimos para aceitar .xva sem .meta (padrão 300)
#   STAGING_SYNC     1 (padrão) = sync do arquivo antes do envio; 0 = não
#   LOG_DIR CURL_CONNECT_TIMEOUT CURL_STALL_TIME CURL_STALL_SPEED
#
# Requer: bash e curl.
#
# Se XEN_REPO_DIR estiver definido (e for diferente do staging), o XVA é
# movido para lá após o upload; senão é apagado do staging.

set -Eeuo pipefail
umask 077

SCRIPT_NAME=$(basename "$0")

die() {
    printf 'ERRO: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Uso: envia-staging.sh [opções]

Envia ao FTP os XVA já exportados no staging.

Opções:
  --list                Lista os XVA prontos no staging e sai.
  --all                 Envia todos os XVA prontos.
  --file NOME           Envia apenas um arquivo (pode repetir). Aceita com
                        ou sem o sufixo .xva.
  --dir DIR             Pasta do staging (padrão: STAGING_DIR, XEN_TMP_DIR
                        ou /mnt/xva-staging).
  --config ARQUIVO      Carrega FTP_IP, FTP_PORT, FTP_USER, FTP_PASS, etc.
  --yes, -y             Não pede confirmação.
  --dry-run             Mostra o que seria enviado, sem enviar nada.
  --stop-on-error       Para no primeiro erro.
  --allow-unmarked      Aceita XVA antigo sem .meta (legado); usa
                        STAGING_MIN_AGE para não pegar export em andamento.
  --no-sync             Não executa sync do arquivo antes do envio.
  --help, -h            Mostra esta ajuda.

Sem --list/--all/--file: lista e pergunta se envia todos (se houver terminal).

Um XVA só é considerado pronto se tiver o .meta criado pelo
exporta-vm-stream-silent.sh (XEN_UPLOAD_AFTER_EXPORT=0). Sem o .meta, o
arquivo é ignorado; para enviar um XVA legado use --allow-unmarked.
EOF
}

# ----------------------------- argumentos -----------------------------
MODE="auto"
DIR_ARG=""
CONFIG_FILE=""
ASSUME_YES=0
DRY_RUN=0
STOP_ON_ERROR=0
ALLOW_UNMARKED=0
NO_SYNC=0
FILES=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --list) MODE="list" ;;
        --all) MODE="upload-all" ;;
        --file)
            MODE="upload-file"
            FILES+=("${2:-}")
            [ -n "${2:-}" ] || die "--file exige um nome"
            shift
            ;;
        --dir)
            DIR_ARG="${2:-}"
            [ -n "$DIR_ARG" ] || die "--dir exige uma pasta"
            shift
            ;;
        --config)
            CONFIG_FILE="${2:-}"
            [ -n "$CONFIG_FILE" ] || die "--config exige um arquivo"
            shift
            ;;
        --yes|-y) ASSUME_YES=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --stop-on-error) STOP_ON_ERROR=1 ;;
        --allow-unmarked) ALLOW_UNMARKED=1 ;;
        --no-sync) NO_SYNC=1 ;;
        --help|-h) usage; exit 0 ;;
        *) die "opção desconhecida: $1 (use --help)" ;;
    esac
    shift
done

# ------------------------------ config --------------------------------
load_config() {
    [ -n "$CONFIG_FILE" ] || return 0
    [ -f "$CONFIG_FILE" ] || die "config não encontrado: $CONFIG_FILE"

    local perms
    perms=$(stat -c %a "$CONFIG_FILE" 2>/dev/null || printf '?')
    case "$perms" in
        600|400) ;;
        *) printf 'AVISO: %s tem permissão %s; use chmod 600.\n' \
               "$CONFIG_FILE" "$perms" >&2 ;;
    esac

    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
}
load_config

STAGING_DIR="${DIR_ARG:-${STAGING_DIR:-${XEN_TMP_DIR:-/mnt/xva-staging}}}"
STAGING_DIR=${STAGING_DIR%/}
[ -n "$STAGING_DIR" ] || die "staging inválido."
[ -d "$STAGING_DIR" ] || die "staging não encontrado: $STAGING_DIR"

FTP_IP="${FTP_IP:-}"
FTP_PORT="${FTP_PORT:-21}"
FTP_USER="${FTP_USER:-}"
FTP_PASS="${FTP_PASS:-}"
FTP_DIR="${FTP_DIR:-}"
XEN_REPO_DIR="${XEN_REPO_DIR:-}"

FTP_DIR="${FTP_DIR#/}"
FTP_DIR="${FTP_DIR%/}"
FTP_DIR=$(printf '%s' "$FTP_DIR" | tr -s '/')
if [ -n "$FTP_DIR" ] && ! [[ "$FTP_DIR" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    die "FTP_DIR contém caracteres inválidos: $FTP_DIR"
fi

case "${FTP_IP_FAMILY:-}" in
    4|6) CURL_IP_OPT="-${FTP_IP_FAMILY}" ;;
    "")  CURL_IP_OPT="" ;;
    *)   die "FTP_IP_FAMILY deve ser 4 ou 6." ;;
esac

if ! [[ "$FTP_PORT" =~ ^[0-9]+$ ]]; then
    die "FTP_PORT inválida: $FTP_PORT"
fi

FTP_CONNECT_WAIT="${FTP_CONNECT_WAIT:-600}"
UPLOAD_RETRY_WAIT="${UPLOAD_RETRY_WAIT:-0}"
FTP_RETRY_DELAY="${FTP_RETRY_DELAY:-15}"
FTP_RETRY_MAX_DELAY="${FTP_RETRY_MAX_DELAY:-120}"
FTP_PROBE_TIMEOUT="${FTP_PROBE_TIMEOUT:-60}"
STAGING_MIN_AGE="${STAGING_MIN_AGE:-300}"
STAGING_SYNC="${STAGING_SYNC:-1}"
[ "$NO_SYNC" -eq 1 ] && STAGING_SYNC=0
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-30}"
CURL_STALL_TIME="${CURL_STALL_TIME:-300}"
CURL_STALL_SPEED="${CURL_STALL_SPEED:-1024}"

for _num_var in FTP_CONNECT_WAIT UPLOAD_RETRY_WAIT FTP_RETRY_DELAY \
                FTP_RETRY_MAX_DELAY FTP_PROBE_TIMEOUT STAGING_MIN_AGE \
                CURL_CONNECT_TIMEOUT CURL_STALL_TIME CURL_STALL_SPEED; do
    _num_val=${!_num_var}
    if ! [[ "$_num_val" =~ ^[0-9]+$ ]]; then
        die "$_num_var deve ser um inteiro >= 0 (valor: '$_num_val')."
    fi
done
case "$STAGING_SYNC" in
    0|1) ;;
    *) die "STAGING_SYNC deve ser 0 ou 1 (valor: '$STAGING_SYNC')." ;;
esac
if [ "$FTP_RETRY_MAX_DELAY" -lt "$FTP_RETRY_DELAY" ]; then
    FTP_RETRY_MAX_DELAY=$FTP_RETRY_DELAY
fi

# ------------------------------- log ----------------------------------
LOG_DIR="${LOG_DIR:-/var/log/xen-backup}"
if ! mkdir -p "$LOG_DIR" 2>/dev/null || [ ! -w "$LOG_DIR" ]; then
    LOG_DIR="${TMPDIR:-/tmp}/xen-backup"
    mkdir -p "$LOG_DIR"
fi
RUN_ID="$(date +%Y%m%dT%H%M%S)-$$"
LOG_FILE="${LOG_DIR}/envia-staging_${RUN_ID}.log"

exec > >(tee -a "$LOG_FILE") 2>&1

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

human_bytes() {
    awk -v b="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " ");
        i = 1;
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf "%.2f %s", b, u[i]
    }'
}

format_duration() {
    local s=${1:-0}
    printf '%02d:%02d:%02d' $((s / 3600)) $((s % 3600 / 60)) $((s % 60))
}

# ------------------------------ FTP URLs ------------------------------
if [[ "$FTP_IP" == *:* ]]; then
    FTP_HOSTPORT="[${FTP_IP}]:${FTP_PORT}"
    FTP_GLOB_OPT="-g"
else
    FTP_HOSTPORT="${FTP_IP}:${FTP_PORT}"
    FTP_GLOB_OPT=""
fi

FTP_BASE_URL="ftp://${FTP_HOSTPORT}/"
FTP_PROBE_URL="$FTP_BASE_URL"
FTP_REMOTE_DIR=""
if [ -n "$FTP_DIR" ]; then
    FTP_BASE_URL="${FTP_BASE_URL}${FTP_DIR}/"
    FTP_REMOTE_DIR="/${FTP_DIR}"
fi

FTP_CURL_OPTS=(
    -sS --connect-timeout "$CURL_CONNECT_TIMEOUT"
    --speed-time "$CURL_STALL_TIME" --speed-limit "$CURL_STALL_SPEED"
    --keepalive-time 60 --ftp-pasv --ftp-create-dirs
)

# Funções de rede (mesma semântica do exporta-vm-stream-silent.sh).
ftp_probe() {
    PROBE_RC=0
    curl -sS -o /dev/null --list-only \
         --connect-timeout "$CURL_CONNECT_TIMEOUT" \
         --max-time "$FTP_PROBE_TIMEOUT" \
         $CURL_IP_OPT $FTP_GLOB_OPT \
         --user "${FTP_USER}:${FTP_PASS}" \
         "$FTP_PROBE_URL" >/dev/null 2>&1 || PROBE_RC=$?
    return "$PROBE_RC"
}

ftp_size() {
    local url=$1
    curl -sS $CURL_IP_OPT $FTP_GLOB_OPT --head \
         --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time "$FTP_PROBE_TIMEOUT" \
         --user "${FTP_USER}:${FTP_PASS}" \
         "$url" 2>/dev/null \
      | awk 'tolower($1) == "content-length:" { gsub("\r", "", $2); print $2; exit }' \
      | tr -cd '0-9'
}

delete_remote() {
    local name=$1
    curl -sS -o /dev/null --connect-timeout 10 --max-time 30 \
         $CURL_IP_OPT $FTP_GLOB_OPT \
         --user "${FTP_USER}:${FTP_PASS}" \
         --quote "DELE ${FTP_REMOTE_DIR}/${name}" \
         "$FTP_BASE_URL" >/dev/null 2>&1 || true
}

ftp_wait_ready() {
    local limit=${1:-0}
    local delay=$FTP_RETRY_DELAY
    local max_delay=$FTP_RETRY_MAX_DELAY
    local started now waited hinted=0 rc
    started=$(date +%s)

    while :; do
        if ftp_probe; then
            return 0
        fi
        rc=$PROBE_RC

        case "$rc" in
            3)  log "ERRO: URL do FTP inválida (curl rc=3)."; return 1 ;;
            67) log "ERRO: autenticação FTP rejeitada (curl rc=67)."; return 1 ;;
        esac

        now=$(date +%s)
        waited=$((now - started))
        if [ "$limit" -gt 0 ] && [ "$waited" -ge "$limit" ]; then
            log "ERRO: FTP inacessível após ${waited}s (curl rc=$rc)."
            return 1
        fi

        log "AVISO: FTP inacessível (curl rc=$rc, aguardando há ${waited}s); nova tentativa em ${delay}s..."
        if [ "$hinted" -eq 0 ]; then
            log "       Dica: no dom0 verifique 'ip -6 route', 'ip -6 neigh' e 'ping $FTP_IP'."
            hinted=1
        fi
        sleep "$delay"
        delay=$((delay * 2))
        [ "$delay" -le "$max_delay" ] || delay=$max_delay
    done
}

# --------------------------- staging scan -----------------------------
meta_value() {
    local meta=$1 key=$2
    sed -n "s/^${key}=//p" "$meta" 2>/dev/null | head -n 1
}

is_ready() {
    local file=$1 meta="${file}.meta" age
    [ -f "$file" ] || return 1
    [ -s "$file" ] || return 1
    if [ -f "$meta" ]; then
        return 0
    fi
    # Sem .meta só aceita legado antigo e com --allow-unmarked.
    [ "$ALLOW_UNMARKED" -eq 1 ] || return 1
    age=$(( $(date +%s) - $(stat -c %Y "$file") ))
    [ "$age" -ge "$STAGING_MIN_AGE" ]
}

READY_FILES=()
UNMARKED_COUNT=0
collect_ready() {
    READY_FILES=()
    UNMARKED_COUNT=0
    local file
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        case "$file" in
            *.part|*.part.xva) continue ;;
        esac
        if [ ! -f "${file}.meta" ]; then
            UNMARKED_COUNT=$((UNMARKED_COUNT + 1))
        fi
        if is_ready "$file"; then
            READY_FILES+=("$file")
        fi
    done < <(find "$STAGING_DIR" -maxdepth 1 -type f -name '*.xva' 2>/dev/null | sort)
}

show_ready() {
    if [ "${#READY_FILES[@]}" -eq 0 ]; then
        printf 'Nenhum XVA pronto no staging (%s).\n' "$STAGING_DIR"
        if [ "$UNMARKED_COUNT" -gt 0 ] && [ "$ALLOW_UNMARKED" -eq 0 ]; then
            printf 'AVISO: %d XVA sem .meta ignorado(s); use --allow-unmarked para legado.\n' \
                "$UNMARKED_COUNT"
        fi
        return 0
    fi

    printf 'XVA prontos no staging (%s):\n' "$STAGING_DIR"
    printf '  %-52s %10s  %s\n' 'ARQUIVO' 'TAMANHO' 'VM'
    local file base size vm meta
    for file in "${READY_FILES[@]}"; do
        base=$(basename "$file")
        size=$(stat -c %s "$file" 2>/dev/null || echo 0)
        meta="${file}.meta"
        vm="-"
        [ -f "$meta" ] && vm=$(meta_value "$meta" VM_NAME)
        [ -n "$vm" ] || vm="-"
        printf '  %-52.52s %10s  %s\n' "$base" "$(human_bytes "$size")" "$vm"
    done

    if [ "$UNMARKED_COUNT" -gt 0 ] && [ "$ALLOW_UNMARKED" -eq 0 ]; then
        printf 'AVISO: %d XVA sem .meta ignorado(s); use --allow-unmarked para legado.\n' \
            "$UNMARKED_COUNT"
    fi
}

# ------------------------------- upload -------------------------------
upload_one() {
    local file=$1
    local base meta size attempt=0 rc remote remote_check
    local started ended elapsed
    local tmp
    local UPLOAD_ALREADY_DONE=0

    base=$(basename "$file")
    meta="${file}.meta"
    size=$(stat -c %s "$file" 2>/dev/null || echo 0)
    [ "$size" -gt 0 ] || { log "ERRO: $base está vazio."; return 1; }

    if [ -f "$meta" ]; then
        local meta_bytes
        meta_bytes=$(meta_value "$meta" BYTES)
        if [[ "$meta_bytes" =~ ^[0-9]+$ ]] && [ "$meta_bytes" -ne "$size" ]; then
            log "ERRO: $base tem $size bytes, mas o meta diz $meta_bytes; não vou enviar."
            return 1
        fi
    fi

    local url_temp="${FTP_BASE_URL}${base}.part"
    local url_final="${FTP_BASE_URL}${base}"
    local started_all

    if [ "$STAGING_SYNC" -eq 1 ]; then
        local sync_start sync_end
        sync_start=$(date +%s)
        log "Sincronizando $base com o disco antes do envio..."
        if ! sync "$file" 2>/dev/null; then
            sync 2>/dev/null || true
        fi
        sync_end=$(date +%s)
        log "Sincronizado em $(format_duration $((sync_end - sync_start)))."
    fi

    started_all=$(date +%s)
    log "Enviando $base ($(human_bytes "$size")) -> ${FTP_HOSTPORT}${FTP_REMOTE_DIR}/"

    while :; do
        attempt=$((attempt + 1))

        if ! ftp_wait_ready "$UPLOAD_RETRY_WAIT"; then
            return 1
        fi

        remote=$(ftp_size "$url_temp" || true)
        remote=${remote:-0}

        if [ "$remote" -eq "$size" ] && [ "$size" -gt 0 ]; then
            log "Upload já completo no destino; seguindo para a verificação."
            break
        fi

        if [ "$remote" -eq 0 ]; then
            local done_size
            done_size=$(ftp_size "$url_final" || true)
            if [ -n "$done_size" ] && [ "$done_size" -eq "$size" ]; then
                log "Arquivo final já existe no destino com o tamanho correto; nada a enviar."
                UPLOAD_ALREADY_DONE=1
                break
            fi
        fi

        if [ "$remote" -gt "$size" ]; then
            log "AVISO: parcial remoto ($remote) maior que o local ($size); reiniciando."
            delete_remote "${base}.part"
            remote=0
        fi

        tmp=$(mktemp "${TMPDIR:-/tmp}/envia-staging-size.XXXXXX")
        rc=0
        started=$(date +%s)
        if [ "$remote" -gt 0 ]; then
            log "Upload: tentativa $attempt retomando de ${remote}/${size} bytes..."
            curl "${FTP_CURL_OPTS[@]}" \
                 $CURL_IP_OPT $FTP_GLOB_OPT \
                 --user "${FTP_USER}:${FTP_PASS}" \
                 -C - \
                 -T "$file" \
                 -w '%{size_upload}\n' \
                 "$url_temp" > "$tmp" || rc=$?
        else
            log "Upload: tentativa $attempt enviando ${size} bytes..."
            curl "${FTP_CURL_OPTS[@]}" \
                 $CURL_IP_OPT $FTP_GLOB_OPT \
                 --user "${FTP_USER}:${FTP_PASS}" \
                 -T "$file" \
                 -w '%{size_upload}\n' \
                 "$url_temp" > "$tmp" || rc=$?
        fi
        ended=$(date +%s)
        elapsed=$((ended - started))
        [ "$elapsed" -gt 0 ] || elapsed=1

        if [ "$rc" -eq 0 ]; then
            remote_check=$(ftp_size "$url_temp" || true)
            if [ -z "$remote_check" ] || [ "$remote_check" -eq "$size" ]; then
                rm -f "$tmp" 2>/dev/null || true
                break
            fi
            log "AVISO: tamanho remoto ($remote_check) difere do local ($size); tentando novamente."
        else
            local partial
            partial=$(tr -cd '0-9' < "$tmp" 2>/dev/null || true)
            log "AVISO: upload interrompido (curl rc=$rc, nesta tentativa=${partial:-0} bytes)."
            case "$rc" in
                3|9|67)
                    rm -f "$tmp" 2>/dev/null || true
                    log "ERRO: erro permanente no FTP (curl rc=$rc); abortando $base."
                    return 1
                    ;;
                31|33|25)
                    log "AVISO: servidor pode não suportar retomada (curl rc=$rc); reiniciando do zero."
                    delete_remote "${base}.part"
                    ;;
            esac
        fi
        rm -f "$tmp" 2>/dev/null || true
        sleep "$FTP_RETRY_DELAY"
    done

    if [ "$UPLOAD_ALREADY_DONE" -eq 1 ]; then
        log "Arquivo final já validado no destino; não há nada para renomear."
    else
        # Confere o .part antes de renomear.
        remote=$(ftp_size "$url_temp" || true)
        if [ -n "$remote" ] && [ "$remote" -ne "$size" ]; then
            log "ERRO: tamanho remoto ($remote) diferente do local ($size); mantendo para retry."
            return 1
        fi
        if [ -z "$remote" ]; then
            log "AVISO: o servidor FTP não informou o tamanho (SIZE); não foi possível validar."
        fi

        log "Renomeando ${base}.part -> ${base}..."
        local rename_rc=0
        curl -sS -o /dev/null $CURL_IP_OPT $FTP_GLOB_OPT \
             --user "${FTP_USER}:${FTP_PASS}" \
             --quote "RNFR ${FTP_REMOTE_DIR}/${base}.part" \
             --quote "RNTO ${FTP_REMOTE_DIR}/${base}" \
             "$FTP_BASE_URL" || rename_rc=$?

        if [ "$rename_rc" -ne 0 ]; then
            local final_size
            final_size=$(ftp_size "$url_final" || true)
            if [ -n "$final_size" ] && [ "$final_size" -eq "$size" ]; then
                log "AVISO: curl retornou $rename_rc no rename, mas o arquivo final confere."
            else
                log "ERRO: falha ao renomear ${base}.part (curl rc=$rename_rc)."
                return 1
            fi
        fi
    fi

    local final_size
    final_size=$(ftp_size "$url_final" || true)
    if [ -n "$final_size" ] && [ "$final_size" -ne "$size" ]; then
        log "ERRO: arquivo final no destino ($final_size) difere do local ($size); removendo."
        delete_remote "$base"
        return 1
    fi

    local total_elapsed
    total_elapsed=$(( $(date +%s) - started_all ))
    [ "$total_elapsed" -gt 0 ] || total_elapsed=1
    if [ "$UPLOAD_ALREADY_DONE" -eq 1 ]; then
        log "Upload OK: $base ($(human_bytes "$size")) já estava no destino."
    else
        log "Upload OK: $base ($(human_bytes "$size")) em $(format_duration "$total_elapsed") ~ $(awk -v b="$size" -v s="$total_elapsed" 'BEGIN { printf "%.2f MB/s (%.1f Mbps)", b / s / 1000000, (b * 8) / s / 1000000 }')"
    fi

    if [ -n "$XEN_REPO_DIR" ] && [ "${XEN_REPO_DIR%/}" = "$STAGING_DIR" ]; then
        log "Arquivo mantido no staging (XEN_REPO_DIR é o próprio staging)."
        return 0
    fi

    if [ -n "$XEN_REPO_DIR" ]; then
        if mkdir -p "$XEN_REPO_DIR" 2>/dev/null; then
            if mv -f "$file" "${XEN_REPO_DIR%/}/${base}" 2>/dev/null; then
                [ -f "$meta" ] && mv -f "$meta" "${XEN_REPO_DIR%/}/${base}.meta" 2>/dev/null || true
                log "Arquivo movido para o repositório: ${XEN_REPO_DIR%/}/${base}"
                return 0
            fi
            log "AVISO: falha ao mover para $XEN_REPO_DIR; mantendo no staging."
            return 0
        fi
        log "AVISO: não foi possível criar XEN_REPO_DIR: $XEN_REPO_DIR; mantendo no staging."
        return 0
    fi

    rm -f "$file" 2>/dev/null || true
    rm -f "$meta" 2>/dev/null || true
    log "Removido do staging: $base"
    return 0
}

# ------------------------------- main ---------------------------------
require_ftp_config() {
    [ -n "$FTP_IP" ]   || die "FTP_IP não definido (use --config ou variável de ambiente)."
    [ -n "$FTP_USER" ] || die "FTP_USER não definido."
    [ -n "$FTP_PASS" ] || die "FTP_PASS não definido."
}

confirm() {
    local prompt=$1
    if [ "$ASSUME_YES" -eq 1 ]; then
        return 0
    fi
    if [ ! -t 0 ]; then
        printf '\n(ambiente sem terminal: use --yes para confirmar)\n'
        return 1
    fi
    printf '%s [s/N] ' "$prompt"
    local answer
    read -r answer || return 1
    case "$answer" in
        s|S|y|Y|sim|SIM) return 0 ;;
        *) return 1 ;;
    esac
}

collect_ready

if [ "$MODE" = "list" ]; then
    show_ready
    exit 0
fi

# Seleciona arquivos.
if [ "$MODE" = "upload-file" ]; then
    SELECTED_FILES=()
    for _name in "${FILES[@]}"; do
        _base=$(basename "$_name")
        case "$_base" in
            *.xva) ;;
            *) _base="${_base}.xva" ;;
        esac
        _path="${STAGING_DIR}/${_base}"
        if [ ! -f "$_path" ]; then
            die "arquivo não encontrado no staging: $_path"
        fi
        if ! is_ready "$_path"; then
            die "arquivo não está pronto para envio: $_path"
        fi
        SELECTED_FILES+=("$_path")
    done
else
    SELECTED_FILES=(${READY_FILES[@]+"${READY_FILES[@]}"})
fi

if [ "${#SELECTED_FILES[@]}" -eq 0 ]; then
    show_ready
    printf 'Nada para enviar.\n'
    exit 0
fi

show_ready
printf '\nArquivos selecionados: %d\n' "${#SELECTED_FILES[@]}"

if [ "$MODE" = "auto" ]; then
    if ! confirm "Enviar ${#SELECTED_FILES[@]} arquivo(s) para o FTP?"; then
        printf 'Cancelado.\n'
        exit 0
    fi
fi

require_ftp_config

if [ "$DRY_RUN" -eq 1 ]; then
    for _f in "${SELECTED_FILES[@]}"; do
        printf 'DRY-RUN: enviaria %s -> %s%s\n' \
            "$_f" "$FTP_BASE_URL" "$(basename "$_f")"
    done
    exit 0
fi

# Evita dois envios simultâneos.
if command -v flock >/dev/null 2>&1; then
    exec 9>"${STAGING_DIR}/.envia-staging.lock"
    if ! flock -n 9; then
        die "já existe um envio em andamento (${STAGING_DIR}/.envia-staging.lock)."
    fi
fi

log "========================================================"
log "ENVIO DO STAGING -> FTP"
log "Staging: $STAGING_DIR"
log "Destino: ${FTP_BASE_URL}"
log "Arquivos: ${#SELECTED_FILES[@]}"
log "Log: $LOG_FILE"
log "========================================================"

OK=0
FAIL=0
FAILED=()
for _f in "${SELECTED_FILES[@]}"; do
    if upload_one "$_f"; then
        OK=$((OK + 1))
    else
        FAIL=$((FAIL + 1))
        FAILED+=("$(basename "$_f")")
        if [ "$STOP_ON_ERROR" -eq 1 ]; then
            printf 'Parando por --stop-on-error.\n' >&2
            break
        fi
    fi
done

log "========================================================"
log "Resumo: $OK enviado(s), $FAIL falha(s)."
for ((i = 0; i < ${#FAILED[@]}; i++)); do
    log "  FALHOU: ${FAILED[$i]}"
done
log "Log: $LOG_FILE"
log "========================================================"

[ "$FAIL" -eq 0 ]
