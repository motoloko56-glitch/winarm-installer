#!/usr/bin/env bash
# oracle-winarm.sh - instalador proprio (do zero) para preparar Windows 11 ARM64
# em instancia Oracle Cloud Ampere A1 (aarch64).
#
# IMPORTANTE:
# - Nao copia codigo de terceiros e nao baixa imagem pronta de Windows.
# - A ISO deve vir da pagina oficial da Microsoft (link temporario gerado la).
# - Nao inclui ativacao/crack. Use sua propria licenca do Windows.
# - Esta versao faz "check" (somente leitura) e "prepare" (baixa/verifica a ISO
#   e gera autounattend.xml + staging). A etapa destrutiva de instalacao so e
#   liberada depois de revisar o relatorio da instancia real (disco, rede, EFI,
#   drivers), porque apagar o Linux sem isso pode deixar a VM inacessivel.

set -Eeuo pipefail

VERSION="0.3.0"
WORKDIR="${WORKDIR:-/root/oracle-winarm}"
ISO_FILE=""
ISO_URL=""
WIN_USER="${WIN_USER:-Caio}"
WIN_PASSWORD="${WIN_PASSWORD:-}"
DRIVERS_DIR=""
STATIC_IP=""        # ex.: 10.0.0.10/24
STATIC_GATEWAY=""   # ex.: 10.0.0.1
STATIC_DNS="1.1.1.1,8.8.8.8"
BEACON_URL="${WINARM_BEACON_URL:-}"
BEACON_TOKEN="${WINARM_BEACON_TOKEN:-}"
NTFY_TOPIC="${WINARM_NTFY_TOPIC:-}"
ARCH="${WINARM_ARCH:-}"  # arm64|amd64; vazio = detectar

log()  { printf '[oracle-winarm] %s\n' "$*"; }
warn() { printf '[oracle-winarm] AVISO: %s\n' "$*" >&2; }
die()  { printf '[oracle-winarm] ERRO: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Uso:
  sudo ./oracle-winarm.sh check
  sudo ./oracle-winarm.sh open-ports [--all-ports]
  sudo ./oracle-winarm.sh prepare --iso-url "URL_OFICIAL_MICROSOFT" [opcoes]
  sudo ./oracle-winarm.sh prepare --iso-file /caminho/Win11_Arm64.iso [opcoes]

Opcoes do prepare:
  --workdir DIR          Pasta de trabalho (padrao: /root/oracle-winarm)
  --user NOME            Usuario local do Windows (padrao: Caio)
  --password SENHA       Senha do usuario (se omitir, gera uma forte)
  --drivers-dir DIR      Pasta com drivers ARM64 (.inf) para o WinPE/Windows
  --static-ip IP/CIDR    IP privado estatico, ex.: 10.0.0.10/24
  --gateway IP           Gateway da sub-rede Oracle
  --dns IP,IP            DNS (padrao: 1.1.1.1,8.8.8.8)
  --beacon-url URL       Acompanhamento: GET fase/pct/token a cada fase
  --beacon-token TOKEN   Token do beacon (nunca a senha do Windows)
  --ntfy-topic TOPICO    Relay sem hospedagem: publica fase final no ntfy.sh
  --arch arm64|amd64     Forca a arquitetura (padrao: detectar)

A ISO oficial do Windows 11 ARM64 fica em:
  https://www.microsoft.com/software-download/windows11arm64
EOF
}

xml_escape() {
  local s="$1"
  s=${s//&/&amp;}; s=${s//</&lt;}; s=${s//>/&gt;}
  s=${s//\"/&quot;}; s=${s//\'/&apos;}
  printf '%s' "$s"
}

detect_arch() {
  local raw="${WINARM_ARCH_OVERRIDE:-$(uname -m)}"
  if [ -n "$ARCH" ]; then raw="$ARCH"; fi
  case "$raw" in
    aarch64|arm64) ARCH=arm64; PROC_ARCH=arm64; BOOT_EFI=bootaa64.efi ;;
    x86_64|amd64)  ARCH=amd64; PROC_ARCH=amd64; BOOT_EFI=bootx64.efi ;;
    *) die "Arquitetura '$raw' nao suportada (suportado: aarch64 e x86_64 com UEFI; BIOS legacy/OpenVZ/LXC nao)" ;;
  esac
}

