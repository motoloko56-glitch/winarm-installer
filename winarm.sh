#!/usr/bin/env bash
# winarm.sh - instalador Windows 11 ARM64 em um comando (estilo TinyInstaller,
# mas nosso, para ARM64/Oracle Ampere A1). Usa ISO oficial da Microsoft e
# drivers Virtio ARM64 do projeto virtio-win. Sem imagem de terceiros,
# sem ativacao: ative com sua licenca depois.
#
# Uso (como root, na instancia Oracle ARM64 Ubuntu):
#   bash winarm.sh --iso-url '<link temporario da ISO oficial ARM64 pt-BR>'
#   bash winarm.sh --iso-file /caminho/Win11_Arm64.iso
# Opcoes: --user Caio  --password 'SenhaForte#123'  --yes (pula confirmacao)
#         --relay ntfy|none (padrao ntfy: acompanhamento SEM hospedagem;
#         gera link secreto e imprime antes de qualquer reboot)
#         --ntfy-topic TOPICO  --dashboard-url URL
#         --beacon-url URL --beacon-token TOKEN  (alternativa: receptor
#         proprio, ex. status.php na sua hospedagem; nunca manda senha)
#
# Acompanhamento: cada fase grava /root/oracle-winarm/status.json
# + status.log com timestamp/fase/%, imprime [winarm-status] no terminal
# e publica fase/pct/horario no relay ntfy.sh (topico aleatorio longo
# por instalacao). Abra o link impresso no navegador e acompanhe mesmo
# depois que o SSH cair. Quem tiver o link ve o andamento: trate como
# senha. Payload nunca leva senha, IP privado nem credenciais.
#
# O que ele faz: instala dependencias, baixa drivers, extrai a ISO,
# gera autounattend.xml (RDP + IP fixo detectado), monta o estagio de
# boot, roda um dry-run e, com confirmacao, reparticiona e boota o
# instalador do Windows. APAGA O LINUX na etapa final: faca backup antes.
set -Eeuo pipefail
VERSION="0.3.0"
DIR="$(cd "$(dirname "$0")" && pwd)"
WORK=/root/oracle-winarm
ISO_URL="" ISO_FILE="" WIN_USER="Caio" WIN_PASS="" ASSUME_YES=0 INSTALL_ONLY=0
BEACON_URL="${WINARM_BEACON_URL:-}" BEACON_TOKEN="${WINARM_BEACON_TOKEN:-}"
RELAY="${WINARM_RELAY:-ntfy}" NTFY_TOPIC="${WINARM_NTFY_TOPIC:-}"
DASHBOARD_URL="${WINARM_DASHBOARD_URL:-https://motoloko56-glitch.github.io/winarm-installer/}"
while [ $# -gt 0 ]; do
  case "$1" in
    --iso-url) ISO_URL="$2"; shift 2 ;;
    --iso-file) ISO_FILE="$2"; shift 2 ;;
    --user) WIN_USER="$2"; shift 2 ;;
    --password) WIN_PASS="$2"; shift 2 ;;
    --beacon-url) BEACON_URL="$2"; shift 2 ;;
    --beacon-token) BEACON_TOKEN="$2"; shift 2 ;;
    --relay) RELAY="$2"; shift 2 ;;
    --ntfy-topic) NTFY_TOPIC="$2"; shift 2 ;;
    --dashboard-url) DASHBOARD_URL="$2"; shift 2 ;;
    --yes) ASSUME_YES=1; shift ;;
    --install-only) INSTALL_ONLY=1; shift ;;
    *) echo "Opcao desconhecida: $1" >&2; exit 2 ;;
  esac
done
# --- deteccao de arquitetura (honesta: aborta cedo onde nao suporta) ---
# WINARM_ARCH_OVERRIDE + WINARM_DETECT_ONLY=1 servem so para teste local.
ARCH_RAW="${WINARM_ARCH_OVERRIDE:-$(uname -m)}"
case "$ARCH_RAW" in
  aarch64|arm64)
    ARCH=arm64; PROC_ARCH=arm64; VIRTIO_ARCH=ARM64
    BOOT_EFI=bootaa64.efi; BOOT_FALLBACK=BOOTAA64.EFI
    ISO_HINT="Windows 11 ARM64 (microsoft.com/software-download/windows11arm64)" ;;
  x86_64|amd64)
    ARCH=amd64; PROC_ARCH=amd64; VIRTIO_ARCH=amd64
    BOOT_EFI=bootx64.efi; BOOT_FALLBACK=BOOTX64.EFI
    ISO_HINT="Windows 11 x64 (microsoft.com/software-download/windows11)" ;;
  *)
    echo "ERRO: arquitetura '$ARCH_RAW' nao suportada. Suportado: aarch64 (ARM64) e x86_64 (AMD/Intel), sempre com UEFI." >&2
    echo "Nao suportado: BIOS legacy, OpenVZ/LXC, Secure Boot travado sem chave propria." >&2
    exit 1 ;;
