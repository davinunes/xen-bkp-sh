#!/bin/bash
# Versão 7.1 - Autenticação Híbrida (API Xen Pass + SSH Key PVE)

NOME_VM=$1
VM_UUID=$2
PVE_IP=$3
PVE_USER=$4
DEST_PATH=${5:-"/tmp/import"}

if [ $# -lt 4 ]; then
    echo "Uso: $0 <Nome> <UUID_VM> <IP_PVE> <User_PVE> [Caminho_Destino]"
    exit 1
fi

# Pede a senha do Xen de forma segura (não aparece no terminal)
read -sp "Digite a senha do ROOT do XenServer: " XEN_PASS
echo -e "\n"

DATA_ARQUIVO=$(date +%d-%m-%Y_%H-%M-%S)
ARQUIVO_FINAL="${NOME_VM}_${DATA_ARQUIVO}.xva"

echo "Calculando tamanho da VM..."
TAMANHO_BYTES=$(xe vbd-list vm-uuid=$VM_UUID type=Disk params=vdi-uuid --minimal | \
    tr ',' ' ' | xargs -n 1 -I {} xe vdi-param-get uuid={} param-name=virtual-size | \
    awk '{s+=$1} END {print s}')

echo "========================================================"
echo " MIGRATION: XEN -> PVE (via SSH Key)"
echo " VM: $NOME_VM"
echo " Destino: $PVE_USER@$PVE_IP:$DEST_PATH/$ARQUIVO_FINAL"
echo "========================================================"

# Criar Snapshot
SNAP_UUID=$(xe vm-snapshot uuid="$VM_UUID" new-name-label="SNAPSHOT_MIGRA_${NOME_VM}")
xe template-param-set is-a-template=false ha-always-run=false uuid=$SNAP_UUID

# --- TRANSFERÊNCIA COM CHECK DE PV E SSH ROBUSTO ---
XEN_EXPORT_URL="https://localhost/export?uuid=${SNAP_UUID}"

echo "[2/3] Iniciando transferência..."

# Adicionamos -o StrictHostKeyChecking=no para evitar o travamento do "yes/no"
SSH_OPTS="-o StrictHostKeyChecking=no"

if command -v pv &> /dev/null; then
    # Se tem PV, usa com barra
    curl -k -u "root:${XEN_PASS}" -sS "${XEN_EXPORT_URL}" | \
    pv -s $TAMANHO_BYTES -N "Enviando" | \
    ssh $SSH_OPTS "${PVE_USER}@${PVE_IP}" "cd ${DEST_PATH} && tar --to-command=./xva-conv.sh -xf -"
else
    # Se não tem PV, vai no modo silencioso
    echo "Aviso: 'pv' não encontrado. Transferindo sem barra de progresso..."
    curl -k -u "root:${XEN_PASS}" -sS "${XEN_EXPORT_URL}" | \
    ssh $SSH_OPTS "${PVE_USER}@${PVE_IP}" "cd ${DEST_PATH} && tar --to-command=./xva-conv.sh -xf -"
fi

STATUS_PIPE=$?

# Limpeza
xe vm-uninstall uuid=$SNAP_UUID force=true > /dev/null

if [ $STATUS_PIPE -eq 0 ]; then
    echo -e "\n✅ SUCESSO: O arquivo já está no Proxmox!"
else
    echo -e "\n❌ ERRO: Verifique a senha do Xen ou a conexão SSH."
    exit 1
fi
