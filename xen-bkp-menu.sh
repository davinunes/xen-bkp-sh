#!/bin/bash
#
# Função: Menu interativo para escolher VMs no XCP-ng e executar o backup
#         via exporta-vm-stream-silent.sh (XenAPI + Stream HTTP -> FTP).
# Versão: 1.0 (Fase 2c)
#
# Uso:
#   bash xen-bkp-menu.sh
#   bash xen-bkp-menu.sh --list
#   bash xen-bkp-menu.sh --config /root/xen-bkp.conf --backup-all --yes
#   bash xen-bkp-menu.sh --config /root/xen-bkp.conf --plan /root/plano.txt --yes
#   bash xen-bkp-menu.sh --cleanup-snapshots
#   bash xen-bkp-menu.sh --sr-list
#
# Requer: bash, xe, curl e exporta-vm-stream-silent.sh no dom0.
# Execute como root.

set -Eeuo pipefail
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BACKUP_SCRIPT="${BACKUP_SCRIPT:-$SCRIPT_DIR/exporta-vm-stream-silent.sh}"
UPLOAD_SCRIPT="${UPLOAD_SCRIPT:-$SCRIPT_DIR/envia-staging.sh}"
LOG_DIR="${LOG_DIR:-/var/log/xen-backup}"

MODE="menu"
CONFIG_FILE=""
PLAN_FILE=""
DRY_RUN=0
ASSUME_YES=0
STOP_ON_ERROR=0

FTP_IP="${FTP_IP:-}"
FTP_USER="${FTP_USER:-}"
FTP_PASS="${FTP_PASS:-}"
XEN_PASS="${XEN_PASS:-}"
FTP_PORT="${FTP_PORT:-}"
FTP_DIR="${FTP_DIR:-}"
XEN_EXPORT_SCHEME="${XEN_EXPORT_SCHEME:-}"
XEN_EXPORT_MODE="${XEN_EXPORT_MODE:-}"
XEN_TMP_DIR="${XEN_TMP_DIR:-}"
XEN_UPLOAD_AFTER_EXPORT="${XEN_UPLOAD_AFTER_EXPORT:-0}"
STAGING_DIR="${STAGING_DIR:-}"
FTP_IP_FAMILY="${FTP_IP_FAMILY:-}"
KEEP_SNAPSHOT_ON_FAILURE="${KEEP_SNAPSHOT_ON_FAILURE:-}"
XEN_REPO_DIR="${XEN_REPO_DIR:-}"
FTP_CONNECT_WAIT="${FTP_CONNECT_WAIT:-}"
UPLOAD_RETRY_WAIT="${UPLOAD_RETRY_WAIT:-}"
FTP_RETRY_DELAY="${FTP_RETRY_DELAY:-}"
FTP_RETRY_MAX_DELAY="${FTP_RETRY_MAX_DELAY:-}"
KEEP_LOCAL_ON_FAILURE="${KEEP_LOCAL_ON_FAILURE:-}"
CLEAN_REMOTE_PART_ON_FAILURE="${CLEAN_REMOTE_PART_ON_FAILURE:-}"

VM_UUIDS=()
VM_NAMES=()
VM_STATES=()
VISIBLE=()
SELECTED=()
PENDING_NAMES=()
PENDING_UUIDS=()
SIZE_UUIDS=()
SIZE_VIRTUAL=()
SIZE_USED=()
SIZE_OK=0
HAVE_DISK_SIZES=0
BUDGET_GIB=0