esac
if [ "${WINARM_DETECT_ONLY:-0}" = 1 ]; then
  echo "arch=$ARCH proc=$PROC_ARCH virtio=$VIRTIO_ARCH boot_efi=$BOOT_EFI fallback=$BOOT_FALLBACK iso=\"$ISO_HINT\""
  exit 0
fi
[ "$(id -u)" = 0 ] || { echo "Rode como root." >&2; exit 1; }
[ -d /sys/firmware/efi ] || { echo "ERRO: UEFI nao detectado. BIOS legacy nao e suportado; abortando antes de qualquer etapa destrutiva." >&2; exit 1; }
if [ -d /sys/firmware/efi/efivars ] && command -v mokutil >/dev/null 2>&1; then
  mokutil --sb-state 2>/dev/null | grep -qi enabled && echo "AVISO: Secure Boot ativo; se o firmware recusar o boot do instalador, desative ou cadastre sua chave." >&2 || true
fi
mkdir -p "$WORK"

# --- relay sem hospedagem (ntfy.sh): link secreto por instalacao ---
# Pagina estatica sozinha nao recebe sinal e o servidor some no reboot;
# o relay e o "correio" publico gratuito entre o instalador e o seu
# navegador. Topico aleatorio longo = chave do link. Reutiliza o mesmo
# topico entre a preparacao e o --install-only para o link nao mudar.
if [ "$RELAY" = ntfy ]; then
  if [ -z "$NTFY_TOPIC" ] && [ -f "$WORK/ntfy-topic.txt" ]; then
    NTFY_TOPIC="$(cat "$WORK/ntfy-topic.txt")"
  fi
  if [ -z "$NTFY_TOPIC" ]; then
    NTFY_TOPIC="winarm-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  fi
  case "$NTFY_TOPIC" in *[!A-Za-z0-9_-]*|"")
    echo "ERRO: --ntfy-topic invalido (use letras, numeros, - e _)." >&2; exit 2 ;;
  esac
  ( umask 077; printf '%s\n' "$NTFY_TOPIC" > "$WORK/ntfy-topic.txt" )
  ACOMPANHAR_LINK="${DASHBOARD_URL}#t=${NTFY_TOPIC}"
  ( umask 077; printf '%s\nhttps://ntfy.sh/%s\n' "$ACOMPANHAR_LINK" "$NTFY_TOPIC" > "$WORK/acompanhar.txt" )
  echo "=============================================================="
  echo " ACOMPANHE A INSTALACAO NO NAVEGADOR (sem hospedagem):"
  echo "   $ACOMPANHAR_LINK"
  echo " Direto no relay: https://ntfy.sh/$NTFY_TOPIC"
  echo " Guarde esse link: ele continua funcionando depois que o SSH"
  echo " cair. Quem tiver o link ve o andamento, trate como senha."
  echo "=============================================================="
elif [ "$RELAY" != none ]; then
  echo "ERRO: --relay aceita ntfy ou none." >&2; exit 2
fi

# --- status/beacon: evidencia positiva de cada fase, sem segredos ---
# status FASE PCT DETALHE. Detalhe e texto livre SEM senha/token; o beacon
# externo recebe so fase/pct/token. Falha de beacon nunca trava a instalacao.
status() {
  local fase="$1" pct="$2" detalhe="${3:-}" ts safe
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  safe="$(printf '%s' "$detalhe" | tr -d '"\\' | tr '\n' ' ')"
  printf '[winarm-status] ts=%s fase=%s pct=%s detalhe=%s\n' "$ts" "$fase" "$pct" "$safe" \
    | tee -a "$WORK/status.log"
  printf '{"versao":"%s","ts":"%s","fase":"%s","pct":%s,"detalhe":"%s"}\n' \
    "$VERSION" "$ts" "$fase" "$pct" "$safe" > "$WORK/status.json.tmp"
  mv "$WORK/status.json.tmp" "$WORK/status.json"
  if [ -n "$BEACON_URL" ] && command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 5 -o /dev/null \
      "${BEACON_URL}?fase=${fase}&pct=${pct}&token=${BEACON_TOKEN}" 2>/dev/null || true
  fi
  if [ "$RELAY" = ntfy ] && [ -n "$NTFY_TOPIC" ] && command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 5 -o /dev/null \
      -H "Title: WinARM ${fase} ${pct}%" \
      -d "{\"fase\":\"${fase}\",\"pct\":${pct},\"ts\":\"${ts}\"}" \
      "https://ntfy.sh/${NTFY_TOPIC}" 2>/dev/null || true
  fi
}
# persiste beacon+relay p/ WinPE e primeiro logon (linha1 URL, linha2
# token, linha3 topico ntfy; nunca senha)
if [ -n "$BEACON_URL" ] || [ "$RELAY" = ntfy ]; then
  ( umask 077; printf '%s\n%s\n%s\n' "$BEACON_URL" "$BEACON_TOKEN" "$NTFY_TOPIC" > "$WORK/beacon.txt" )
