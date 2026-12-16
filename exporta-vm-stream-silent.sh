#!/bin/bash
#
# Função: Backup via Stream API HTTP (versão confiável, sem barra de progresso)
# Autor: Davi Nunes (adaptado)
# Versão: 6.0 (Fase 1 - confiabilidade)
#
# Uso:
#   ./exporta-vm-stream-silent.sh <NOME_BKP> <UUID_VM> <IP_FTP> <USER_FTP> \
#       <SENHA_FTP> <SENHA_ROOT_XEN> [PORTA_FTP]
#
# Variáveis opcionais:
#   KEEP_SNAPSHOT_ON_FAILURE=1   mantém o snapshot se a transferência falhar
#   FTP_DIR=XCP-NG               subpasta no FTP (padrão: raiz)
#   FTP_IP_FAMILY=4|6            força IPv4/IPv6 no curl do FTP
#   XEN_EXPORT_SCHEME=http|https transporte até o XAPI local (padrão: http)
#   XEN_EXPORT_MODE=curl|xe|xe-file
#                                como exportar a VM (padrão: curl)
#                                  curl    = curl -> XAPI e stream direto ao FTP
#                                  xe      = xe vm-export (stdout) -> FTP
#                                  xe-file = xe vm-export p/ arquivo local e depois FTP
#   XEN_TMP_DIR=/var/tmp         pasta do arquivo local no modo xe-file
#   XEN_UPLOAD_AFTER_EXPORT=0    exporta só p/ o staging e não envia ao FTP
#                                (exige XEN_EXPORT_MODE=xe-file; envio depois
#                                 com o envia-staging.sh)
#   XEN_REPO_DIR=/mnt/xva-repo   se definido, move o .xva local p/ cá após upload OK
#   KEEP_SNAPSHOT_ON_FAILURE=1   mantém o snapshot se a transferência falhar
#   KEEP_LOCAL_ON_FAILURE=1      mantém o .xva local se o upload falhar (padrão: 1)
#   LOG_DIR=/var/log/xen-backup  diretório dos logs
#   CURL_CONNECT_TIMEOUT=30      timeout de conexão (segundos)
#   CURL_STALL_TIME=300          aborta se ficar abaixo de CURL_STALL_SPEED por N s
#   CURL_STALL_SPEED=1024        limite de velocidade para detectar travamento (B/s)
#   FTP_CONNECT_WAIT=600         espera o FTP voltar antes do snapshot (0 = infinito)
#   UPLOAD_RETRY_WAIT=0          espera o FTP voltar entre tentativas de upload (0 = infinito)
#   FTP_RETRY_DELAY=15           espera inicial entre tentativas (dobra até o máximo)
#   FTP_RETRY_MAX_DELAY=120      espera máxima entre tentativas de conexão
#
# Requer: bash, curl e xe (executar no dom0 do XCP-ng/XenServer).
#
# O upload é feito para "<arquivo>.part" e renomeado para "<arquivo>.xva"
# somente depois de o tamanho remoto ser conferido com o tamanho enviado.

set -Eeuo pipefail
umask 077

# ----------------------------- parâmetros -----------------------------
if [ "$#" -lt 6 ] || [ "$#" -gt 7 ]; then
    echo "ERRO: Número incorreto de parâmetros." >&2
    echo "Uso: $0 <Nome> <UUID_VM> <IP_FTP> <User_FTP> <Pass_FTP> <Pass_Root_Xen> [Porta_FTP]" >&2
    exit 1
fi

NOME_VM=$1
VM_UUID=$2
FTP_IP=$3
FTP_USER=$4
FTP_PASS=$5
XEN_USER="root"
XEN_PASS=$6
FTP_PORT=${7:-21}

for cmd in xe curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERRO: comando '$cmd' não encontrado no PATH." >&2
        exit 1
    fi
done

if ! [[ "$FTP_PORT" =~ ^[0-9]+$ ]]; then
    echo "ERRO: porta FTP inválida: $FTP_PORT" >&2
    exit 1
fi