die() {
    printf 'ERRO: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Uso: xen-bkp-menu.sh [opções]

Sem opções:
  Abre o menu interativo.

Opções:
  --list                 Lista as VMs elegíveis e sai.
  --backup-all           Faz backup de todas as VMs elegíveis.
  --plan ARQUIVO         Faz backup das VMs do plano.
                         Formato: "nome|uuid" ou "uuid" por linha (# comentário).
  --cleanup-snapshots    Lista e remove snapshots SNAPSHOT_BKP_* órfãos.
  --upload-staging       Envia ao FTP os XVA prontos no staging.
  --sr-list              Mostra o espaço dos SRs.
  --disk-report          Lista VMs com tamanho virtual/alocado dos discos.
  --budget GIB           Com --disk-report, marca quais VMs cabem em GIB GiB.
  --config ARQUIVO       Carrega FTP_IP, FTP_USER, FTP_PASS, XEN_PASS, etc.
  --yes, -y              Não pede confirmação final.
  --stop-on-error        Para no primeiro erro (modo batch).
  --dry-run              Mostra o que seria feito, sem executar backup.
  --help, -h             Mostra esta ajuda.

Variáveis aceitas:
  FTP_IP FTP_PORT FTP_USER FTP_PASS XEN_PASS
  FTP_DIR FTP_IP_FAMILY XEN_EXPORT_SCHEME XEN_EXPORT_MODE XEN_TMP_DIR
  XEN_UPLOAD_AFTER_EXPORT XEN_REPO_DIR KEEP_SNAPSHOT_ON_FAILURE KEEP_LOCAL_ON_FAILURE
  FTP_CONNECT_WAIT UPLOAD_RETRY_WAIT FTP_RETRY_DELAY FTP_RETRY_MAX_DELAY
  CLEAN_REMOTE_PART_ON_FAILURE STAGING_DIR STAGING_MIN_AGE STAGING_SYNC
  LOG_DIR BACKUP_SCRIPT UPLOAD_SCRIPT

Exemplos:
  bash xen-bkp-menu.sh
  bash xen-bkp-menu.sh --list
  bash xen-bkp-menu.sh --config /root/xen-bkp.conf --backup-all --yes
  bash xen-bkp-menu.sh --config /root/xen-bkp.conf \
       --plan /root/plano.txt --yes
  bash xen-bkp-menu.sh --config /root/xen-bkp.conf --upload-staging --yes

O arquivo de configuração deve ter permissão 600:
  chmod 600 /root/xen-bkp.conf
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --list) MODE="list" ;;
            --backup-all)
                if [ "$MODE" = "plan" ]; then
                    die "use --backup-all ou --plan, não os dois."
                fi
                MODE="backup-all"
                ;;
            --plan)
                if [ "$MODE" = "backup-all" ]; then
                    die "use --backup-all ou --plan, não os dois."
                fi
                MODE="plan"
                PLAN_FILE="${2:-}"
                [ -n "$PLAN_FILE" ] || die "--plan exige um arquivo"
                shift
                ;;
            --cleanup-snapshots) MODE="cleanup-snapshots" ;;
            --upload-staging) MODE="upload-staging" ;;
            --sr-list) MODE="sr-list" ;;
            --disk-report) MODE="disk-report" ;;
            --budget)
                BUDGET_GIB="${2:-}"
                [ -n "$BUDGET_GIB" ] || die "--budget exige um valor em GiB"
                [[ "$BUDGET_GIB" =~ ^[0-9]+$ ]] || die "--budget deve ser inteiro (GiB)"
                shift
                ;;
            --config)
                CONFIG_FILE="${2:-}"
                [ -n "$CONFIG_FILE" ] || die "--config exige um arquivo"
                shift
                ;;
            --yes|-y) ASSUME_YES=1 ;;
            --stop-on-error) STOP_ON_ERROR=1 ;;
            --dry-run) DRY_RUN=1 ;;
            --help|-h) usage; exit 0 ;;
            *) die "opção desconhecida: $1 (use --help)" ;;
        esac
        shift
    done
}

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

require_xe() {
    command -v xe >/dev/null 2>&1 || \
        die "comando 'xe' não encontrado; execute no dom0 do XCP-ng."

    if [ "$(id -u)" -ne 0 ]; then
        printf 'AVISO: você não é root; o xe local pode falhar.\n' >&2
    fi
}

format_gib() {
    local b=${1:-}
    if [ -z "$b" ]; then
        printf '-'
        return
    fi
    awk -v b="$b" 'BEGIN { printf "%.1f GiB", b / 1073741824 }'
}

ftp_hostport() {
    if [[ "${FTP_IP}" == *:* ]]; then
        printf '[%s]:%s' "$FTP_IP" "$FTP_PORT"
    else
        printf '%s:%s' "$FTP_IP" "$FTP_PORT"
    fi
}