fi
status inicio 2 "winarm.sh v$VERSION arch=$ARCH"

if [ "$INSTALL_ONLY" = 1 ]; then
  grep -q "DRY-RUN OK" "$WORK/stage.log" 2>/dev/null || {
    echo "Dry-run ainda nao passou (sem DRY-RUN OK em $WORK/stage.log). Rode sem --install-only primeiro." >&2
    exit 1
  }
  status aguardando-confirmacao 92 "dry-run OK; esperando digitacao INSTALAR"
  echo "ATENCAO: a proxima etapa APAGA O LINUX e instala o Windows."
  echo "Confirme que o backup do boot volume existe e que voce guardou"
  echo "as credenciais de $WORK/credenciais-windows.txt"
  if [ "$ASSUME_YES" != 1 ]; then
    read -r -p "Digite INSTALAR para continuar: " CONFIRM
    [ "$CONFIRM" = INSTALAR ] || { echo "Cancelado."; exit 1; }
  fi
  status install-disparado 95 "confirmado; reboot para o estagio de instalacao"
  touch "$WORK/INSTALL-CONFIRMED"
  grub-reboot winarm-install
  grub-editenv list
  echo "Reiniciando para o instalador do Windows..."
  sleep 3
  reboot
  exit 0
fi

echo "== Dependencias =="
status dependencias 5 "apt-get update/install"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq libarchive-tools p7zip-full wimtools efibootmgr pciutils busybox-static curl ca-certificates gdisk ntfs-3g e2fsprogs cpio gzip dosfstools >/dev/null
echo OK

status dependencias-ok 10 "dependencias instaladas"
echo "== Rede (IP fixo para o Windows) =="
PRIV_IP="$(ip -4 -o addr show scope global | awk '{print $4}' | head -1)"
GATEWAY="$(ip route show default | awk '{print $3}' | head -1)"
echo "IP privado: $PRIV_IP  gateway: $GATEWAY"
status rede 12 "ip privado e gateway detectados"

echo "== ISO oficial Windows 11 ($ARCH) =="
status iso 15 "baixando/verificando ISO oficial"
if [ -n "$ISO_URL" ]; then
  curl -L --fail -o "$WORK/Win11_Arm64.iso" "$ISO_URL"
  ISO_FILE="$WORK/Win11_Arm64.iso"
fi
[ -n "$ISO_FILE" ] && [ -f "$ISO_FILE" ] || {
  echo "Informe --iso-url (link temporario da ISO oficial $ISO_HINT) ou --iso-file." >&2
  exit 1
}

status drivers 30 "ISO ok; baixando drivers Virtio $VIRTIO_ARCH"
echo "== Drivers Virtio $VIRTIO_ARCH =="
if [ ! -d "$WORK/drivers/vioscsi" ]; then
  curl -L --fail -o "$WORK/virtio-win.iso" \
    https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso
  mkdir -p "$WORK/drivers"
  for d in vioscsi NetKVM viostor viogpudo Balloon; do
    7z x -y -o"$WORK/drivers" "$WORK/virtio-win.iso" "$d/w11/$VIRTIO_ARCH/*" >/dev/null
  done
  find "$WORK/drivers" -name '*.pdb' -delete
fi
ls "$WORK/drivers"
status drivers-ok 40 "drivers Virtio presentes"

echo "== Preparando instalador (autounattend + staging) =="
status preparando 45 "autounattend + staging"
PREP=(prepare --arch "$ARCH" --iso-file "$ISO_FILE" --user "$WIN_USER" --drivers-dir "$WORK/drivers"
      --static-ip "$PRIV_IP" --gateway "$GATEWAY")
