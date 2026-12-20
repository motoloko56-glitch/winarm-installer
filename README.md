# WinARM Installer v0.3.0 (próprio, multi-arquitetura, com acompanhamento)

Script criado do zero para instalar o **Windows 11 ARM64 ou x64** num
servidor Linux **UEFI** (ARM64 ou AMD/Intel x86_64), no espírito de um
comando só —
mas nosso: o TinyInstaller original é binário amd64 proprietário e aborta
em aarch64, então nada dele é copiado ou reutilizado. Usa somente a ISO
oficial da Microsoft e drivers Virtio ARM64 do projeto virtio-win.
Sem imagem pronta, sem ativação/crack: ative com a sua licença.

**O ganho da v0.3.0 é visibilidade, não garantia.** Nas tentativas de
2026-12-19 a instalação parou no `grub>` sem RDP e sem evidência de onde
travou. Agora cada fase emite status com timestamp — arquivo, serial,
beacon opcional e monitor externo — para decidir rápido (olhar a console,
resgatar ou restaurar) em vez de esperar no escuro. Isso **não** prova que
a instalação vai funcionar (ver "O que continua NÃO provado").

## Matriz de suporte (honesta)

| Plataforma | Estado |
|---|---|
| Oracle Ampere A1 ARM64 (UEFI, Virtio) | **Em teste** — duas tentativas reais pararam no `grub>`; correções aplicadas, cadeia completa ainda não provada |
| Oracle x86_64 UEFI (AMD/Intel, Virtio) | Suportado por desenho (detecção, ISO x64, `bootx64.efi`, drivers amd64), **não testado** |
| VPS UEFI genérica amd64/arm64 com disco/rede Virtio | Suportado por desenho, **não testado** |
| BIOS legacy (sem UEFI) | **Não suportado** — o script aborta cedo |
| OpenVZ/LXC (container, sem kernel próprio) | **Não suportado** |
| Secure Boot travado sem chave própria | **Não suportado** até desativar/cadastrar chave |
| Disco/rede sem driver Virtio no Windows | Provavelmente trava no WinPE; sem garantia |

A arquitetura é detectada automaticamente (`aarch64` → ISO ARM64 +
`bootaa64.efi` + drivers `w11/ARM64`; `x86_64` → ISO x64 + `bootx64.efi` +
drivers `w11/amd64`) e o `autounattend.xml` sai na arquitetura certa.
Arquitetura desconhecida ou ausência de UEFI abortam **antes** de qualquer
etapa destrutiva. "Todas as plataformas" não é promessa: é a matriz acima.

## Arquitetura do acompanhamento

| Camada | Onde grava | O que emite |
|---|---|---|
| Linux (`winarm.sh`) | `/root/oracle-winarm/status.json` + `status.log`, terminal | `[winarm-status] fase=... pct=...` em dependências, ISO, drivers, boot.wim, estágio, dry-run, aguardando confirmação, install disparado |
| Estágio de boot (`stage-init.sh`) | console serial + `winarm-status.txt` no root/ESP/partição instaladora | shrink, partições, cópia, boot entries **lidas de volta** (`BootOrder=...`), reboot p/ WinPE |
| WinPE (`winarm-launch.cmd` no boot.wim) | `winarm-status.txt` na partição instaladora | drvload ok/falhou por driver, rede (`ipconfig`), instalador localizado, setup iniciado, código de saída do setup |
| Windows instalado | `C:\winarm-status.txt` no primeiro logon | `fase=windows-pronto pct=100 detalhe=rdp-ativo` |
| Monitor externo (`winarm-monitor.py`) | seu PC | polling SSH 22 / RDP 3389 / URL de status a cada 30s, linha do tempo, checkpoints e alerta de silêncio |

**Link de acompanhamento sem hospedagem (padrão):** ao iniciar, o
instalador gera um tópico aleatório longo no relay público gratuito
**ntfy.sh** e imprime um link secreto antes de qualquer reboot, ex.:
`https://motoloko56-glitch.github.io/winarm-installer/#t=winarm-<aleatorio>`
(mais o direto `https://ntfy.sh/winarm-<aleatorio>`). Abra no navegador:
cada fase (Linux, WinPE se houver rede/`curl.exe`, primeiro logon do
Windows) publica só fase/%/horário nesse tópico e a página atualiza
sozinha — inclusive depois que o SSH cair, porque quem manda o sinal é
o instalador de dentro. Por que relay? Página estática sozinha não
recebe sinal e o servidor some no reboot; o relay é o "correio" entre
os dois, sem você hospedar nada. Limites honestos: quem tiver o link vê
o andamento e, sem assinatura, poderia publicar uma fase falsa no
tópico — o tópico longo e aleatório por instalação é a mitigação, trate
o link como senha e não compartilhe. O ntfy público guarda mensagens
por pouco tempo e é serviço de terceiros; para controle total, use o
receptor na sua hospedagem abaixo. Desligar: `--relay none`. Reutilizar
tópico: `--ntfy-topic winarm-...`. Link com seu domínio/Pages:
`--dashboard-url https://seu-usuario.github.io/winarm-installer/`.
O mesmo link fica salvo em `/root/oracle-winarm/acompanhar.txt` e o
monitor aceita `--ntfy-topic`.

