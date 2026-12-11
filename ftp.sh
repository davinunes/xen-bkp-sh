#!/bin/bash

# Verifica se todos os parâmetros foram fornecidos
if [ $# -ne 4 ]; then
    echo "Uso: $0 <endereço_ip> <nome_arquivo> <nome_usuario> <senha>"
    exit 1
fi

ip_address=$1
filename=$2
username=$3
password=$4

# Detecta se o IP é IPv6 ou IPv4
if [[ $ip_address =~ ":" ]]; then
    ftp_option="-6"  # IPv6
else
    ftp_option=""    # IPv4
fi

# Comando para fazer o upload via FTP
ftp_command="put $filename"

# Executa o comando FTP
ftp $ftp_option -n $ip_address <<EOF
quote USER $username
quote PASS $password
$ftp_command
quit
EOF