[ -n "$WIN_PASS" ] && PREP+=(--password "$WIN_PASS")
[ -n "$BEACON_URL" ] && PREP+=(--beacon-url "$BEACON_URL" --beacon-token "$BEACON_TOKEN")
[ "$RELAY" = ntfy ] && [ -n "$NTFY_TOPIC" ] && PREP+=(--ntfy-topic "$NTFY_TOPIC")
"$DIR/oracle-winarm.sh" "${PREP[@]}"

echo "== Extraindo ISO =="
status extraindo-iso 55 "extraindo ISO para iso-extract"
rm -rf "$WORK/iso-extract"
7z x -y -o"$WORK/iso-extract" "$ISO_FILE" >/dev/null
cp "$WORK/staging/autounattend.xml" "$WORK/iso-extract/autounattend.xml"
cp -a "$WORK/staging/\$WinPEDriver\$" "$WORK/iso-extract/"
[ -f "$WORK/beacon.txt" ] && cp "$WORK/beacon.txt" "$WORK/iso-extract/winarm-beacon.txt" || true
# Particao instaladora sera FAT32 (padrao de midia USB que o BCD da ISO
# aceita; NTFS + ESP separado deu 0xc00000bb em 2026-12-20). install.wim
# >4GiB precisa ser dividido em .swm.
if [ -f "$WORK/iso-extract/sources/install.wim" ]; then
  _wimsz=$(stat -c%s "$WORK/iso-extract/sources/install.wim")
  if [ "$_wimsz" -gt 4000000000 ]; then
    status split-wim 60 "dividindo install.wim para FAT32"
    wimlib-imagex split "$WORK/iso-extract/sources/install.wim" \
      "$WORK/iso-extract/sources/install.swm" 3800
    rm -f "$WORK/iso-extract/sources/install.wim"
    ls -lh "$WORK/iso-extract/sources/"install*.swm
  fi
fi
du -sh "$WORK/iso-extract"
status iso-extraida 62 "iso-extract pronta"

