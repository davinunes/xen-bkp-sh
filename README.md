# xen-bkp-sh

bkpall.sh: Chama várias vezes o arquivo bkp-vm.sh

bkp-vm.sh: recebe como parâmetro um uid e uma string e executa backup de uma vm no xenserver

xen-bkp-menu.sh: menu interativo (ou modo batch) para escolher VMs do XCP-ng e
fazer backup com o exporta-vm-stream-silent.sh, usando a XenAPI via
`xe` + stream HTTP para o FTP.

telegram.sh: é utilizado pelos outros scripts para enviar mensagens via telegram

mnt.sh: deleta arquivos de backup muito antigos

log.sh: é utilizado pelo mnt.sh para escrever log

# exemplo de agendamentos no cron:

```bash
57 22 * * 1-5 bash /root/bkp.sh sped2018_64bits e9d8c9a5-a745-f5a3-93b2-8534daefc19d
57 23 * * 5 bash /root/bkp2.sh sped2018_64bits2 e9d8c9a5-a745-f5a3-93b2-8534daefc19d
15 19 * * 1-5 bash /root/bkp.sh zimbra 0747178c-6cb8-8853-ad62-70b619b671e5
15 20 * * 5 bash /root/bkp2.sh zimbra2 0747178c-6cb8-8853-ad62-70b619b671e5
05 21 * * 1-5 bash /root/bkp.sh SisBol 8d248ea9-1337-9ad3-131d-f35f748d92b4
05 22 * * 5 bash /root/bkp2.sh SisBol2 8d248ea9-1337-9ad3-131d-f35f748d92b4
01 05 * * 1-5 bash /root/bkp.sh Simatex deec9dfb-740c-3bab-d03b-b9feaf066264
01 06 * * 5 bash /root/bkp2.sh Simatex2 deec9dfb-740c-3bab-d03b-b9feaf066264
57 04 * * 2 bash /root/bkp.sh Siscop2 61cb1016-409a-dc45-83d9-ea7087c8e440
57 03 * * 1-5 bash /root/bkp.sh SisGep 05981513-3dc5-4b06-9ec7-07859e410152
57 02 * * 1-5 bash /root/bkp2.sh SisGep2 05981513-3dc5-4b06-9ec7-07859e410152
```

# xen-bkp-menu.sh

Roda no dom0 do XCP-ng como root. Lê as VMs via `xe vm-list`, filtra
templates, dom0 e snapshots, e chama o `exporta-vm-stream-silent.sh` para cada
VM escolhida.

O fluxo padrão é em **duas fases**:

1. o backup só exporta o XVA para o staging (`XEN_TMP_DIR`, ex.:
   `/mnt/xva-staging`) e grava um `.xva.meta` marcando o arquivo como pronto;
2. o `envia-staging.sh` (ou a opção `u` do menu / `--upload-staging`) envia
   sob demanda ao FTP, com retry, retomada e conferência de tamanho.

Isso evita misturar a escrita do export com o upload e permite revisar/escolher
o que enviar. Para voltar ao envio imediato, use `XEN_UPLOAD_AFTER_EXPORT=1`.

## Configuração

Copie o exemplo e ajuste:

```bash
cp xen-bkp.conf.example /root/xen-bkp.conf
chmod 600 /root/xen-bkp.conf
```

Também é possível passar as variáveis por ambiente:

```bash
FTP_IP='2804:6368:c0:810::200' FTP_PORT='21021' FTP_DIR='XCP-NG' \
FTP_USER='usuario' FTP_PASS='senha' XEN_PASS='senha_root' \
bash xen-bkp-menu.sh
```

`FTP_DIR` é a subpasta no FTP (vazio = raiz do usuário). Exemplo:
`FTP_DIR='XCP-NG'` grava em `/XCP-NG/` e cria a pasta no primeiro upload.

