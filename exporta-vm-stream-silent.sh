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
#   LOG_DIR=/var/log/xen-backup  diretório dos logs
#   CURL_CONNECT_TIMEOUT=30      timeout de conexão (segundos)
#   CURL_STALL_TIME=300          aborta se ficar abaixo de CURL_STALL_SPEED por N s
#   CURL_STALL_SPEED=1024        limite de velocidade para detectar travamento (B/s)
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

# --------------------------- estado e limpeza -------------------------
SNAP_UUID=""
SIZE_FILE=""
LOCAL_TEMP=""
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
        rm -f "$LOCAL_TEMP" 2>/dev/null || true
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
        delete_remote_temp || true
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
log "      Destino: $FTP_URL_TEMP"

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
        xe vm-export uuid="$SNAP_UUID" filename="$LOCAL_TEMP"
        RC_XEN=$?
        if [ "$RC_XEN" -eq 0 ]; then
            UPLOAD_STARTED=1
            curl "${FTP_CURL_OPTS[@]}" \
                 $CURL_IP_OPT $FTP_GLOB_OPT \
                 --user "${FTP_USER}:${FTP_PASS}" \
                 -T "$LOCAL_TEMP" \
                 -w '%{size_upload}\n' \
                 "$FTP_URL_TEMP" > "$SIZE_FILE"
            RC_FTP=$?
        fi
        ;;
esac

set -e
TRANSFER_END=$(date +%s)

if [ "$RC_XEN" -eq 0 ] && [ "$RC_FTP" -eq 0 ] && [ "$XEN_EXPORT_MODE" = "xe-file" ]; then
    rm -f "$LOCAL_TEMP" 2>/dev/null || true
    LOCAL_TEMP=""
fi

SIZE_SENT=$(tr -cd '0-9' < "$SIZE_FILE" 2>/dev/null || true)
SIZE_SENT=${SIZE_SENT:-0}

if [ "$RC_XEN" -ne 0 ]; then
    log "ERRO: export falhou (modo=$XEN_EXPORT_MODE, rc=$RC_XEN, bytes=$SIZE_SENT)."
    exit 1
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
ftp_size() {
    local url=$1
    curl -sS $CURL_IP_OPT $FTP_GLOB_OPT --head \
         --user "${FTP_USER}:${FTP_PASS}" \
         "$url" 2>/dev/null \
      | awk 'tolower($1) == "content-length:" { gsub("\r", "", $2); print $2; exit }' \
      | tr -cd '0-9'
}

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
log "Log:     $LOG_FILE"
if [ -n "${SNAP_UUID:-}" ]; then
    log "AVISO: o snapshot $SNAP_UUID ainda existe no host; remova manualmente."
fi
log "========================================================"