cmd_check() {
  log "Versao $VERSION - verificacao somente leitura (nada sera alterado)"
  echo "== Sistema =="
  uname -a || true
  echo "Arquitetura: $(uname -m)"
  detect_arch; echo "Arquitetura suportada detectada: $ARCH (boot $BOOT_EFI)"
  if [ -d /sys/firmware/efi ]; then echo "UEFI: sim"; else echo "UEFI: nao detectado"; fi
  echo "CPUs: $(nproc 2>/dev/null || echo '?')"
  free -h 2>/dev/null || true

  echo; echo "== Discos =="
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS 2>/dev/null || lsblk || true
  df -h / 2>/dev/null || true

  echo; echo "== Rede =="
  ip -brief address 2>/dev/null || true
  ip route 2>/dev/null || true

  echo; echo "== Dispositivos PCI (rede/disco paravirtualizados) =="
  if command -v lspci >/dev/null 2>&1; then lspci -nn || true; else echo "lspci nao instalado"; fi

  echo; echo "== Virtualizacao =="
  if [ -e /dev/kvm ]; then echo "/dev/kvm: presente"; else echo "/dev/kvm: ausente"; fi

  echo; echo "== Metadados Oracle (169.254.169.254) =="
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --connect-timeout 2 --max-time 4 \
      -H 'Authorization: Bearer Oracle' \
      http://169.254.169.254/opc/v2/instance/ 2>/dev/null \
      | head -c 2000 || echo "(sem resposta - normal fora da Oracle)"
    echo
  else
    echo "curl nao instalado"
  fi

  echo; echo "== Ferramentas =="
  for t in curl wget sha256sum bsdtar 7z xorriso wimlib-imagex qemu-img efibootmgr parted; do
    if command -v "$t" >/dev/null 2>&1; then echo "$t: ok"; else echo "$t: faltando"; fi
  done

  log "Check concluido. Envie esta saida para revisao antes da etapa de instalacao."
}

generate_password() {
  # Senha forte sem caracteres problematicos para XML/RDP
  head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20
  printf -- '-Win#%s\n' "$((RANDOM % 90 + 10))"
}