`XEN_EXPORT_SCHEME` escolhe o transporte até o XAPI local: `http` (padrão,
porta 80, sem TLS) ou `https` (porta 443, via stunnel). O `http` evita o
custo de TLS nos curls do dom0. Para voltar ao TLS: `XEN_EXPORT_SCHEME='https'`.

`XEN_EXPORT_MODE` escolhe como a VM é exportada:

- `curl`: `curl` fala com o XAPI e o stream vai direto ao FTP.
- `xe`: usa `xe vm-export ... filename=` (stdout) no lugar do `curl` do export.
- `xe-file`: `xe vm-export` grava um `.xva` local em `XEN_TMP_DIR`. É o modo
  usado pelo fluxo de staging (`XEN_UPLOAD_AFTER_EXPORT=0`).

`XEN_UPLOAD_AFTER_EXPORT`:

- `0` (padrão no menu e no conf de exemplo): exporta só para o staging e grava
  `<arquivo>.xva.meta`. O upload fica para o `envia-staging.sh`.
- `1`: exporta e envia no mesmo processo (fluxo antigo, com retry).
- Chamando o script direto sem a variável, o padrão é `1` (compatibilidade);
  para exportar só para o staging use `XEN_UPLOAD_AFTER_EXPORT=0`.

No `envia-staging.sh`, se `XEN_REPO_DIR` estiver definido (ex.:
`/mnt/xva-repo`), o `.xva` é movido para lá depois do upload confirmado; senão
é apagado do staging.

## Envio sob demanda (envia-staging.sh)

```bash
bash envia-staging.sh --list                 # o que está pronto no staging
bash envia-staging.sh --all --yes            # envia todos
bash envia-staging.sh --file NOME.xva --yes  # envia um arquivo
bash envia-staging.sh --config /root/xen-bkp.conf --all --yes
bash envia-staging.sh --dir /mnt/xva-staging --all
bash envia-staging.sh --file XVA_antigo.xva --allow-unmarked --yes
```

- `--dir`/`STAGING_DIR`/`XEN_TMP_DIR` escolhem a pasta (padrão
  `/mnt/xva-staging`).
- Um XVA só é enviado se tiver o `.meta` correspondente (é o que marca o
  arquivo como pronto). XVA sem `.meta` é ignorado; para enviar um arquivo
  legado use `--allow-unmarked`, que só aceita arquivos mais antigos que
  `STAGING_MIN_AGE` (padrão 300 s) para não pegar export em andamento.
- O envio usa `<arquivo>.part`, retoma com `curl -C -` quando possível e só
  renomeia para `.xva` depois de conferir o tamanho.
- Antes de ler o XVA, faz `sync` do arquivo (`STAGING_SYNC=1`, padrão; desligue
  com `--no-sync`). Isso evita que a leitura dispute com o writeback do disco.
- Se o arquivo final já existir no destino com o tamanho correto, nada é
  reenviado; o arquivo local é apenas movido/apagado.
- `XEN_REPO_DIR` move o arquivo após o envio; caso contrário ele é removido do
  staging.
- Há lock em `.envia-staging.lock` para evitar dois envios simultâneos.

Confiabilidade de rede no `exporta-vm-stream-silent.sh` e no `envia-staging.sh`:

- Antes de criar o snapshot (quando `XEN_UPLOAD_AFTER_EXPORT=1`) e antes de
  cada upload do `envia-staging.sh`, faz um teste real de FTP (login +
  listagem, não só ping). No export com upload imediato espera o FTP voltar por
  até `FTP_CONNECT_WAIT` (padrão 600; `0` = infinito). Se falhar, sai sem
  criar snapshot.
- No modo `xe-file`, o snapshot é removido logo após o export local, e o
  upload é repetido com backoff (`FTP_RETRY_DELAY`/`FTP_RETRY_MAX_DELAY`)
  até `UPLOAD_RETRY_WAIT` segundos (padrão `0` = infinito), retomando o
  `.part` remoto com `curl -C -` quando o servidor suporta REST. Se o
  servidor não suportar retomada, reinicia o envio do zero.