# Lê uuid/name-label/power-state/is-a-template/is-control-domain/is-a-snapshot
# em uma única chamada e filtra templates, dom0 e snapshots.
load_vms() {
    VM_UUIDS=()
    VM_NAMES=()
    VM_STATES=()

    local raw parsed
    raw=$(xe vm-list params=uuid,name-label,power-state,is-a-template,is-control-domain,is-a-snapshot 2>/dev/null) || \
        die "falha ao listar VMs com xe."

    parsed=$(printf '%s\n' "$raw" | awk '
        function flush() {
            if (uuid != "") {
                print uuid "\t" name "\t" state "\t" tpl "\t" ctl "\t" snap
            }
            uuid=""; name=""; state=""; tpl=""; ctl=""; snap=""
        }
        /^[[:space:]]*$/ { flush(); next }
        {
            line=$0
            sub(/^[^:]*:[[:space:]]*/, "", line)
            if ($0 ~ /^[[:space:]]*uuid[[:space:]]/) {
                if (uuid != "") flush()
                uuid=line
            } else if ($0 ~ /^[[:space:]]*name-label/) {
                name=line
            } else if ($0 ~ /^[[:space:]]*power-state/) {
                state=line
            } else if ($0 ~ /^[[:space:]]*is-a-template/) {
                tpl=line
            } else if ($0 ~ /^[[:space:]]*is-control-domain/) {
                ctl=line
            } else if ($0 ~ /^[[:space:]]*is-a-snapshot/) {
                snap=line
            }
        }
        END { flush() }
    ')

    local uuid name state tpl ctl snap
    while IFS=$'\t' read -r uuid name state tpl ctl snap; do
        [ -n "$uuid" ] || continue

        if [ "$tpl" = "true" ] || [ "$ctl" = "true" ] || [ "$snap" = "true" ]; then
            continue
        fi

        VM_UUIDS+=("$uuid")
        VM_NAMES+=("${name:-?}")
        VM_STATES+=("${state:-?}")
    done < <(printf '%s\n' "$parsed" | sort -t $'\t' -k2,2)
}

show_vm_table() {
    local filter=${1:-}
    VISIBLE=()

    local i count=${#VM_UUIDS[@]}
    for ((i = 0; i < count; i++)); do
        if [ -z "$filter" ] || [[ "${VM_NAMES[$i],,}" == *"${filter,,}"* ]]; then
            VISIBLE+=("$i")
        fi
    done

    printf '%3s  %-8s  %-39s  %s\n' '#' 'POWER' 'NOME' 'UUID'
    printf '%3s  %-8s  %-39s  %s\n' '---' '--------' '---------------------------------------' '------------------------------------'

    local j vcount=${#VISIBLE[@]}
    for ((j = 0; j < vcount; j++)); do
        i=${VISIBLE[$j]}
        printf '%3d  %-8s  %-39s  %s\n' \
            "$((j + 1))" "${VM_STATES[$i]}" "${VM_NAMES[$i]}" "${VM_UUIDS[$i]}"
    done

    if [ "${#VISIBLE[@]}" -eq 0 ]; then
        printf '  (nenhuma VM com o filtro atual)\n'
    fi
}

# ------------------------- utilitários de texto -----------------------

trim() {
    local s=${1:-}
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# Converte a saída padrão do xe em linhas TSV com os campos pedidos.
# Uso: printf '%s\n' "$raw" | xe_table uuid,name-label,power-state
xe_table() {
    awk -v keys="$1" '
        BEGIN { n = split(keys, K, ",") }
        function flush(   i, out) {
            if (seen) {
                out = ""
                for (i = 1; i <= n; i++) {
                    out = out (i > 1 ? "\t" : "") arr[K[i]]
                }
                print out
            }
            delete arr
            seen = 0
        }
        /^[[:space:]]*$/ { flush(); next }
        {
            key = $0
            sub(/:.*/, "", key)
            gsub(/^[[:space:]]+/, "", key)
            gsub(/[[:space:]]+$/, "", key)
            sub(/[[:space:]]*\(.*$/, "", key)

            val = $0
            sub(/^[^:]*:[[:space:]]*/, "", val)

            if (key == K[1]) {
                if (seen) flush()
                seen = 1
            }
            arr[key] = val
        }
        END { flush() }
    '
}

# ------------------------- seleção de VMs -----------------------------

is_selected() {
    local needle=$1 i count=${#SELECTED[@]}
    for ((i = 0; i < count; i++)); do
        [ "${SELECTED[$i]}" = "$needle" ] && return 0
    done
    return 1
}

select_add() {
    is_selected "$1" || SELECTED+=("$1")
}

select_remove() {
    local needle=$1 i count=${#SELECTED[@]}
    local -a keep=()
    for ((i = 0; i < count; i++)); do
        [ "${SELECTED[$i]}" = "$needle" ] && continue
        keep+=("${SELECTED[$i]}")
    done
    SELECTED=(${keep[@]+"${keep[@]}"})
}

show_selection() {
    local count=${#SELECTED[@]} i idx
    if [ "$count" -eq 0 ]; then
        printf '\nSelecionadas: (nenhuma)\n'
        return 0
    fi

    printf '\nSelecionadas (%d):\n' "$count"
    for ((i = 0; i < count; i++)); do
        idx=${SELECTED[$i]}
        printf '  - %-39s %s\n' "${VM_NAMES[$idx]}" "${VM_UUIDS[$idx]}"
    done
}

# apply_index_selection replace|add|remove "1 3-5 7"
apply_index_selection() {
    local mode=$1 list=$2
    local token n start end num i
    local count=${#VISIBLE[@]}
    local -a nums=()
    local -a valid=()
    local -a targets=()

    for token in $list; do
        if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            start=${BASH_REMATCH[1]}
            end=${BASH_REMATCH[2]}
            if [ "$start" -gt "$end" ]; then
                printf 'Intervalo inválido: %s\n' "$token" >&2
                continue
            fi
            for ((n = start; n <= end && n <= count; n++)); do
                nums+=("$n")
            done
        elif [[ "$token" =~ ^[0-9]+$ ]]; then
            nums+=("$token")
        else
            printf 'Ignorando: %s (use números, intervalos ou comandos)\n' "$token" >&2
        fi
    done

    for num in ${nums[@]+"${nums[@]}"}; do
        if [ "$num" -lt 1 ] || [ "$num" -gt "$count" ]; then
            printf 'Número fora da lista: %s\n' "$num" >&2
            continue
        fi
        valid+=("$num")
    done

    if [ "${#valid[@]}" -eq 0 ]; then
        printf 'Nenhum número válido.\n' >&2
        return 1
    fi

    for i in ${valid[@]+"${valid[@]}"}; do
        targets+=("${VISIBLE[$((i - 1))]}")
    done

    case "$mode" in
        replace) SELECTED=() ;;
        add|remove) ;;
        *) die "modo de seleção desconhecido: $mode" ;;
    esac

    for i in ${targets[@]+"${targets[@]}"}; do
        case "$mode" in
            remove) select_remove "$i" ;;
            *)      select_add "$i" ;;
        esac
    done
}

# ------------------------- execução do backup -------------------------

ftp_base_display() {
    local dir=""
    if [ -n "${FTP_DIR:-}" ]; then
        dir="/${FTP_DIR}"
    fi

    if [[ "$FTP_IP" == *:* ]]; then
        printf 'ftp://[%s]:%s%s/' "$FTP_IP" "$FTP_PORT" "$dir"
    else
        printf 'ftp://%s:%s%s/' "$FTP_IP" "$FTP_PORT" "$dir"
    fi
}

ensure_config() {
    local interactive=${1:-0}

    if [ "$interactive" -eq 1 ]; then
        if [ -z "$FTP_IP" ]; then
            printf 'IP ou host do FTP: '
            read -r FTP_IP || die "entrada cancelada."
        fi
        if [ -z "$FTP_USER" ]; then
            printf 'Usuário FTP: '
            read -r FTP_USER || die "entrada cancelada."
        fi
        if [ -z "$FTP_PASS" ]; then
            printf 'Senha FTP: '
            read -r -s FTP_PASS || die "entrada cancelada."
            printf '\n'
        fi
        if [ -z "$XEN_PASS" ]; then
            printf 'Senha root do XCP-ng: '
            read -r -s XEN_PASS || die "entrada cancelada."
            printf '\n'
        fi
    fi

    [ -n "$FTP_IP" ]   || die "FTP_IP não definido (use --config ou as variáveis de ambiente)."
    [ -n "$FTP_USER" ] || die "FTP_USER não definido."
    [ -n "$FTP_PASS" ] || die "FTP_PASS não definido."
    [ -n "$XEN_PASS" ] || die "XEN_PASS não definido."

    FTP_PORT=${FTP_PORT:-21}
    if ! [[ "$FTP_PORT" =~ ^[0-9]+$ ]]; then
        die "FTP_PORT inválida: $FTP_PORT"
    fi

    FTP_DIR="${FTP_DIR#/}"
    FTP_DIR="${FTP_DIR%/}"
    FTP_DIR=$(printf '%s' "$FTP_DIR" | tr -s '/')
    if [ -n "$FTP_DIR" ] && ! [[ "$FTP_DIR" =~ ^[A-Za-z0-9._/-]+$ ]]; then
        die "FTP_DIR contém caracteres inválidos: $FTP_DIR"
    fi

    case "${FTP_IP_FAMILY:-}" in
        ""|4|6) ;;
        *) die "FTP_IP_FAMILY deve ser 4 ou 6." ;;
    esac
}

prepare_env() {
    [ -f "$BACKUP_SCRIPT" ] || die "script de backup não encontrado: $BACKUP_SCRIPT"

    case "${XEN_UPLOAD_AFTER_EXPORT:-0}" in
        0|1) ;;
        *) die "XEN_UPLOAD_AFTER_EXPORT deve ser 0 ou 1." ;;
    esac

    if [ "$XEN_UPLOAD_AFTER_EXPORT" = "0" ]; then
        if [ -n "${XEN_EXPORT_MODE:-}" ] && [ "$XEN_EXPORT_MODE" != "xe-file" ]; then
            printf 'AVISO: export só para staging exige xe-file; usando xe-file (era %s).\n' \
                "$XEN_EXPORT_MODE" >&2
        fi
        XEN_EXPORT_MODE="xe-file"
        XEN_TMP_DIR="${XEN_TMP_DIR:-${STAGING_DIR:-/mnt/xva-staging}}"
        STAGING_DIR="${STAGING_DIR:-$XEN_TMP_DIR}"
    fi

    LOG_DIR=${LOG_DIR:-/var/log/xen-backup}
    export LOG_DIR
    export FTP_IP_FAMILY
    export FTP_DIR
    export FTP_IP FTP_PORT FTP_USER FTP_PASS
    export XEN_UPLOAD_AFTER_EXPORT
    if [ -n "${XEN_EXPORT_SCHEME:-}" ]; then export XEN_EXPORT_SCHEME; fi
    export XEN_EXPORT_MODE
    export XEN_TMP_DIR
    if [ -n "${STAGING_DIR:-}" ]; then export STAGING_DIR; fi
    export KEEP_SNAPSHOT_ON_FAILURE
    for _v in XEN_REPO_DIR KEEP_LOCAL_ON_FAILURE CLEAN_REMOTE_PART_ON_FAILURE \
              FTP_CONNECT_WAIT UPLOAD_RETRY_WAIT FTP_RETRY_DELAY FTP_RETRY_MAX_DELAY \
              STAGING_MIN_AGE STAGING_SYNC; do
        if [ -n "${!_v:-}" ]; then export "$_v"; fi
    done

    if [ -n "${CURL_CONNECT_TIMEOUT:-}" ]; then export CURL_CONNECT_TIMEOUT; fi
    if [ -n "${CURL_STALL_TIME:-}" ]; then export CURL_STALL_TIME; fi
    if [ -n "${CURL_STALL_SPEED:-}" ]; then export CURL_STALL_SPEED; fi
}