write_autounattend() {
  local out="$1" user_esc pass_esc
  user_esc="$(xml_escape "$WIN_USER")"
  pass_esc="$(xml_escape "$WIN_PASSWORD")"

  local net_cmds=""
  if [ -n "$STATIC_IP" ] && [ -n "$STATIC_GATEWAY" ]; then
    local ip_only="${STATIC_IP%%/*}" prefix="${STATIC_IP##*/}"
    net_cmds=$(cat <<EOF2
        <SynchronousCommand wcm:action="add">
          <Order>3</Order>
          <CommandLine>powershell -ExecutionPolicy Bypass -Command "\$a=Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1; New-NetIPAddress -InterfaceIndex \$a.ifIndex -IPAddress $ip_only -PrefixLength $prefix -DefaultGateway $STATIC_GATEWAY -ErrorAction SilentlyContinue; Set-DnsClientServerAddress -InterfaceIndex \$a.ifIndex -ServerAddresses ($STATIC_DNS)"</CommandLine>
          <Description>IP estatico Oracle</Description>
        </SynchronousCommand>
EOF2
)
  fi

  # Beacon de primeiro logon: grava status local e avisa fora (sem senha).
  local beacon_cmd=""
  if [ -n "$BEACON_URL" ] || [ -n "$NTFY_TOPIC" ]; then
    local beacon_url_esc beacon_token_esc ntfy_ps=""
    beacon_url_esc="$(xml_escape "$BEACON_URL")"
    beacon_token_esc="$(xml_escape "$BEACON_TOKEN")"
    if [ -n "$NTFY_TOPIC" ]; then
      case "$NTFY_TOPIC" in *[!A-Za-z0-9_-]*) die "--ntfy-topic invalido" ;; esac
      ntfy_ps="; try { Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 -Method Post -Body 'fase=windows-pronto pct=100' -Uri 'https://ntfy.sh/$NTFY_TOPIC' | Out-Null } catch { }"
    fi
    beacon_cmd=$(cat <<EOF2
        <SynchronousCommand wcm:action="add">
          <Order>4</Order>
          <CommandLine>powershell -ExecutionPolicy Bypass -Command "\$s='[winarm-status] fase=windows-pronto pct=100 detalhe=rdp-ativo ' + (Get-Date -Format o); Set-Content -Path C:\\winarm-status.txt -Value \$s; try { if ('$beacon_url_esc') { Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 -Uri '$beacon_url_esc?fase=windows-pronto&amp;pct=100&amp;token=$beacon_token_esc' | Out-Null } } catch { }$ntfy_ps"</CommandLine>
          <Description>Status windows-pronto + beacon/relay</Description>
        </SynchronousCommand>
EOF2
)
  else
    beacon_cmd=$(cat <<'EOF2'
        <SynchronousCommand wcm:action="add">
          <Order>4</Order>
          <CommandLine>powershell -ExecutionPolicy Bypass -Command "Set-Content -Path C:\winarm-status.txt -Value ('[winarm-status] fase=windows-pronto pct=100 detalhe=rdp-ativo ' + (Get-Date -Format o))"</CommandLine>
          <Description>Status windows-pronto</Description>
        </SynchronousCommand>
EOF2
)
  fi

  # DriverPaths: a letra da particao instaladora no WinPE varia; listar
  # D:..W: faz o Setup achar $WinPEDriver$ onde ela cair e, crucial,
  # STAGEAR o vioscsi (boot-critical) na imagem instalada. Sem isso o
  # Windows instalado pode dar INACCESSIBLE_BOOT_DEVICE.
  local driver_paths="" _l _k=1
  for _l in D E F G H I J K L M N O P Q R S T U V W; do
    driver_paths="${driver_paths}          <PathAndCredentials wcm:action=\"add\" wcm:keyValue=\"${_k}\"><Path>${_l}:\\\$WinPEDriver\$</Path></PathAndCredentials>
"
    _k=$((_k+1))
  done

  cat > "$out" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <SetupUILanguage><UILanguage>pt-BR</UILanguage></SetupUILanguage>
      <InputLocale>0416:00010416</InputLocale>
      <SystemLocale>pt-BR</SystemLocale>
      <UILanguage>pt-BR</UILanguage>
      <UserLocale>pt-BR</UserLocale>
    </component>
    <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DriverPaths>