# Subpasta opcional no FTP (ex.: XCP-NG). Vazio = raiz do usuário FTP.
FTP_DIR="${FTP_DIR:-}"
FTP_DIR="${FTP_DIR#/}"
FTP_DIR="${FTP_DIR%/}"
if [ -n "$FTP_DIR" ]; then
    FTP_DIR=$(printf '%s' "$FTP_DIR" | tr -s '/')
    if ! [[ "$FTP_DIR" =~ ^[A-Za-z0-9._/-]+$ ]]; then
        echo "ERRO: FTP_DIR contém caracteres inválidos: $FTP_DIR" >&2
        echo "      Use apenas letras, números, ponto, hífen, underscore e barra." >&2
        exit 1
    fi
    case "/${FTP_DIR}/" in
        */../*|*/./*)
            echo "ERRO: FTP_DIR não pode conter os segmentos '.' ou '..'." >&2
            exit 1
            ;;
    esac
fi

# Transporte até o XAPI local: http (sem TLS) ou https.
# O tráfego é de loopback; http evita o custo de TLS no core do dom0.
XEN_EXPORT_SCHEME="${XEN_EXPORT_SCHEME:-http}"
case "$XEN_EXPORT_SCHEME" in
    http|https) ;;
    *)
        echo "ERRO: XEN_EXPORT_SCHEME deve ser http ou https." >&2
        exit 1
        ;;
esac

# Como exportar a VM: curl (stream direto), xe (stdout) ou xe-file (arquivo local).
XEN_EXPORT_MODE="${XEN_EXPORT_MODE:-curl}"
case "$XEN_EXPORT_MODE" in
    curl|xe|xe-file) ;;
    *)
        echo "ERRO: XEN_EXPORT_MODE deve ser curl, xe ou xe-file." >&2
        exit 1
        ;;
esac
XEN_TMP_DIR="${XEN_TMP_DIR:-/var/tmp}"

# 0 = só exporta o XVA para o staging; o upload é feito depois, sob demanda.
XEN_UPLOAD_AFTER_EXPORT="${XEN_UPLOAD_AFTER_EXPORT:-1}"
case "$XEN_UPLOAD_AFTER_EXPORT" in
    0|1) ;;
    *)
        echo "ERRO: XEN_UPLOAD_AFTER_EXPORT deve ser 0 ou 1." >&2
        exit 1
        ;;
esac

if [ "$XEN_UPLOAD_AFTER_EXPORT" = "0" ] && [ "$XEN_EXPORT_MODE" != "xe-file" ]; then
    echo "ERRO: XEN_UPLOAD_AFTER_EXPORT=0 exige XEN_EXPORT_MODE=xe-file." >&2
    exit 1
fi

NOME_VM_SAFE=${NOME_VM//[^A-Za-z0-9._-]/_}
[ -n "$NOME_VM_SAFE" ] || NOME_VM_SAFE="VM"

RUN_ID="$(date +%Y%m%dT%H%M%S)-$$"
ARQUIVO_FINAL="${NOME_VM_SAFE}_${RUN_ID}.xva"
ARQUIVO_TEMP="${ARQUIVO_FINAL}.part"

# ------------------------------- log ----------------------------------
LOG_DIR="${LOG_DIR:-/var/log/xen-backup}"
if ! mkdir -p "$LOG_DIR" 2>/dev/null || [ ! -w "$LOG_DIR" ]; then
    LOG_DIR="${TMPDIR:-/tmp}/xen-backup"
    mkdir -p "$LOG_DIR"
fi
LOG_FILE="${LOG_DIR}/${NOME_VM_SAFE}_${RUN_ID}.log"

exec > >(tee -a "$LOG_FILE") 2>&1

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

format_duration() {
    local s=${1:-0}
    printf '%02d:%02d:%02d' $((s / 3600)) $((s % 3600 / 60)) $((s % 60))
}

human_bytes() {
    awk -v b="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " ");
        i = 1;
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf "%.2f %s", b, u[i]
    }'
}

# Cria o .meta que marca o XVA como pronto para o envia-staging.sh.
write_staging_meta() {
    local file=$1 bytes=$2
    local meta="${file}.meta"

    {
        printf 'VM_NAME=%s\n' "$VM_NAME"
        printf 'VM_UUID=%s\n' "$VM_UUID"
        printf 'BYTES=%s\n' "$bytes"
        printf 'CREATED=%s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')"
        printf 'HOST=%s\n' "$(hostname 2>/dev/null || printf 'unknown')"
    } > "$meta" || return 1

    chmod 600 "$meta" 2>/dev/null || true
    return 0
}

# --------------------------- estado e limpeza -------------------------
SNAP_UUID=""
SIZE_FILE=""
LOCAL_TEMP=""
LOCAL_READY=0
STAGED=0
EXPORT_ONLY_DONE=0
UPLOAD_STARTED=0
UPLOAD_FINALIZED=0
TRANSFER_START=0
TRANSFER_END=0
START_EPOCH=$(date +%s)

remove_snapshot() {
    [ -n "${SNAP_UUID:-}" ] || return 0

    if xe snapshot-uninstall uuid="$SNAP_UUID" force=true >/dev/null 2>&1; then
        log "Snapshot removido: $SNAP_UUID"
        SNAP_UUID=""
    elif xe vm-uninstall uuid="$SNAP_UUID" force=true >/dev/null 2>&1; then
        log "Snapshot removido (vm-uninstall): $SNAP_UUID"
        SNAP_UUID=""
    else
        log "AVISO: falha ao remover snapshot $SNAP_UUID."
        log "       Remova manualmente: xe snapshot-uninstall uuid=$SNAP_UUID force=true"
    fi
    return 0
}

delete_remote_temp() {
    [ -n "${FTP_URL_TEMP:-}" ] || return 0
    if curl -sS -o /dev/null --connect-timeout 10 --max-time 30 \
            ${CURL_IP_OPT:-} ${FTP_GLOB_OPT:-} \
            --user "${FTP_USER}:${FTP_PASS}" \
            --quote "DELE ${FTP_REMOTE_DIR}/${ARQUIVO_TEMP}" \
            "${FTP_BASE_URL}" 2>/dev/null; then
        log "Arquivo parcial removido do destino: ${ARQUIVO_TEMP}"
    else
        log "AVISO: não foi possível remover ${ARQUIVO_TEMP} do destino."
    fi
    return 0
}

cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP

    if [ -n "${SIZE_FILE:-}" ]; then
        rm -f "$SIZE_FILE" 2>/dev/null || true
    fi

    if [ -n "${LOCAL_TEMP:-}" ]; then
        if [ "${STAGED:-0}" -eq 1 ] && [ "$rc" -eq 0 ]; then
            : # arquivo pronto no staging por opção (XEN_UPLOAD_AFTER_EXPORT=0)
        elif [ "${LOCAL_READY:-0}" -ne 1 ]; then
            # Export incompleto/falho: não deixar arquivo parcial ocupando disco.
            rm -f "$LOCAL_TEMP" 2>/dev/null || true
        else
            case "${KEEP_LOCAL_ON_FAILURE:-1}" in
                0|false|no)
                    rm -f "$LOCAL_TEMP" 2>/dev/null || true
                    ;;
                *)
                    log "AVISO: arquivo local mantido para retry: $LOCAL_TEMP"
                    ;;
            esac
        fi
    fi

    if [ -n "${SNAP_UUID:-}" ]; then
        case "${KEEP_SNAPSHOT_ON_FAILURE:-0}" in
            1|true|yes)
                if [ "$rc" -eq 0 ]; then
                    remove_snapshot || true
                else
                    log "Snapshot mantido para retry: $SNAP_UUID"
                    log "Para remover: xe snapshot-uninstall uuid=$SNAP_UUID force=true"
                fi
                ;;
            *)
                remove_snapshot || true
                ;;
        esac
    fi

    if [ "${UPLOAD_FINALIZED:-0}" -ne 1 ] && [ "${UPLOAD_STARTED:-0}" -eq 1 ]; then
        case "${CLEAN_REMOTE_PART_ON_FAILURE:-0}" in
            1|true|yes)
                delete_remote_temp || true
                ;;
            *)
                log "AVISO: parcial remoto mantido para retry: ${ARQUIVO_TEMP}"
                ;;
        esac
    fi

    exit "$rc"
}

on_signal() {
    log "Interrupção recebida; encerrando..."
    exit 130
}

trap cleanup EXIT
trap on_signal INT TERM HUP

SIZE_FILE=$(mktemp "${TMPDIR:-/tmp}/xen-bkp-size.XXXXXX")

# ----------------------------- início --------------------------------
log "========================================================"
log "INICIANDO BACKUP (MODO SILENCIOSO - FASE 1)"
log "VM:      $NOME_VM ($VM_UUID)"
log "Destino: $ARQUIVO_FINAL"
log "Pasta:   ${FTP_DIR:-/}"
log "Log:     $LOG_FILE"
log "Data:    $(date)"
log "========================================================"

# --------------------------- validação da VM --------------------------
if ! VM_NAME=$(xe vm-param-get uuid="$VM_UUID" param-name=name-label 2>/dev/null); then
    log "ERRO: VM $VM_UUID não encontrada."
    exit 1
fi

IS_TEMPLATE=$(xe vm-param-get uuid="$VM_UUID" param-name=is-a-template 2>/dev/null || echo "false")
IS_CONTROL=$(xe vm-param-get uuid="$VM_UUID" param-name=is-control-domain 2>/dev/null || echo "false")
IS_SNAPSHOT=$(xe vm-param-get uuid="$VM_UUID" param-name=is-a-snapshot 2>/dev/null || echo "false")
POWER_STATE=$(xe vm-param-get uuid="$VM_UUID" param-name=power-state 2>/dev/null || echo "unknown")

if [ "$IS_TEMPLATE" = "true" ] || [ "$IS_CONTROL" = "true" ]; then
    log "ERRO: o UUID informado é um template ou o dom0; informe uma VM."
    exit 1
fi

if [ "$IS_SNAPSHOT" = "true" ]; then
    log "ERRO: o UUID informado já é um snapshot; informe a VM original."
    exit 1
fi

log "VM encontrada: $VM_NAME (power-state=$POWER_STATE)"

# --------------------------- URL do FTP -------------------------------
case "${FTP_IP_FAMILY:-}" in
    4|6) CURL_IP_OPT="-${FTP_IP_FAMILY}" ;;
    "")  CURL_IP_OPT="" ;;
    *)   log "ERRO: FTP_IP_FAMILY deve ser 4 ou 6."; exit 1 ;;
esac

if [[ "$FTP_IP" == *:* ]]; then
    FTP_HOSTPORT="[${FTP_IP}]:${FTP_PORT}"
    FTP_GLOB_OPT="-g"
else
    FTP_HOSTPORT="${FTP_IP}:${FTP_PORT}"
    FTP_GLOB_OPT=""
fi

FTP_BASE_URL="ftp://${FTP_HOSTPORT}/"
FTP_PROBE_URL="${FTP_BASE_URL}"
FTP_REMOTE_DIR=""
if [ -n "$FTP_DIR" ]; then
    FTP_BASE_URL="${FTP_BASE_URL}${FTP_DIR}/"
    FTP_REMOTE_DIR="/${FTP_DIR}"
fi
FTP_URL="${FTP_BASE_URL}${ARQUIVO_FINAL}"
FTP_URL_TEMP="${FTP_BASE_URL}${ARQUIVO_TEMP}"

# --------------------------- opções do curl ---------------------------
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-30}"
CURL_STALL_TIME="${CURL_STALL_TIME:-300}"
CURL_STALL_SPEED="${CURL_STALL_SPEED:-1024}"

# Em http, o XAPI pode redirecionar para outro host; aceitamos http e https
# no redirect. Em https, mantemos apenas https como antes.
if [ "$XEN_EXPORT_SCHEME" = "http" ]; then
    XEN_PROTO_REDIR="=http,https"
else
    XEN_PROTO_REDIR="=https"
fi

XEN_CURL_OPTS=(
    -k -L --location-trusted --fail --proto-redir "$XEN_PROTO_REDIR"
    -sS --connect-timeout "$CURL_CONNECT_TIMEOUT"
    --speed-time "$CURL_STALL_TIME" --speed-limit "$CURL_STALL_SPEED"
    --keepalive-time 60
)

FTP_CURL_OPTS=(
    -sS --connect-timeout "$CURL_CONNECT_TIMEOUT"
    --speed-time "$CURL_STALL_TIME" --speed-limit "$CURL_STALL_SPEED"
    --keepalive-time 60 --ftp-pasv --ftp-create-dirs
)

# ---------------------- conectividade e retry -------------------------
FTP_CONNECT_WAIT="${FTP_CONNECT_WAIT:-600}"
UPLOAD_RETRY_WAIT="${UPLOAD_RETRY_WAIT:-0}"
FTP_RETRY_DELAY="${FTP_RETRY_DELAY:-15}"
FTP_RETRY_MAX_DELAY="${FTP_RETRY_MAX_DELAY:-120}"
FTP_PROBE_TIMEOUT="${FTP_PROBE_TIMEOUT:-60}"
PROBE_RC=0
UPLOAD_ATTEMPTS=0

for _num_var in FTP_CONNECT_WAIT UPLOAD_RETRY_WAIT FTP_RETRY_DELAY \
                FTP_RETRY_MAX_DELAY FTP_PROBE_TIMEOUT CURL_CONNECT_TIMEOUT \
                CURL_STALL_TIME CURL_STALL_SPEED; do
    _num_val=${!_num_var}
    if ! [[ "$_num_val" =~ ^[0-9]+$ ]]; then
        log "ERRO: $_num_var deve ser um inteiro >= 0 (valor: '$_num_val')."
        exit 1
    fi
done
if [ "$FTP_RETRY_MAX_DELAY" -lt "$FTP_RETRY_DELAY" ]; then
    FTP_RETRY_MAX_DELAY=$FTP_RETRY_DELAY
fi

# Testa conectividade real com o FTP (login + listagem do diretório base).
# É mais confiável que ping: valida rota, serviço e credenciais.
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

# Aguarda o FTP ficar acessível. limit=0 espera indefinidamente.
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
            3)
                log "ERRO: URL do FTP inválida (curl rc=3)."
                return 1
                ;;
            67)
                log "ERRO: autenticação FTP rejeitada (curl rc=67). Verifique FTP_USER/FTP_PASS."
                return 1
                ;;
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

ftp_size() {
    local url=$1
    curl -sS $CURL_IP_OPT $FTP_GLOB_OPT --head \
         --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time "$FTP_PROBE_TIMEOUT" \
         --user "${FTP_USER}:${FTP_PASS}" \
         "$url" 2>/dev/null \
      | awk 'tolower($1) == "content-length:" { gsub("\r", "", $2); print $2; exit }' \
      | tr -cd '0-9'
}

# Envia arquivo local com retry e retomada (modo xe-file).
# Mantém o .part remoto entre tentativas e usa REST (-C -) quando possível.
upload_file_with_retry() {
    local local_file=$1
    local file_size remote_size rc partial attempt=0

    file_size=$(wc -c < "$local_file" | tr -d ' ')

    while :; do
        attempt=$((attempt + 1))
        UPLOAD_ATTEMPTS=$attempt

        if ! ftp_wait_ready "$UPLOAD_RETRY_WAIT"; then
            return 1
        fi

        remote_size=$(ftp_size "$FTP_URL_TEMP" || true)
        remote_size=${remote_size:-0}

        if [ "$remote_size" -eq "$file_size" ] && [ "$file_size" -gt 0 ]; then
            log "Upload já completo no destino (${file_size} bytes); pulando envio."
            return 0
        fi

        if [ "$remote_size" -gt "$file_size" ]; then
            log "AVISO: parcial remoto (${remote_size}) maior que o local (${file_size}); reiniciando."
            delete_remote_temp || true
            remote_size=0
        fi

        rc=0
        if [ "$remote_size" -gt 0 ]; then
            log "Upload: tentativa $attempt retomando de ${remote_size}/${file_size} bytes..."
            curl "${FTP_CURL_OPTS[@]}" \
                 $CURL_IP_OPT $FTP_GLOB_OPT \
                 --user "${FTP_USER}:${FTP_PASS}" \
                 -C - \
                 -T "$local_file" \
                 -w '%{size_upload}\n' \
                 "$FTP_URL_TEMP" > "$SIZE_FILE" || rc=$?
        else
            log "Upload: tentativa $attempt enviando ${file_size} bytes..."
            curl "${FTP_CURL_OPTS[@]}" \
                 $CURL_IP_OPT $FTP_GLOB_OPT \
                 --user "${FTP_USER}:${FTP_PASS}" \
                 -T "$local_file" \
                 -w '%{size_upload}\n' \
                 "$FTP_URL_TEMP" > "$SIZE_FILE" || rc=$?
        fi

        if [ "$rc" -eq 0 ]; then
            local remote_check
            remote_check=$(ftp_size "$FTP_URL_TEMP" || true)
            if [ -z "$remote_check" ] || [ "$remote_check" -eq "$file_size" ]; then
                return 0
            fi
            log "AVISO: tamanho remoto ($remote_check) difere do local ($file_size); tentando novamente."
        fi

        partial=$(tr -cd '0-9' < "$SIZE_FILE" 2>/dev/null || true)
        log "AVISO: upload interrompido (curl rc=$rc, enviado nesta tentativa=${partial:-0} bytes)."

        case "$rc" in
            3|9|67)
                log "ERRO: erro permanente no FTP (curl rc=$rc); abortando upload."
                return 1
                ;;
            31|33|25)
                log "AVISO: servidor pode não suportar retomada (curl rc=$rc); reiniciando do zero."
                delete_remote_temp || true
                ;;
        esac

        sleep "$FTP_RETRY_DELAY"
    done
}

# --------------------- conectividade antes do snapshot ----------------
if [ "$XEN_UPLOAD_AFTER_EXPORT" = "1" ]; then
    log "Verificando conectividade com o FTP (${FTP_HOSTPORT})..."
    if ! ftp_wait_ready "$FTP_CONNECT_WAIT"; then
        log "ERRO: FTP inacessível; backup não iniciado (nenhum snapshot criado)."
        exit 1
    fi
    log "FTP acessível."
else
    log "Upload desativado (XEN_UPLOAD_AFTER_EXPORT=0): apenas export local."
fi

# --------------------------- snapshot --------------------------------
SNAP_NAME="SNAPSHOT_BKP_${NOME_VM_SAFE}_${RUN_ID}"
log "[1/4] Criando snapshot da VM..."

if ! SNAP_UUID=$(xe vm-snapshot uuid="$VM_UUID" new-name-label="$SNAP_NAME" 2>/dev/null); then
    log "ERRO: falha ao criar snapshot. Verifique espaço no SR, estado da VM e snapshots existentes."
    exit 1
fi

SNAP_UUID=$(printf '%s' "$SNAP_UUID" | tr -d '[:space:]')
if ! [[ "$SNAP_UUID" =~ ^[0-9a-fA-F-]{36}$ ]]; then
    log "ERRO: xe vm-snapshot retornou um UUID inválido: '$SNAP_UUID'"
    exit 1
fi
log "Snapshot criado: $SNAP_UUID"

if ! xe snapshot-param-set uuid="$SNAP_UUID" is-a-template=false >/dev/null 2>&1; then
    log "AVISO: snapshot-param-set falhou; tentando template-param-set..."
    if ! xe template-param-set uuid="$SNAP_UUID" is-a-template=false ha-always-run=false >/dev/null 2>&1; then
        log "AVISO: não foi possível ajustar o snapshot; seguindo com o export."
    fi
fi

# --------------------------- transferência ---------------------------
log "[2/4] Transferindo dados (o terminal ficará parado)..."
log "      Export:  $XEN_EXPORT_MODE"

if [ "$XEN_EXPORT_MODE" = "curl" ]; then
    if [ "$XEN_EXPORT_SCHEME" = "http" ]; then
        XEN_EXPORT_URL="http://127.0.0.1/export?uuid=${SNAP_UUID}"
    else
        XEN_EXPORT_URL="https://localhost/export?uuid=${SNAP_UUID}"
    fi
    log "      XAPI:    $XEN_EXPORT_SCHEME (${XEN_EXPORT_URL%%/export*})"
    log "      Origem:  $XEN_EXPORT_URL"
fi
if [ "$XEN_UPLOAD_AFTER_EXPORT" = "1" ]; then
    log "      Destino: $FTP_URL_TEMP"
else
    log "      Upload:  desativado (envio posterior com envia-staging.sh)"
fi

RC_XEN=0
RC_FTP=1
TRANSFER_START=$(date +%s)
set +e

case "$XEN_EXPORT_MODE" in
    curl)
        UPLOAD_STARTED=1
        curl "${XEN_CURL_OPTS[@]}" \
             -u "${XEN_USER}:${XEN_PASS}" \
             "$XEN_EXPORT_URL" \
          | curl "${FTP_CURL_OPTS[@]}" \
                 $CURL_IP_OPT $FTP_GLOB_OPT \
                 --user "${FTP_USER}:${FTP_PASS}" \
                 -T - \
                 -w '%{size_upload}\n' \
                 "$FTP_URL_TEMP" > "$SIZE_FILE"
        PIPE_STATUS=("${PIPESTATUS[@]}")
        RC_XEN=${PIPE_STATUS[0]:-1}
        RC_FTP=${PIPE_STATUS[1]:-1}
        ;;

    xe)
        UPLOAD_STARTED=1
        xe vm-export uuid="$SNAP_UUID" filename= \
          | curl "${FTP_CURL_OPTS[@]}" \
                 $CURL_IP_OPT $FTP_GLOB_OPT \
                 --user "${FTP_USER}:${FTP_PASS}" \
                 -T - \
                 -w '%{size_upload}\n' \
                 "$FTP_URL_TEMP" > "$SIZE_FILE"
        PIPE_STATUS=("${PIPESTATUS[@]}")
        RC_XEN=${PIPE_STATUS[0]:-1}
        RC_FTP=${PIPE_STATUS[1]:-1}
        ;;

    xe-file)
        if ! mkdir -p "$XEN_TMP_DIR" 2>/dev/null; then
            log "ERRO: não foi possível criar XEN_TMP_DIR: $XEN_TMP_DIR"
            exit 1
        fi
        LOCAL_TEMP="${XEN_TMP_DIR%/}/${NOME_VM_SAFE}_${RUN_ID}.xva"
        log "      Local:   $LOCAL_TEMP"
        log "      Livre:   $(df -h "$XEN_TMP_DIR" 2>/dev/null | awk 'NR==2 {print $4}') em $XEN_TMP_DIR"
        export_start=$(date +%s)
        xe vm-export uuid="$SNAP_UUID" filename="$LOCAL_TEMP"
        RC_XEN=$?
        if [ "$RC_XEN" -eq 0 ]; then
            export_end=$(date +%s)
            LOCAL_SIZE=$(wc -c < "$LOCAL_TEMP" 2>/dev/null | tr -d ' ' || echo 0)
            LOCAL_SIZE=${LOCAL_SIZE:-0}
            LOCAL_READY=1
            log "Export local concluído: $(human_bytes "$LOCAL_SIZE") em $(format_duration $((export_end - export_start)))"

            # Export já está em disco; o snapshot não é mais necessário.
            remove_snapshot || true

            if [ "$XEN_UPLOAD_AFTER_EXPORT" = "0" ]; then
                if write_staging_meta "$LOCAL_TEMP" "$LOCAL_SIZE"; then
                    STAGED=1
                    EXPORT_ONLY_DONE=1
                    RC_FTP=0
                else
                    log "ERRO: falha ao gravar metadados do staging: ${LOCAL_TEMP}.meta"
                    RC_FTP=1
                fi
            else
                UPLOAD_STARTED=1
                if upload_file_with_retry "$LOCAL_TEMP"; then
                    RC_FTP=0
                    printf '%s\n' "$LOCAL_SIZE" > "$SIZE_FILE"
                else
                    RC_FTP=1
                fi
            fi
        fi
        ;;
esac

set -e
TRANSFER_END=$(date +%s)

SIZE_SENT=$(tr -cd '0-9' < "$SIZE_FILE" 2>/dev/null || true)
SIZE_SENT=${SIZE_SENT:-0}

if [ "$RC_XEN" -ne 0 ]; then
    log "ERRO: export falhou (modo=$XEN_EXPORT_MODE, rc=$RC_XEN, bytes=$SIZE_SENT)."
    exit 1
fi

if [ "$EXPORT_ONLY_DONE" -eq 1 ]; then
    END_EPOCH=$(date +%s)
    ELAPSED=$((END_EPOCH - START_EPOCH))
    [ "$ELAPSED" -gt 0 ] || ELAPSED=1
    TRANSFER_ELAPSED=$((TRANSFER_END - TRANSFER_START))
    [ "$TRANSFER_ELAPSED" -gt 0 ] || TRANSFER_ELAPSED=1
    EXPORT_SPEED=$(awk -v b="$LOCAL_SIZE" -v s="$TRANSFER_ELAPSED" 'BEGIN {
        printf "%.2f MB/s (%.1f Mbps)", b / s / 1000000, (b * 8) / s / 1000000
    }')

    log "========================================================"
    log "EXPORT CONCLUÍDO: XVA pronto no staging."
    log "Arquivo: $LOCAL_TEMP"
    log "Bytes:   $LOCAL_SIZE ($(human_bytes "$LOCAL_SIZE"))"
    log "Tempo:   $(format_duration "$ELAPSED") total, $(format_duration "$TRANSFER_ELAPSED") de export"
    log "Média:   $EXPORT_SPEED"
    log "Enviar:  bash envia-staging.sh --file $(basename "$LOCAL_TEMP")"
    log "Log:     $LOG_FILE"
    log "========================================================"
    exit 0
fi

if [ "$RC_FTP" -ne 0 ]; then
    log "ERRO: upload FTP falhou (rc=$RC_FTP, bytes=$SIZE_SENT)."
    exit 1
fi

if [ "$SIZE_SENT" -le 0 ]; then
    log "ERRO: nenhum byte foi enviado."
    exit 1
fi

# --------------------------- verificação -----------------------------
log "[3/4] Verificando tamanho no destino..."

REMOTE_TEMP=$(ftp_size "$FTP_URL_TEMP" || true)

if [ -n "$REMOTE_TEMP" ] && [ "$REMOTE_TEMP" -ne "$SIZE_SENT" ]; then
    log "ERRO: tamanho remoto ($REMOTE_TEMP) diferente do enviado ($SIZE_SENT)."
    exit 1
fi

if [ -z "$REMOTE_TEMP" ]; then
    log "AVISO: o servidor FTP não informou o tamanho (SIZE); não foi possível validar."
else
    log "Tamanho confirmado no destino: $REMOTE_TEMP bytes."
fi

log "Renomeando arquivo parcial para o nome final..."
RENAME_RC=0
curl -sS -o /dev/null $CURL_IP_OPT $FTP_GLOB_OPT \
     --user "${FTP_USER}:${FTP_PASS}" \
     --quote "RNFR ${FTP_REMOTE_DIR}/${ARQUIVO_TEMP}" \
     --quote "RNTO ${FTP_REMOTE_DIR}/${ARQUIVO_FINAL}" \
     "$FTP_BASE_URL" || RENAME_RC=$?

UPLOAD_FINALIZED=1
log "Arquivo final: $FTP_URL"

REMOTE_FINAL=$(ftp_size "$FTP_URL" || true)

if [ -n "$REMOTE_FINAL" ] && [ "$REMOTE_FINAL" -ne "$SIZE_SENT" ]; then
    log "ERRO: após o rename, o tamanho remoto ($REMOTE_FINAL) difere do enviado ($SIZE_SENT)."
    log "       Removendo ${ARQUIVO_FINAL} para não deixar um backup inválido."
    if curl -sS -o /dev/null $CURL_IP_OPT $FTP_GLOB_OPT \
            --user "${FTP_USER}:${FTP_PASS}" \
            --quote "DELE ${FTP_REMOTE_DIR}/${ARQUIVO_FINAL}" \
            "${FTP_BASE_URL}" >/dev/null 2>&1; then
        log "Arquivo inválido removido do destino."
    else
        log "AVISO: não foi possível remover ${ARQUIVO_FINAL}; remova manualmente."
    fi
    exit 1
fi

if [ "$RENAME_RC" -ne 0 ]; then
    if [ -n "$REMOTE_FINAL" ] && [ "$REMOTE_FINAL" -eq "$SIZE_SENT" ]; then
        log "AVISO: curl retornou $RENAME_RC no rename, mas o arquivo final confere."
    else
        UPLOAD_FINALIZED=0
        log "ERRO: falha ao renomear ${ARQUIVO_TEMP} para ${ARQUIVO_FINAL}."
        exit 1
    fi
fi

if [ -z "$REMOTE_FINAL" ]; then
    log "AVISO: não foi possível confirmar o tamanho final (SIZE indisponível)."
fi

# ---------------------- destino do arquivo local ----------------------
if [ -n "${LOCAL_TEMP:-}" ]; then
    if [ -n "${XEN_REPO_DIR:-}" ]; then
        if mkdir -p "$XEN_REPO_DIR" 2>/dev/null; then
            REPO_DEST="${XEN_REPO_DIR%/}/${ARQUIVO_FINAL}"
            if mv -f "$LOCAL_TEMP" "$REPO_DEST" 2>/dev/null; then
                log "Arquivo local movido para o repositório: $REPO_DEST"
                LOCAL_TEMP=""
            else
                log "AVISO: falha ao mover arquivo local para $REPO_DEST; mantido em $LOCAL_TEMP"
            fi
        else
            log "AVISO: não foi possível criar XEN_REPO_DIR: $XEN_REPO_DIR; arquivo mantido em $LOCAL_TEMP"
        fi
    else
        rm -f "$LOCAL_TEMP" 2>/dev/null || true
        LOCAL_TEMP=""
    fi
fi

# --------------------------- relatório -------------------------------
END_EPOCH=$(date +%s)
ELAPSED=$((END_EPOCH - START_EPOCH))
[ "$ELAPSED" -gt 0 ] || ELAPSED=1

TRANSFER_ELAPSED=$((TRANSFER_END - TRANSFER_START))
[ "$TRANSFER_ELAPSED" -gt 0 ] || TRANSFER_ELAPSED=1

SPEED=$(awk -v b="$SIZE_SENT" -v s="$TRANSFER_ELAPSED" 'BEGIN {
    printf "%.2f MB/s (%.1f Mbps)", b / s / 1000000, (b * 8) / s / 1000000
}')

log "[4/4] Removendo snapshot..."
remove_snapshot || true

log "========================================================"
log "SUCESSO: backup finalizado e verificado."
log "Arquivo: $ARQUIVO_FINAL"
log "Bytes:   $SIZE_SENT ($(human_bytes "$SIZE_SENT"))"
log "Tempo:   $(format_duration "$ELAPSED") total, $(format_duration "$TRANSFER_ELAPSED") de envio"
log "Média:   $SPEED"
if [ "${UPLOAD_ATTEMPTS:-0}" -gt 1 ]; then
    log "Upload:  concluído após $UPLOAD_ATTEMPTS tentativas"
fi
log "Log:     $LOG_FILE"
if [ -n "${SNAP_UUID:-}" ]; then
    log "AVISO: o snapshot $SNAP_UUID ainda existe no host; remova manualmente."
fi
log "========================================================"
