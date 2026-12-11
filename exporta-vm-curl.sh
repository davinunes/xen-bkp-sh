#!/bin/bash -x
#
# Função: Faz Backup da vm com UUID especificado no repositório listado tb com uuid
# Autor: Davi Nunes (davi.nunes@gmail.com) / Data: 25-07-2017
# Versão: 3.2
# Requerimentos: Este script precisa ser executado no prompt de algum Servidor XEN
# Observações: Faz Backup de Apenas uma VM.

######################
#       CONFIGURAÇÕES    #
######################
set -x

NOME_VM=$1              # NOME DO BACKUP DA VM
vm_uuid=$2              # UUID DA VM A REALIZAR BACKUP
FTP_IP=$3               # IP do servidor FTP (IPv6 ou IPv4)
FTP_USER=$4             # Usuário FTP
FTP_PASS=$5             # Senha FTP
ABORTAR=0               # DECIDIR SE ABORTA OU NÃO

### Marcação de tempo do Script
datainicial=`date +%s`
dataarquivo=$(date +%d-%m-%Y_%H-%M-%S)
###

# Verifica se existe a pasta temporária
if [ ! -d "/tmp/bkp" ]; then
        mkdir /tmp/bkp
fi

# Verifica se o script enviar.sh existe
if [ ! -f "./enviar.sh" ]; then
        echo "Erro: Script enviar.sh não encontrado!"
        exit 1
fi

# Verifica se todos os parâmetros foram fornecidos
if [ $# -ne 5 ]; then
        echo "Uso: $0 <nome_vm> <vm_uuid> <ftp_ip> <ftp_user> <ftp_pass>"
        echo "Exemplo: $0 MinhaVM uuid-1234 2804:22a0:6607:e801:4864:5e37:4719:9eeb ixc ixc"
        exit 1
fi

# FUNÇÃO PARA VERIFICAR ESPAÇO EM DISCO
verificar_espaco() {
    local vm_uuid=$1
    local disco_tmp="/tmp/bkp"
    
    # Estima tamanho do backup (tamanho atual da VM + 10% de overhead)
    local tamanho_vm=$(xe vm-param-get uuid=$vm_uuid param-name=virtual-size)
    local tamanho_estimado=$((tamanho_vm * 110 / 100))  # +10%
    
    # Verifica espaço livre em /tmp
    local espaco_livre=$(df "$disco_tmp" | awk 'NR==2 {print $4 * 1024}')  # em bytes
    
    # Verifica se há espaço suficiente
    if [ $espaco_livre -lt $tamanho_estimado ]; then
        echo "ERRO: Espaço insuficiente em $disco_tmp"
        echo "Espaço livre: $(($espaco_livre / 1024 / 1024 / 1024))GB"
        echo "Espaço necessário: $(($tamanho_estimado / 1024 / 1024 / 1024))GB"
        return 1
    fi
    
    echo "Espaço disponível: OK ($(($espaco_livre / 1024 / 1024 / 1024))GB livre)"
    return 0
}

# Verifica espaço em disco antes de continuar
echo "Verificando espaço em disco..."
if ! verificar_espaco "$vm_uuid"; then
    echo "Abortando backup por falta de espaço."
    exit 1
fi

# TIRA SNAPSHOT DA VM E ARMAZENA O NOVO UUID NA VARIÁVEL
echo "Criando snapshot da VM..."
SNAP_ID=$(xe vm-snapshot uuid="$vm_uuid" new-name-label=$NOME_VM)
xe template-param-set is-a-template=false ha-always-run=false uuid=$SNAP_ID

# Cria diretório temporário para o backup
if [ ! -d "/tmp/bkp/${NOME_VM}" ]; then
        mkdir /tmp/bkp/${NOME_VM}
fi

# Nome do arquivo de backup
BACKUP_FILE="${NOME_VM}_${dataarquivo}.xva"
BACKUP_PATH="/tmp/bkp/${NOME_VM}/${BACKUP_FILE}"

# Exporta a VM
echo "Exportando VM para $BACKUP_PATH..."
xe vm-export vm=$SNAP_ID filename="$BACKUP_PATH"

# Verifica se o arquivo foi criado e tem tamanho adequado
if [ ! -f "$BACKUP_PATH" ] || [ ! -s "$BACKUP_PATH" ]; then
    echo "ERRO: Falha na exportação da VM. Arquivo não criado ou vazio."
    xe vm-uninstall uuid=$SNAP_ID force=true
    exit 1
fi

# Mostra tamanho do arquivo gerado
tamanho_arquivo=$(stat -c%s "$BACKUP_PATH")
echo "Backup gerado: $(($tamanho_arquivo / 1024 / 1024 / 1024))GB"

# Envia via FTP usando o script enviar.sh
echo "Enviando backup via FTP..."
./enviar.sh "$FTP_IP" "$BACKUP_PATH" "$FTP_USER" "$FTP_PASS"

# Remove o snapshot
xe vm-uninstall uuid=$SNAP_ID force=true

# Limpa o arquivo temporário se o upload foi bem-sucedido
if [ $? -eq 0 ]; then
        echo "Removendo arquivo temporário..."
        rm -f "$BACKUP_PATH"
        # Remove diretório se estiver vazio
        rmdir "/tmp/bkp/${NOME_VM}" 2>/dev/null
else
        echo "Atenção: Backup local mantido em $BACKUP_PATH devido a falha no upload"
fi

datafinal=`date +%s`
soma=`expr $datafinal - $datainicial`
resultado=`expr 10800 + $soma`
tempo=`date -d @$resultado +%H:%M:%S`
echo -e "\nBackup concluído. Tempo gasto: $tempo"