run_one() {
    local name=$1 uuid=$2

    if [ "$DRY_RUN" -eq 1 ]; then
        printf 'DRY-RUN: bash %q %q %q %q %q %q %q %q\n' \
            "$BACKUP_SCRIPT" "$name" "$uuid" \
            "$FTP_IP" "$FTP_USER" '***' '***' "$FTP_PORT"
        return 0
    fi

    bash "$BACKUP_SCRIPT" \
        "$name" "$uuid" "$FTP_IP" "$FTP_USER" "$FTP_PASS" "$XEN_PASS" "$FTP_PORT"
}

# Calcula tamanho virtual e alocado dos discos das VMs em SIZE_UUIDS.
# Preenche SIZE_VIRTUAL/SIZE_USED (bytes) e SIZE_OK.
compute_disk_sizes() {
    local total=${#SIZE_UUIDS[@]}
    local i

    SIZE_VIRTUAL=()
    SIZE_USED=()
    SIZE_OK=0
    for ((i = 0; i < total; i++)); do
        SIZE_VIRTUAL[i]=0
        SIZE_USED[i]=0
    done

    [ "$total" -gt 0 ] || return 0

    local vbd_raw vbd_rows vdi_raw vdi_rows
    vbd_raw=$(xe vbd-list params=vm-uuid,vdi-uuid,type,empty 2>/dev/null) || return 0
    vbd_rows=$(printf '%s\n' "$vbd_raw" | xe_table vm-uuid,vdi-uuid,type,empty)

    local -A vdi_index=()
    local vmuuid vdiuuid vtype vempty
    while IFS=$'\t' read -r vmuuid vdiuuid vtype vempty; do
        [ -n "$vdiuuid" ] || continue
        [ "$vtype" = "Disk" ] || continue
        [ "$vempty" = "false" ] || continue
        for ((i = 0; i < total; i++)); do
            if [ "${SIZE_UUIDS[$i]}" = "$vmuuid" ]; then
                vdi_index["$vdiuuid"]=$i
                break
            fi
        done
    done <<< "${vbd_rows:-}"

    [ "${#vdi_index[@]}" -gt 0 ] || return 0

    vdi_raw=$(xe vdi-list params=uuid,virtual-size,physical-utilisation 2>/dev/null) || return 0
    vdi_rows=$(printf '%s\n' "$vdi_raw" | xe_table uuid,virtual-size,physical-utilisation)

    local vuuid vsize puse idx
    while IFS=$'\t' read -r vuuid vsize puse; do
        [ -n "$vuuid" ] || continue
        [ -n "${vdi_index[$vuuid]:-}" ] || continue
        idx=${vdi_index[$vuuid]}
        SIZE_VIRTUAL[$idx]=$(( ${SIZE_VIRTUAL[$idx]:-0} + ${vsize:-0} ))
        SIZE_USED[$idx]=$(( ${SIZE_USED[$idx]:-0} + ${puse:-0} ))
    done <<< "${vdi_rows:-}"

    SIZE_OK=1
    return 0
}

pending_disk_sizes() {
    SIZE_UUIDS=(${PENDING_UUIDS[@]+"${PENDING_UUIDS[@]}"})
    compute_disk_sizes
    HAVE_DISK_SIZES=$SIZE_OK
}

show_pending() {
    local count=${#PENDING_UUIDS[@]} i
    local extra tv=0 tu=0

    for ((i = 0; i < count; i++)); do
        extra=""
        if [ "${HAVE_DISK_SIZES:-0}" -eq 1 ]; then
            extra=$(printf '  %s virt / %s aloc' \
                "$(format_gib "${SIZE_VIRTUAL[$i]:-0}")" \
                "$(format_gib "${SIZE_USED[$i]:-0}")")
            tv=$((tv + ${SIZE_VIRTUAL[$i]:-0}))
            tu=$((tu + ${SIZE_USED[$i]:-0}))
        fi
        printf '  %2d. %-39s %s%s\n' \
            "$((i + 1))" "${PENDING_NAMES[$i]}" "${PENDING_UUIDS[$i]}" "$extra"
    done

    if [ "${HAVE_DISK_SIZES:-0}" -eq 1 ]; then
        printf '  Total: %s virtuais, %s alocados (XVA previsto ~%s)\n' \
            "$(format_gib "$tv")" "$(format_gib "$tu")" "$(format_gib "$tu")"
    fi
}

confirm() {
    local prompt=$1
    local answer=""

    if [ "$ASSUME_YES" -eq 1 ]; then
        return 0
    fi

    printf '%s [s/N] ' "$prompt"
    read -r answer || return 1
    case "$answer" in
        s|S|y|Y|sim|SIM) return 0 ;;
        *) return 1 ;;
    esac
}