echo "== Injetando drivers Virtio no boot.wim (critico) =="
status bootwim 65 "injetando drivers Virtio no boot.wim"
# O WinPE ARM64 nao tem driver inbox para o disco Virtio SCSI da Oracle.
# Os drivers na particao instaladora sao inalcancaveis para ele (estao no
# disco que ele nao enxerga): foi isso que travou a 1a tentativa no WinPE
# sem RDP. Entao os .inf vao DENTRO do boot.wim e um lancador roda
# drvload antes do Setup. O autounattend (DriverPaths) stageia o vioscsi
# na imagem instalada para o Windows bootar do disco Virtio.
BOOT_WIM="$WORK/iso-extract/sources/boot.wim"
[ -f "$BOOT_WIM" ] || { echo "boot.wim nao encontrado na ISO extraida" >&2; exit 1; }
rm -rf "$WORK/winpe-drivers"; mkdir -p "$WORK/winpe-drivers"
for d in "$WORK"/drivers/*/w11/"$VIRTIO_ARCH"; do
  [ -d "$d" ] || continue
  name="$(basename "$(dirname "$(dirname "$d")")")"
  mkdir -p "$WORK/winpe-drivers/$name"
  cp -a "$d"/. "$WORK/winpe-drivers/$name/"
done
# fallback: estrutura de drivers diferente da esperada (inf solto em subpasta)
if ! find "$WORK/winpe-drivers" -iname '*.inf' | grep -q .; then
  find "$WORK/drivers" -iname '*.inf' | while read -r inf; do
    n="$(basename "$inf" .inf)"
    mkdir -p "$WORK/winpe-drivers/$n"
    cp -a "$(dirname "$inf")"/. "$WORK/winpe-drivers/$n/"
  done
fi
find "$WORK/winpe-drivers" -iname '*.inf' | sort
find "$WORK/winpe-drivers" -iname 'vioscsi.inf' | grep -q . || { echo "vioscsi.inf $VIRTIO_ARCH nao encontrado; abortando antes de qualquer etapa destrutiva" >&2; exit 1; }
find "$WORK/winpe-drivers" -iname 'netkvm.inf' | grep -q . || { echo "netkvm.inf $VIRTIO_ARCH nao encontrado; abortando" >&2; exit 1; }
# lancador do WinPE (CRLF: batch do Windows). Grava [winarm-status] em
# X:\winarm-status.txt e, achada a particao instaladora, tambem nela
# (sobrevive ao reboot). Beacon opcional via winarm-beacon.txt na raiz
# da particao instaladora (linha1=URL, linha2=token); falha nao trava.
cat > "$WORK/winarm-launch.cmd" <<'BAT'
@echo off
set LOG=X:\winarm-status.txt
call :status winpe-inicio 96
wpeinit
call :status winpe-wpeinit 96
for /r X:\winarm-drivers %%I in (*.inf) do (
  drvload "%%I" >> X:\winarm-drvload.log 2>&1
  if errorlevel 1 (call :status winpe-drvload-falhou 96 %%~nxI) else (call :status winpe-drvload-ok 97 %%~nxI)
)
ipconfig >> %LOG% 2>&1
call :status winpe-rede 97
set SRC=
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do if exist %%D:\sources\install.wim if exist %%D:\autounattend.xml set SRC=%%D:
if not defined SRC (
  call :status winpe-instalador-nao-encontrado 97
  echo Instalador nao encontrado apos drvload. Abrindo prompt para diagnostico.
  cmd.exe
  goto :eof
)
copy /y %LOG% %SRC%\winarm-status.txt >nul 2>&1
set LOG=%SRC%\winarm-status.txt
if exist %SRC%\winarm-beacon.txt (
  set /p BEACON_URL=<%SRC%\winarm-beacon.txt
  for /f "skip=1 delims=" %%T in (%SRC%\winarm-beacon.txt) do if not defined BEACON_TOKEN set BEACON_TOKEN=%%T
  for /f "skip=2 delims=" %%T in (%SRC%\winarm-beacon.txt) do if not defined NTFY_TOPIC set NTFY_TOPIC=%%T
)
call :status winpe-instalador-localizado 98 %SRC%
call :status setup-iniciado 98
%SRC%\sources\setup.exe /unattend:%SRC%\autounattend.xml
set SETUP_RC=%ERRORLEVEL%
call :status setup-retornou 99 codigo-%SETUP_RC%
goto :eof
:status
echo [winarm-status] fase=%~1 pct=%~2 detalhe=%~3 %DATE% %TIME%>> %LOG%
echo [winarm-status] fase=%~1 pct=%~2 detalhe=%~3
if defined BEACON_URL if exist X:\Windows\System32\curl.exe curl.exe -s -m 5 -o nul "%BEACON_URL%?fase=%~1&pct=%~2&token=%BEACON_TOKEN%" 2>nul
if defined NTFY_TOPIC if exist X:\Windows\System32\curl.exe curl.exe -s -m 5 -o nul -d "fase=%~1 pct=%~2" "https://ntfy.sh/%NTFY_TOPIC%" 2>nul
goto :eof
BAT
sed -i 's/$/\r/' "$WORK/winarm-launch.cmd"
printf '%s\r\n' '[LaunchApps]' '"cmd.exe", "/c X:\Windows\System32\winarm-launch.cmd"' > "$WORK/winpeshl.ini"
cat > "$WORK/wim-update.txt" <<EOF2
add $WORK/winpe-drivers /winarm-drivers
add $WORK/winarm-launch.cmd /Windows/System32/winarm-launch.cmd
add $WORK/winpeshl.ini /Windows/System32/winpeshl.ini
EOF2
chmod u+w "$BOOT_WIM"
for idx in 1 2; do
  if wimlib-imagex info "$BOOT_WIM" "$idx" >/dev/null 2>&1; then
    echo "Atualizando boot.wim indice $idx..."
    wimlib-imagex update "$BOOT_WIM" "$idx" < "$WORK/wim-update.txt" >/dev/null
  fi
done
wimlib-imagex dir "$BOOT_WIM" 2 | grep -iE 'winarm-launch|winpeshl|vioscsi\.inf' || {
  echo "Verificacao do boot.wim falhou: lancador/drivers nao entraram" >&2; exit 1; }
echo "boot.wim com drivers Virtio + lancador OK"
status bootwim-ok 75 "boot.wim verificado com drivers e lancador"

echo "== Estagio de boot =="
status estagio 82 "montando initramfs e entradas GRUB"
cp "$DIR/stage-init.sh" "$DIR/build-stage.sh" "$WORK/"
chmod +x "$WORK/stage-init.sh" "$WORK/build-stage.sh"
WINARM_ARCH="$ARCH" "$WORK/build-stage.sh" >/dev/null 2>&1 || WINARM_ARCH="$ARCH" "$WORK/build-stage.sh"
grep -E "^menuentry" /boot/grub/grub.cfg | grep -i winarm

echo "== Dry-run (reinicia, verifica e volta) =="
status dryrun-disparado 90 "reboot para dry-run; volta ao Ubuntu se OK"
grub-reboot winarm-dryrun
echo "Reiniciando para o dry-run. Depois que voltar, rode:"
echo "  bash $DIR/winarm.sh --install-only"
echo "Credenciais do Windows em $WORK/credenciais-windows.txt - guarde antes!"
sleep 3
reboot