**Beacon opcional (hospedagem própria):** com `--beacon-url URL --beacon-token TOKEN`, cada fase
(Linux, WinPE se houver `curl.exe`, primeiro logon) faz um GET
`URL?fase=...&pct=...&token=...`. Aponte para um endpoint seu que guarde o
último status (ex.: webhook que salva e serve o JSON) e passe a mesma URL
ao monitor com `--status-url`. Falha de beacon **nunca** trava a instalação.
O estágio de boot não tem rede, então lá o status vai só para a serial e
para os arquivos. **Senha nunca vai para status, log ou beacon** — só
fase, % e o token que você escolher (troque o token depois; ele fica em
`winarm-beacon.txt` na partição instaladora para o WinPE ler).

## Virar um comando (hospedando no seu GitHub)

Repositório: **https://github.com/motoloko56-glitch/winarm-installer**
(público, para o comando único e o dashboard funcionarem sem login).
No servidor, um comando só, igual ao exemplo que você mandou:

```bash
(wget https://raw.githubusercontent.com/motoloko56-glitch/winarm-installer/main/setup.sh -O setup.sh || curl -Lo setup.sh https://raw.githubusercontent.com/motoloko56-glitch/winarm-installer/main/setup.sh) && bash setup.sh --iso-url '<link temporário da ISO oficial da sua arquitetura>'
```

O `setup.sh` baixa o pacote do próprio repositório, extrai e chama o
`winarm.sh` repassando os argumentos. Ao iniciar, o instalador imprime o
link secreto de acompanhamento sem hospedagem (relay ntfy.sh).

## Uso direto (sem hospedar)

```bash
# na instância Oracle ARM64 Ubuntu, como root:
bash winarm.sh --iso-url '<link temporário da ISO Windows 11 ARM64 pt-BR>'
#   ou: bash winarm.sh --iso-file /caminho/Win11_Arm64.iso
#   acompanhamento externo opcional:
#   ... --beacon-url 'https://seu-endpoint/status' --beacon-token 'um-token-seu'
# ele reinicia em dry-run, verifica e volta ao Ubuntu; depois:
bash winarm.sh --install-only     # pede digitar INSTALAR (apaga o Linux)
```

No seu PC, durante todo o processo:

```bash
python3 winarm-monitor.py <IP-publico-da-instancia>
python3 winarm-monitor.py <IP> --status-url 'https://seu-endpoint/status' --token 'um-token-seu'
python3 winarm-monitor.py --demo   # simulação local, sem servidor
```

## Fases, checkpoints e limiar de parada

| Fase (status) | % | Evidência esperada |
|---|---|---|
| dependencias → drivers-ok | 5–40 | terminal/status.json no Linux |
| preparando → bootwim-ok | 45–75 | autounattend, ISO extraída, boot.wim verificado |
| estagio → dryrun-disparado | 82–90 | reboot; Ubuntu volta e `stage.log` tem `DRY-RUN OK` |
| aguardando-confirmacao | 92 | esperando você digitar `INSTALAR` |
| install-disparado | 95 | SSH cai em seguida (reboot) |
| stage-* (serial) | 91–96 | linhas `[winarm-status]` na console serial da OCI |
| winpe-* / setup-iniciado | 96–99 | beacon ou `winarm-status.txt` na partição instaladora |
| windows-pronto | 100 | RDP 3389 aberto + beacon de primeiro logon |

Checkpoints combinados (o monitor cobra): **5 min** reboot confirmado
(SSH fechou), **15 min** WinPE/Setup rodando (beacon), **40 min** RDP
respondendo. **Limiar:** 12 min sem evidência nova (configurável com
`--stall-minutes`) = parar de esperar e olhar a console serial da Oracle.
Silêncio não é progresso: porta fechada pode ser reboot, WinPE, Setup ou
travamento no `grub>` — só evidência positiva conta. Se cair no `grub>`,
use o cartão de resgate (bootar `bootmgfw.efi` se existir; senão o
instalador) e, no limiar combinado sem avanço, restaure o backup do boot
volume em vez de esperar horas.

## Visual de acompanhamento (dashboard + receptor)

- **Dashboard** (`docs/index.html`, sem dependências): linha do tempo das
  fases, %, tempo decorrido, último sinal e alerta de checkpoint estourado.
  Modo principal sem hospedagem: link `#t=winarm-<aleatorio>` assina o
  relay ntfy.sh (histórico + tempo real). Também funciona em demo
  (`?demo=1`) e apontando para o receptor
  (`?status=https://seu-dominio.com/winarm/status.php&token=SEU_TOKEN` —
  o token vai na URL que você monta, nunca embutido no código público).
