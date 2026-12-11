#!/bin/bash
#
# Função: Backup via Stream API HTTP com Barra de Progresso Real (requer 'pv')
# Autor: Davi Nunes (Refinado por Gemini)
# Versão: 6.0 (Pro UI Edition)
#
# Uso: ./exporta-vm-pro.sh <NOME_BKP> <UUID_VM> <IP_FTP> <USER_FTP> <SENHA_FTP> <SENHA_ROOT_XEN>

set -o pipefail

# Parâmetros
NOME_VM=$1
VM_UUID=$2
FTP_IP=$3
FTP_USER=$4
FTP_PASS=$5
XEN_USER="root"
XEN_PASS=$6

if [ $# -ne 6 ]; then
    echo "Uso: $0 <Nome> <UUID_VM> <IP_FTP> <User> <Pass> <Pass_Root_Xen>"
    exit 1
fi

# Tratamento de logs e nomes
DATA_ARQUIVO=$(date +%d-%m-%Y_%H-%M-%S)
ARQUIVO_FINAL="${NOME_VM}_${DATA_ARQUIVO}.xva"

# 1. Calcular o tamanho estimado (Soma dos VDIs)
# Isso permite que a barra de progresso saiba onde é o "100%"
echo "Calculando tamanho da VM..."
TAMANHO_BYTES=$(xe vbd-list vm-uuid=$VM_UUID type=Disk params=vdi-uuid --minimal | \
    tr ',' ' ' | \
    xargs -n 1 -I {} xe vdi-param-get uuid={} param-name=virtual-size | \
    awk '{s+=$1} END {print s}')

# Se falhar o calculo, define como 0
if [ -z "$TAMANHO_BYTES" ]; then TAMANHO_BYTES=0; fi
TAMANHO_GB=$(expr $TAMANHO_BYTES / 1024 / 1024 / 1024)

echo "========================================================"
echo " BACKUP STREAMING PRO"
echo " VM: $NOME_VM ($VM_UUID)"
echo " Tamanho Estimado: ~${TAMANHO_GB} GB"
echo " Destino: FTP $FTP_IP"
echo "========================================================"

# Configura URL do FTP
if [[ $FTP_IP =~ ":" ]]; then
    FTP_URL="ftp://[${FTP_IP}]/${ARQUIVO_FINAL}"
    CURL_OPTS="-g --ftp-create-dirs" 
else
    FTP_URL="ftp://${FTP_IP}/${ARQUIVO_FINAL}"
    CURL_OPTS="--ftp-create-dirs"
fi

# Cria Snapshot
echo "[1/3] Criando snapshot..."
SNAP_UUID=$(xe vm-snapshot uuid="$VM_UUID" new-name-label="SNAPSHOT_BKP_${NOME_VM}")
xe template-param-set is-a-template=false ha-always-run=false uuid=$SNAP_UUID

echo "[2/3] Iniciando transferência..."

# URL de Exportação
XEN_EXPORT_URL="https://localhost/export?uuid=${SNAP_UUID}"

# --- LÓGICA INTELIGENTE DE VISUALIZAÇÃO ---

# Verifica se o 'pv' está instalado
if command -v pv &> /dev/null; then
    # TEM O PV: O Cenário Perfeito
    # curl (baixa) -> pv (mede e mostra barra) -> curl (sobe)
    
    echo "Modo: PV (Barra de Progresso Detalhada)"
    
    curl -s -k -u "${XEN_USER}:${XEN_PASS}" "${XEN_EXPORT_URL}" | \
    pv -s $TAMANHO_BYTES -N "Upload" -p -t -e -r -b | \
    curl $CURL_OPTS --user "$FTP_USER:$FTP_PASS" -T - "$FTP_URL"

else
    # NÃO TEM O PV: Modo Compatibilidade
    # Usa curl com --progress-bar (hash #) que é menos poluído que a tabela
    
    echo "Modo: Curl Nativo (Instale 'pv' para ver tempo restante estimado)"
    echo "Status: Enviando..."
    
    curl -k -u "${XEN_USER}:${XEN_PASS}" "${XEN_EXPORT_URL}" --no-progress-meter | \
    curl $CURL_OPTS --progress-bar --user "$FTP_USER:$FTP_PASS" -T - "$FTP_URL"
fi

STATUS_PIPE=$?

# Limpeza
echo -e "\n[3/3] Removendo snapshot..."
xe vm-uninstall uuid=$SNAP_UUID force=true > /dev/null

if [ $STATUS_PIPE -eq 0 ]; then
    echo "SUCESSO: Backup concluído."
else
    echo "FALHA: Erro durante a transferência."
    exit 1
fi