$driver_paths      </DriverPaths>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DiskConfiguration>
        <!-- Particoes ja criadas pelo estagio WinARM: p15=ESP, p4=MSR, p2=Windows, p3=instalador.
             Nao apagar o disco: a particao instaladora contem as fontes da instalacao. -->
        <Disk wcm:action="add">
          <DiskID>0</DiskID>
          <WillWipeDisk>false</WillWipeDisk>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>2</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
          </ModifyPartitions>
        </Disk>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallTo><DiskID>0</DiskID><PartitionID>2</PartitionID></InstallTo>
          <InstallFrom>
            <MetaData wcm:action="add">
              <Key>/IMAGE/NAME</Key>
              <Value>Windows 11 Pro</Value>
            </MetaData>
          </InstallFrom>
        </OSImage>
      </ImageInstall>
      <UserData>
        <ProductKey>
          <!-- Chave generica de INSTALACAO do Windows 11 Pro (publica, da
               Microsoft): so seleciona a edicao sem prompt, NAO ativa.
               Ative depois com a sua licenca. A chave zerada + OnError
               fazia o Setup parar esperando digitacao (sem tela = trava). -->
          <Key>VK7JG-NPHTM-C97JM-9MPGT-3V66T</Key>
          <WillShowUI>Never</WillShowUI>
        </ProductKey>
        <AcceptEula>true</AcceptEula>
        <FullName>$user_esc</FullName>
        <Organization></Organization>
      </UserData>
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassTPMCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add"><Order>2</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassSecureBootCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add"><Order>3</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassRAMCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add"><Order>4</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassCPUCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add"><Order>5</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassStorageCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add"><Order>6</Order><Path>reg.exe add "HKLM\SYSTEM\Setup\LabConfig" /v BypassDiskCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
      </RunSynchronous>
    </component>
  </settings>
  <settings pass="offlineServicing">
    <component name="Microsoft-Windows-PnpCustomizationsNonWinPE" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DriverPaths>
$driver_paths      </DriverPaths>
    </component>
  </settings>
  <settings pass="specialize">
    <component name="Microsoft-Windows-Deployment" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg.exe add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
      </RunSynchronous>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>ORACLE-WINARM</ComputerName>
      <TimeZone>E. South America Standard Time</TimeZone>
    </component>
    <component name="Microsoft-Windows-TerminalServices-LocalSessionManager" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <fDenyTSConnections>false</fDenyTSConnections>
    </component>
    <component name="Networking-MPSSVC-Svc" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <FirewallGroups>
        <FirewallGroup wcm:action="add" wcm:keyValue="RemoteDesktop">
          <Active>true</Active>
          <Group>Remote Desktop</Group>
          <Profile>all</Profile>
        </FirewallGroup>
      </FirewallGroups>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="$PROC_ARCH" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideLocalAccountScreen>true</HideLocalAccountScreen>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
      <UserAccounts>
        <LocalAccounts>
          <LocalAccount wcm:action="add">
            <Name>$user_esc</Name>
            <Group>Administrators</Group>
            <Password><Value>$pass_esc</Value><PlainText>true</PlainText></Password>
          </LocalAccount>
        </LocalAccounts>
      </UserAccounts>
      <AutoLogon>
        <Enabled>true</Enabled>
        <Username>$user_esc</Username>
        <Password><Value>$pass_esc</Value><PlainText>true</PlainText></Password>
        <LogonCount>1</LogonCount>
      </AutoLogon>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add">
          <Order>1</Order>
          <CommandLine>powershell -ExecutionPolicy Bypass -Command "Get-PSDrive -PSProvider FileSystem | ForEach-Object { \$d=Join-Path \$_.Root '\$WinPEDriver\$'; if (Test-Path \$d) { pnputil /add-driver (Join-Path \$d '*.inf') /subdirs /install } }"</CommandLine>
          <Description>Instalar drivers Virtio da particao instaladora</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>2</Order>
          <CommandLine>powershell -ExecutionPolicy Bypass -Command "Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0; Enable-NetFirewallRule -DisplayGroup 'Remote Desktop'; powercfg /hibernate off; powercfg /change standby-timeout-ac 0"</CommandLine>
          <Description>Ativar RDP e desativar suspensao</Description>
        </SynchronousCommand>
$net_cmds
$beacon_cmd
      </FirstLogonCommands>
    </component>
  </settings>
</unattend>
EOF
}

