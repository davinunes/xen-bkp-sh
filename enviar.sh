#!/bin/bash

if [ $# -ne 4 ]; then
    echo "Uso: $0 <endereço_ip> <nome_arquivo> <nome_usuario> <senha>"
    exit 1
fi

ip_address=$1
filename=$2
username=$3
password=$4

# Verificar se curl está instalado
if ! command -v curl &> /dev/null; then
    echo "Erro: curl não está instalado."
    exit 1
fi

# Verificar se arquivo existe
if [ ! -f "$filename" ]; then
    echo "Erro: Arquivo '$filename' não encontrado!"
    exit 1
fi

echo "Enviando $filename para $ip_address via FTP..."

# Se for IPv6, adicionar colchetes e usar -g
if [[ $ip_address =~ ":" ]]; then
    ftp_url="ftp://[$ip_address]/"
    curl_options="-g"
else
    ftp_url="ftp://$ip_address/"
    curl_options=""
fi

# Fazer upload com curl
curl -T "$filename" $curl_options --user "$username:$password" "$ftp_url"

if [ $? -eq 0 ]; then
    echo "Upload concluído com sucesso!"
else
    echo "Erro no upload!"
fi