- **Receptor** (`receiver/status.php`, cPanel/PHP comum, sem banco): suba
  `status.php`, `.htaccess` e um `config.php` copiado de
  `config.example.php` com o seu token para uma pasta da sua hospedagem
  (ex.: `public_html/winarm/`). Ele grava o último status em
  `status-data.json` (protegido pelo `.htaccess`) e responde o JSON para o
  dashboard e para o `winarm-monitor.py --status-url`.
- **GitHub Pages**: com o repo publicado, ative Pages na pasta `docs/` e o
  dashboard fica em `https://motoloko56-glitch.github.io/winarm-installer/`.

## Publicar no GitHub (passo a passo)

Nome sugerido do repositório: **`winarm-installer`**.

1. Crie o repositório vazio no GitHub (sem README, para não conflitar).
2. Nesta pasta: `git remote add origin https://github.com/motoloko56-glitch/winarm-installer.git`
   e `git push -u origin main` (o repositório local já vai inicializado).
3. Em Settings → Pages, publique a partir da branch `main`, pasta `/docs`.
4. Em Releases, crie a release `v0.3.0` e anexe o
   `oracle-windows-arm-installer.zip`; anote o SHA-256 dele.
5. Comando final de um clique no servidor:

```bash
(wget https://raw.githubusercontent.com/motoloko56-glitch/winarm-installer/main/setup.sh -O setup.sh || curl -Lo setup.sh https://raw.githubusercontent.com/motoloko56-glitch/winarm-installer/main/setup.sh) && WINARM_PACKAGE_URL='https://github.com/motoloko56-glitch/winarm-installer/archive/refs/heads/main.zip' WINARM_PACKAGE_SHA256='<sha256-do-zip>' bash setup.sh --iso-url '<link temporário da ISO oficial da sua arquitetura>' --beacon-url 'https://seu-dominio.com/winarm/status.php' --beacon-token 'SEU_TOKEN'
```

## Antes de instalar de verdade

- Backup/snapshot do boot volume Linux **concluído e Disponível**, com o
  passo de restauração claro, antes do `--install-only`.
- Guarde as credenciais de `/root/oracle-winarm/credenciais-windows.txt`
  fora do servidor antes de apagar o Linux.
- Libere **3389/TCP** na Security List/NSG da Oracle somente para o seu IP.
- A Oracle não suporta oficialmente Windows na forma A1; é instalação não
  oficial, por sua conta e risco. Programas x86/x64 rodam por emulação;
  drivers de kernel x64 não funcionam.

## O que continua NÃO provado

- A cadeia de boot completa (firmware → estágio → WinPE → reboots do Setup
  → Windows → RDP) só se prova num **clone descartável** da mesma forma ou
  na tentativa real. O dry-run prova só o estágio de verificação voltando
  ao Ubuntu; **não prova** que o WinPE boota, enxerga o disco, evita
  prompts ou sobe o RDP.
- Duas tentativas reais (2026-12-19) pararam no `grub>` sem RDP. As
  correções v0.2.1 (drivers dentro do boot.wim, chave genérica do Pro)
  tratam causas prováveis lidas no código, ainda sem prova de ponta a ponta.
- Beacon no WinPE depende de `curl.exe` existir na imagem; sem ele, o
  status do WinPE fica só no arquivo da partição instaladora.
- Não dispare nova instalação destrutiva sem backup confirmado, monitor
  rodando e checkpoint/limiar combinados.

## Correções herdadas (v0.2 / v0.2.1)

- Shrink do root com tamanho dinâmico (mínimo + 6G); partições 2/3/4/15
  verificadas antes do reboot; arquivos de boot também no ESP (fallback
  `BOOTAA64.EFI` + `Microsoft/Boot`); BootOrder permanente além do BootNext
  (firmware Oracle ignora BootNext).
- **Drivers Virtio dentro do boot.wim**: o WinPE ARM64 não tem driver inbox
  para o disco Virtio SCSI, e os drivers na partição instaladora ficam no
  disco que ele não enxerga. Os .inf ARM64 vão dentro do boot.wim e o
  lançador roda `drvload` antes do Setup. Sem `vioscsi.inf`/`netkvm.inf` o
  script aborta antes de qualquer etapa destrutiva.
- **DriverPaths no autounattend** stageia o vioscsi boot-critical na imagem
  instalada (evita INACCESSIBLE_BOOT_DEVICE).
- **Chave genérica de instalação do Pro + WillShowUI=Never**: só seleciona
  a edição sem prompt, não ativa. Dependências completas no apt; a ISO não
  é apagada após a extração (reuso em nova tentativa).