run_batch() {
    local total=${#PENDING_UUIDS[@]}
    local i name uuid rc
    local ok=0 fail=0
    local -a failed=()

    for ((i = 0; i < total; i++)); do
        name=${PENDING_NAMES[$i]}
        uuid=${PENDING_UUIDS[$i]}

        printf '\n'
        printf '========================================================\n'
        printf '[%d/%d] %s (%s)\n' "$((i + 1))" "$total" "$name" "$uuid"
        printf '========================================================\n'

        if run_one "$name" "$uuid"; then
            ok=$((ok + 1))
            printf 'CONCLUÍDO: %s\n' "$name"
        else
            rc=$?
            fail=$((fail + 1))
            failed+=("$name")
            printf 'FALHOU: %s (rc=%d)\n' "$name" "$rc" >&2
            if [ "$STOP_ON_ERROR" -eq 1 ]; then
                printf 'Parando por --stop-on-error.\n' >&2
                break
            fi
        fi
    done

    printf '\n========================================================\n'
    if [ "$DRY_RUN" -eq 1 ]; then
        printf 'DRY-RUN: %d VM(s) simulada(s), nada foi enviado.\n' "$ok"
    else
        printf 'Resumo: %d concluída(s), %d falha(s).\n' "$ok" "$fail"
        local j
        for ((j = 0; j < ${#failed[@]}; j++)); do
            printf '  FALHOU: %s\n' "${failed[$j]}"
        done
    fi
    printf '========================================================\n'

    [ "$fail" -eq 0 ]
}

run_staging_upload() {
    local send_all=${1:-0}

    [ -f "$UPLOAD_SCRIPT" ] || {
        printf 'ERRO: script de envio não encontrado: %s\n' "$UPLOAD_SCRIPT" >&2
        return 1
    }

    local stage="${STAGING_DIR:-${XEN_TMP_DIR:-/mnt/xva-staging}}"
    local -a args=(--dir "$stage")

    if [ -n "$CONFIG_FILE" ]; then
        args+=(--config "$CONFIG_FILE")
    fi
    if [ "$send_all" -eq 1 ]; then
        args+=(--all)
    fi
    if [ "$ASSUME_YES" -eq 1 ]; then
        args+=(--yes)
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        args+=(--dry-run)
    fi

    bash "$UPLOAD_SCRIPT" "${args[@]}"
}

backup_pending() {
    local title=$1
    local total=${#PENDING_UUIDS[@]}

    if [ "$total" -eq 0 ]; then
        printf 'Nenhuma VM para backup.\n'
        return 0
    fi

    printf '\n%s\n' "$title"
    pending_disk_sizes
    show_pending
    printf '\nDestino: %s\n' "$(ftp_base_display)"
    if [ -n "${XEN_EXPORT_MODE:-}" ]; then
        printf 'Export:  %s\n' "$XEN_EXPORT_MODE"
    fi
    if [ "${XEN_UPLOAD_AFTER_EXPORT:-0}" = "0" ]; then
        printf 'Staging: %s\n' "${STAGING_DIR:-${XEN_TMP_DIR:-/mnt/xva-staging}}"
        printf 'Upload:  sob demanda (menu "u" ou --upload-staging)\n'
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        printf 'Modo: DRY-RUN (nada será enviado)\n'
    fi

    if ! confirm "Iniciar backup de $total VM(s)?"; then
        printf 'Cancelado.\n'
        return 0
    fi

    run_batch
}

build_pending_from_selection() {
    PENDING_NAMES=()
    PENDING_UUIDS=()

    local i idx count=${#SELECTED[@]}
    for ((i = 0; i < count; i++)); do
        idx=${SELECTED[$i]}
        PENDING_NAMES+=("${VM_NAMES[$idx]}")
        PENDING_UUIDS+=("${VM_UUIDS[$idx]}")
    done
}

build_pending_all() {
    PENDING_NAMES=()
    PENDING_UUIDS=()

    local i count=${#VM_UUIDS[@]}
    for ((i = 0; i < count; i++)); do
        PENDING_NAMES+=("${VM_NAMES[$i]}")
        PENDING_UUIDS+=("${VM_UUIDS[$i]}")
    done
}

# ------------------------------ plano ---------------------------------

load_plan() {
    [ -f "$PLAN_FILE" ] || die "plano não encontrado: $PLAN_FILE"

    PENDING_NAMES=()
    PENDING_UUIDS=()

    local line name uuid lineno=0
    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        line=${line%$'\r'}
        line=$(trim "$line")

        [ -n "$line" ] || continue
        case "$line" in
            \#*) continue ;;
        esac

        if [[ "$line" == *"|"* ]]; then
            name=$(trim "${line%%|*}")
            uuid=$(trim "${line#*|}")
        else
            name=""
            uuid=$line
        fi

        if ! [[ "$uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
            printf 'AVISO: linha %d ignorada (UUID inválido): %s\n' "$lineno" "$line" >&2
            continue
        fi

        if [ -z "$name" ]; then
            name=$(xe vm-param-get uuid="$uuid" param-name=name-label 2>/dev/null || true)
            if [ -z "$name" ]; then
                printf 'AVISO: linha %d: VM %s não encontrada; ignorando.\n' \
                    "$lineno" "$uuid" >&2
                continue
            fi
        fi

        PENDING_NAMES+=("$name")
        PENDING_UUIDS+=("$uuid")
    done < "$PLAN_FILE"

    [ "${#PENDING_UUIDS[@]}" -gt 0 ] || die "nenhuma VM válida no plano $PLAN_FILE"
}

# --------------------------- menu interativo --------------------------

interactive_menu() {
    load_vms
    if [ "${#VM_UUIDS[@]}" -eq 0 ]; then
        die "nenhuma VM elegível encontrada (ou falha ao executar xe)."
    fi

    local filter=""
    local line i

    while true; do
        printf '\n'
        if [ -n "$filter" ]; then
            printf 'Filtro: "%s"\n' "$filter"
        fi

        show_vm_table "$filter"
        show_selection

        printf '\nComandos:\n'
        printf '  1 3-5    seleciona (substitui a seleção)\n'
        printf '  +2       adiciona      -2  remove\n'
        printf '  a todas  n limpar      l  listar selecionadas\n'
        printf '  /texto   filtra        /  limpa o filtro\n'
        printf '  u        enviar staging (upload pendente)\n'
        printf '  r        executar      q  sair\n'
        printf 'Escolha: '

        if ! read -r line; then
            printf '\n'
            break
        fi

        line=$(trim "$line")
        [ -n "$line" ] || continue

        case "$line" in
            q|Q|sair|SAIR)
                break
                ;;
            a|A|all|todas)
                local vcount=${#VISIBLE[@]}
                for ((i = 0; i < vcount; i++)); do
                    select_add "${VISIBLE[$i]}"
                done
                ;;
            n|N|none|nenhuma|limpar)
                SELECTED=()
                ;;
            l|L|lista|listar)
                show_selection
                ;;
            r|R|run|executar)
                build_pending_from_selection
                backup_pending "Resumo do backup" || true
                ;;
            u|U|upload|enviar)
                run_staging_upload 0 || true
                ;;
            /)
                filter=""
                ;;
            /*)
                filter=$(trim "${line#/}")
                ;;
            +*)
                apply_index_selection add "$(trim "${line#+}")" || true
                ;;
            -*)
                apply_index_selection remove "$(trim "${line#-}")" || true
                ;;
            *)
                apply_index_selection replace "$line" || true
                ;;
        esac
    done

    printf 'Saindo.\n'
}

# ------------------------- limpeza de snapshots -----------------------

cleanup_snapshots() {
    require_xe

    local raw rows
    raw=$(xe snapshot-list params=uuid,name-label 2>/dev/null) || \
        die "falha ao listar snapshots com xe."
    rows=$(printf '%s\n' "$raw" | xe_table uuid,name-label)

    local -a su=()
    local -a sn=()
    local uuid name
    while IFS=$'\t' read -r uuid name; do
        [ -n "$uuid" ] || continue
        case "$name" in
            SNAPSHOT_BKP_*) su+=("$uuid"); sn+=("$name") ;;
        esac
    done <<< "${rows:-}"

    local total=${#su[@]} i
    if [ "$total" -eq 0 ]; then
        printf 'Nenhum snapshot SNAPSHOT_BKP_* encontrado.\n'
        return 0
    fi

    printf 'Snapshots de backup encontrados:\n'
    for ((i = 0; i < total; i++)); do
        printf '  %2d. %-50s %s\n' "$((i + 1))" "${sn[$i]}" "${su[$i]}"
    done

    if ! confirm "Remover $total snapshot(s)?"; then
        printf 'Cancelado.\n'
        return 0
    fi

    local ok=0 fail=0
    for ((i = 0; i < total; i++)); do
        printf 'Removendo %s... ' "${sn[$i]}"
        if xe snapshot-uninstall uuid="${su[$i]}" force=true >/dev/null 2>&1; then
            printf 'ok\n'
            ok=$((ok + 1))
        else
            printf 'FALHOU\n'
            fail=$((fail + 1))
        fi
    done

    printf 'Resumo: %d removido(s), %d falha(s).\n' "$ok" "$fail"
    [ "$fail" -eq 0 ]
}

# ----------------------------- espaço dos SRs -------------------------

sr_list() {
    require_xe

    local raw rows
    raw=$(xe sr-list params=uuid,name-label,type,content-type,physical-size,physical-utilisation 2>/dev/null) || \
        die "falha ao listar SRs com xe."
    rows=$(printf '%s\n' "$raw" | xe_table uuid,name-label,type,content-type,physical-size,physical-utilisation)

    printf '%-36s  %-28s  %-10s  %10s  %10s  %5s\n' \
        'UUID' 'NOME' 'TIPO' 'TOTAL' 'LIVRE' 'USO'
    printf '%-36s  %-28s  %-10s  %10s  %10s  %5s\n' \
        '------------------------------------' \
        '----------------------------' '----------' '----------' '----------' '-----'

    local uuid name type ctype size used free pct
    while IFS=$'\t' read -r uuid name type ctype size used; do
        [ -n "$uuid" ] || continue

        free=""
        pct="-"
        if [[ "$size" =~ ^[0-9]+$ ]] && [[ "$used" =~ ^[0-9]+$ ]] && [ "$size" -gt 0 ]; then
            free=$((size - used))
            pct=$(awk -v u="$used" -v s="$size" 'BEGIN { printf "%d%%", (u * 100) / s }')
        fi

        printf '%-36s  %-28.28s  %-10.10s  %10s  %10s  %5s\n' \
            "$uuid" "$name" "$type" "$(format_gib "$size")" "$(format_gib "$free")" "$pct"
    done <<< "${rows:-}"
}

# --------------------------- tamanhos dos discos ----------------------

disk_report() {
    require_xe
    load_vms

    if [ "${#VM_UUIDS[@]}" -eq 0 ]; then
        printf 'Nenhuma VM elegível encontrada.\n'
        return 0
    fi

    SIZE_UUIDS=(${VM_UUIDS[@]+"${VM_UUIDS[@]}"})
    compute_disk_sizes

    if [ "$SIZE_OK" -ne 1 ]; then
        printf 'AVISO: não foi possível ler os tamanhos via xe.\n' >&2
    fi

    local i name uuid v u fits
    printf '%-39s  %10s  %10s' 'NOME' 'VIRTUAL' 'ALOCADO'
    if [ "$BUDGET_GIB" -gt 0 ]; then
        printf '  %-5s' 'CABE'
    fi
    printf '  %s\n' 'UUID'

    local total_v=0 total_u=0
    for ((i = 0; i < ${#VM_UUIDS[@]}; i++)); do
        name=${VM_NAMES[$i]}
        uuid=${VM_UUIDS[$i]}
        v=${SIZE_VIRTUAL[$i]:-0}
        u=${SIZE_USED[$i]:-0}
        total_v=$((total_v + v))
        total_u=$((total_u + u))

        printf '%-39.39s  %10s  %10s' "$name" \
            "$(format_gib "$v")" "$(format_gib "$u")"
        if [ "$BUDGET_GIB" -gt 0 ]; then
            if [ "$u" -le $((BUDGET_GIB * 1024 * 1024 * 1024)) ]; then
                fits='sim'
            else
                fits='NAO'
            fi
            printf '  %-5s' "$fits"
        fi
        printf '  %s\n' "$uuid"
    done

    printf '%-39s  %10s  %10s' 'TOTAL' \
        "$(format_gib "$total_v")" "$(format_gib "$total_u")"
    if [ "$BUDGET_GIB" -gt 0 ]; then
        printf '  %-5s' ''
    fi
    printf '\n'

    if [ "$BUDGET_GIB" -gt 0 ]; then
        printf 'Obs.: cada export cabe no maior XVA; no fluxo novo os XVA ficam no staging até o envio.\n'
    fi
}

# ------------------------------- main ---------------------------------

main() {
    parse_args "$@"
    load_config

    case "$MODE" in
        list)
            require_xe
            load_vms
            show_vm_table ""
            ;;
        sr-list)
            sr_list
            ;;
        disk-report)
            disk_report
            ;;
        cleanup-snapshots)
            cleanup_snapshots
            ;;
        upload-staging)
            prepare_env
            run_staging_upload 1
            ;;
        menu)
            ensure_config 1
            require_xe
            prepare_env
            interactive_menu
            ;;
        backup-all)
            ensure_config 0
            require_xe
            prepare_env
            load_vms
            build_pending_all
            backup_pending "Backup de todas as VMs elegíveis"
            ;;
        plan)
            ensure_config 0
            require_xe
            prepare_env
            load_plan
            backup_pending "Backup do plano $PLAN_FILE"
            ;;
        *)
            die "modo desconhecido: $MODE"
            ;;
    esac
}

main "$@"