cmd_prepare() {
  detect_arch
  log "Arquitetura: $ARCH (autounattend $PROC_ARCH, boot $BOOT_EFI)"
  mkdir -p "$WORKDIR/staging"
  chmod 700 "$WORKDIR" || true

  if [ -n "$ISO_URL" ]; then
    case "$ISO_URL" in
      https://*.microsoft.com/*|https://*.microsoft.com.*/*) : ;;
      *) warn "A URL nao parece ser da Microsoft. Use somente a ISO oficial." ;;
    esac
    ISO_FILE="$WORKDIR/Win11_Arm64.iso"
    log "Baixando ISO oficial para $ISO_FILE ..."
    if command -v curl >/dev/null 2>&1; then
      curl -fL --retry 3 -o "$ISO_FILE.part" "$ISO_URL"
    elif command -v wget >/dev/null 2>&1; then
      wget -O "$ISO_FILE.part" "$ISO_URL"
    else
      die "curl/wget nao encontrado"
    fi
    mv "$ISO_FILE.part" "$ISO_FILE"
  fi

  [ -n "$ISO_FILE" ] || die "Informe --iso-url ou --iso-file"
  [ -f "$ISO_FILE" ] || die "ISO nao encontrada: $ISO_FILE"

  local size
  size=$(stat -c%s "$ISO_FILE" 2>/dev/null || stat -f%z "$ISO_FILE")
  log "ISO: $ISO_FILE ($size bytes)"
  [ "$size" -gt 3000000000 ] || die "ISO pequena demais; provavelmente nao e a ISO ARM64 completa"

  log "Calculando SHA-256 (confira com o valor da pagina da Microsoft)..."
  sha256sum "$ISO_FILE" | tee "$WORKDIR/iso.sha256"

  if command -v 7z >/dev/null 2>&1 || command -v bsdtar >/dev/null 2>&1; then
    log "Conferindo conteudo da ISO..."
    local listing
    # ISO do Windows e UDF: bsdtar pode enxergar so README.TXT; 7z le UDF.
    listing="$(7z l "$ISO_FILE" 2>/dev/null || true)"
    if ! echo "$listing" | grep -qi "$BOOT_EFI"; then
      listing="$(bsdtar -tf "$ISO_FILE" 2>/dev/null || true)"
    fi
    if [ -n "$listing" ]; then
      echo "$listing" | grep -qi "efi/boot/$BOOT_EFI" \
        || die "ISO sem $BOOT_EFI - nao e ISO $ARCH bootavel (ISO da arquitetura errada?)"
      echo "$listing" | grep -qiE 'sources/install\.(wim|esd)' \
        || die "ISO sem sources/install.wim|esd"
      log "ISO $ARCH bootavel confirmada ($BOOT_EFI + install.wim/esd)."
    else
      warn "Nao consegui listar a ISO com bsdtar; confira manualmente."
    fi
  else
    warn "7z/bsdtar nao instalados; pulando conferencia interna da ISO."
  fi

  if [ -z "$WIN_PASSWORD" ]; then
    WIN_PASSWORD="$(generate_password)"
  fi
  umask 077
  printf 'Usuario: %s\nSenha: %s\n' "$WIN_USER" "$WIN_PASSWORD" > "$WORKDIR/credenciais-windows.txt"
  chmod 600 "$WORKDIR/credenciais-windows.txt"

  write_autounattend "$WORKDIR/staging/autounattend.xml"
  log "autounattend.xml gerado em $WORKDIR/staging/"

  if [ -n "$DRIVERS_DIR" ]; then
    [ -d "$DRIVERS_DIR" ] || die "Pasta de drivers nao existe: $DRIVERS_DIR"
    mkdir -p "$WORKDIR/staging/\$WinPEDriver\$"
    cp -a "$DRIVERS_DIR"/. "$WORKDIR/staging/\$WinPEDriver\$"/
    log "Drivers copiados para staging/\$WinPEDriver\$"
  else
    warn "Sem --drivers-dir: se o WinPE nao enxergar disco/rede da Oracle, a instalacao para."
  fi

  cat > "$WORKDIR/PROXIMOS-PASSOS.txt" <<'EOF'
1. Rode: sudo ./oracle-winarm.sh check  (e guarde a saida)
2. Libere a porta 3389/TCP na Security List/NSG da Oracle SOMENTE para seu IP.
3. Faca backup/snapshot do boot volume Linux antes de qualquer instalacao.
4. A etapa destrutiva (reparticionar + boot no WinPE) so deve rodar depois de
   confirmar disco, rede e drivers ARM64 na instancia real.