- Em falha, o `.xva` local é mantido (`KEEP_LOCAL_ON_FAILURE=1`, padrão) e o
  `.part` remoto também (`CLEAN_REMOTE_PART_ON_FAILURE=0`, padrão) para
  permitir retomar. Ajuste esses valores se quiser limpar automaticamente.
- `curl rc=3/9/67` (URL inválida ou falha de login/permissão) é tratado como
  erro permanente e não fica em loop.

```bash
XEN_EXPORT_MODE='xe' bash exporta-vm-stream-silent.sh ...
```

No modo `xe`/`xe-file` a senha `XEN_PASS` não é usada: o `xe` usa a sessão
local do dom0.

No modo interativo, o que faltar é perguntado na hora (senhas sem eco).

## Uso

```bash
bash xen-bkp-menu.sh                 # menu interativo
bash xen-bkp-menu.sh --list          # só lista as VMs elegíveis
bash xen-bkp-menu.sh --sr-list       # espaço dos SRs
bash xen-bkp-menu.sh --disk-report   # tamanho dos discos por VM
bash xen-bkp-menu.sh --disk-report --budget 900   # o que cabe em 900 GiB
bash xen-bkp-menu.sh --cleanup-snapshots

# Batch (cron)
bash xen-bkp-menu.sh --config /root/xen-bkp.conf --backup-all --yes
bash xen-bkp-menu.sh --config /root/xen-bkp.conf --plan /root/plano.txt --yes
bash xen-bkp-menu.sh --config /root/xen-bkp.conf --upload-staging --yes

# Simulação sem enviar nada
bash xen-bkp-menu.sh --config /root/xen-bkp.conf --backup-all --yes --dry-run
```

No menu, os comandos são:

- `1 3-5` seleciona (substitui a seleção), `+2` adiciona, `-2` remove
- `a` todas as visíveis, `n` limpa, `l` lista as selecionadas
- `/texto` filtra por nome, `/` limpa o filtro
- `u` lista e envia os XVA pendentes do staging
- `r` executa o backup (só exporta para o staging), `q` sai

## Plano de backup

Arquivo texto, uma VM por linha:

```
# nome_do_arquivo|uuid
web01|aaaaaaaa-1111-2222-3333-444444444444
bbbbbbbb-1111-2222-3333-444444444444
```

- `nome|uuid`: usa `nome` como base do arquivo `.xva`.
- Apenas `uuid`: o nome é buscado com `xe vm-param-get`.
- Linhas em branco e começadas por `#` são ignoradas.

## Observações

- Os backups são sequenciais, como no `bkpall.sh`.
- Antes de confirmar, o resumo mostra o tamanho **virtual** e **alocado** dos
  discos de cada VM e o total; o "XVA previsto" usa a soma dos blocos alocados
  (pode variar conforme snapshots e overhead do formato).
- `--disk-report --budget GIB` lista todas as VMs com `sim`/`NAO` para o
  espaço de staging. Cada export precisa caber (o maior XVA), mas no fluxo novo
  os XVA ficam no staging até o envio, então acompanhe o espaço livre com
  `df -h` e envie/apague os pendentes.
- `FTP_DIR` também funciona ao chamar o `exporta-vm-stream-silent.sh` direto:
  `FTP_DIR='XCP-NG' bash exporta-vm-stream-silent.sh ...`
- `--stop-on-error` para no primeiro erro; sem ele, o batch continua e retorna
  código diferente de zero se alguma VM falhar.
- Sem `--yes`, o modo batch pede confirmação; em cron use `--yes` (sem stdin,
  a confirmação é negada).
- Os logs ficam em `LOG_DIR` (padrão `/var/log/xen-backup`), um por VM e um
  por execução do `envia-staging.sh`.
- `--cleanup-snapshots` remove snapshots com prefixo `SNAPSHOT_BKP_`, útil
  quando `KEEP_SNAPSHOT_ON_FAILURE=1` deixou snapshots para retry.