5. Ative o Windows com sua propria licenca apos o primeiro boot.
EOF

  log "Prepare concluido. Credenciais em $WORKDIR/credenciais-windows.txt (permissao 600)"
  log "Nada foi apagado e o Linux continua intacto."
}

cmd_open_ports() {
  # Libera portas no firewall interno do Linux (iptables/ufw) e tenta persistir.
  # Isto NAO altera a Security List/NSG da Oracle: aquilo e no console da OCI.
  [ "$(id -u)" = "0" ] || die "Rode como root: sudo ./oracle-winarm.sh open-ports"
  local ports="22 3389 80 443"
  if [ "${ALL_PORTS:-0}" = "1" ]; then
    warn "Liberando TODAS as portas de entrada no Linux. Isso expoe o servidor;"
    warn "a protecao passa a ser somente a Security List da Oracle. Nao recomendado"
    warn "para RDP/Windows exposto a internet inteira."
    if command -v iptables >/dev/null 2>&1; then
      iptables -P INPUT ACCEPT || true
      iptables -F INPUT || true
    fi
    if command -v ufw >/dev/null 2>&1; then ufw --force disable || true; fi
  else
    log "Liberando portas TCP: $ports"
    for p in $ports; do
      if command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null \
          || iptables -I INPUT 1 -p tcp --dport "$p" -j ACCEPT
      fi
      if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
        ufw allow "$p/tcp" || true
      fi
    done
  fi
  # Persistencia (se o pacote existir; sem ele, regras valem ate o reboot)
  if command -v iptables-save >/dev/null 2>&1 && [ -d /etc/iptables ]; then
    iptables-save > /etc/iptables/rules.v4 && log "Regras salvas em /etc/iptables/rules.v4"
  else
    warn "Sem /etc/iptables: regras podem nao sobreviver ao reboot (instale iptables-persistent)."
  fi
  if command -v iptables >/dev/null 2>&1; then iptables -L INPUT -n --line-numbers | head -30 || true; fi
  log "Firewall interno ajustado. Falta liberar na Security List/NSG da Oracle (console OCI):"
  log "  22/TCP (SSH) e 3389/TCP (RDP) - de preferencia somente para o seu IP (/32)."
}

main() {
  local cmd="${1:-help}"; shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --workdir) WORKDIR="$2"; shift 2 ;;
      --iso-file) ISO_FILE="$2"; shift 2 ;;
      --iso-url) ISO_URL="$2"; shift 2 ;;
      --user) WIN_USER="$2"; shift 2 ;;
      --password) WIN_PASSWORD="$2"; shift 2 ;;
      --drivers-dir) DRIVERS_DIR="$2"; shift 2 ;;
      --static-ip) STATIC_IP="$2"; shift 2 ;;
      --gateway) STATIC_GATEWAY="$2"; shift 2 ;;
      --dns) STATIC_DNS="$2"; shift 2 ;;
      --beacon-url) BEACON_URL="$2"; shift 2 ;;
      --beacon-token) BEACON_TOKEN="$2"; shift 2 ;;
      --ntfy-topic) NTFY_TOPIC="$2"; shift 2 ;;
      --arch) ARCH="$2"; shift 2 ;;
      --all-ports) ALL_PORTS=1; shift ;;
      *) die "Opcao desconhecida: $1" ;;
    esac
  done

  case "$cmd" in
    check) cmd_check ;;
    prepare) cmd_prepare ;;
    open-ports) cmd_open_ports ;;
    help|-h|--help) usage ;;
    install) die "Etapa 'install' ainda nao liberada nesta versao. Rode 'check' na instancia real primeiro." ;;
    *) usage; die "Comando desconhecido: $cmd" ;;
  esac
}

main "$@"
