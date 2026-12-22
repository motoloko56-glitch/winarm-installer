#!/bin/busybox sh
# Oracle WinARM - estagio de boot (initramfs)
# Modos (kernel cmdline): winarm_mode=dryrun  -> so verifica e volta p/ Ubuntu
#                         winarm_mode=install -> prepara particoes e boota WinPE
# O modo install exige o arquivo /root/oracle-winarm/INSTALL-CONFIRMED no root.
PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || mdev -s
mkdir -p /mnt/root /mnt/installer /run

MODE=dryrun
ARCH=arm64
for a in $(cat /proc/cmdline); do
  case "$a" in
    winarm_mode=*) MODE="${a#winarm_mode=}" ;;
    winarm_arch=*) ARCH="${a#winarm_arch=}" ;;
  esac
done
case "$ARCH" in
  amd64) BOOT_EFI=bootx64.efi; BOOT_FALLBACK=BOOTX64.EFI ;;
  *)     ARCH=arm64; BOOT_EFI=bootaa64.efi; BOOT_FALLBACK=BOOTAA64.EFI ;;
esac

log() { echo "[winarm-stage] $*"; echo "[winarm-stage] $*" >> /run/stage.log; }
# status: linha [winarm-status] na serial (console OCI) + /run/status.txt,
# copiado para root/ESP/particao instaladora sempre que montados.
# Sem rede neste estagio: beacon nao se aplica aqui.
status() {
  _ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo sem-relogio)
  echo "[winarm-status] ts=$_ts fase=$1 pct=$2 detalhe=$3"
  echo "[winarm-status] ts=$_ts fase=$1 pct=$2 detalhe=$3" >> /run/status.txt
  echo "[winarm-status] ts=$_ts fase=$1 pct=$2 detalhe=$3" >> /run/stage.log
}
persist_status() {  # $1 = diretorio montado
  [ -n "$1" ] && cp /run/status.txt "$1/winarm-status.txt" 2>/dev/null || true
}

finish() {
  # grava o log na particao BOOT (sda16, sempre existe) e no root
  mkdir -p /mnt/bootpart
  if mount /dev/sda16 /mnt/bootpart 2>/dev/null; then
    cp /run/stage.log /mnt/bootpart/winarm-stage.log 2>/dev/null || true
    cp /run/status.txt /mnt/bootpart/winarm-status.txt 2>/dev/null || true
    sync; umount /mnt/bootpart
  fi
  if mount -o rw /dev/sda1 /mnt/root 2>/dev/null; then
    mkdir -p /mnt/root/root/oracle-winarm
    cat /run/stage.log >> /mnt/root/root/oracle-winarm/stage.log 2>/dev/null
    cp /run/status.txt /mnt/root/root/oracle-winarm/status-stage.txt 2>/dev/null || true
    sync; umount /mnt/root
  fi
  log "Reiniciando em 5s..."
  sleep 5
  reboot -f
  sleep 30
  echo b > /proc/sysrq-trigger
}

fail() { status erro 0 "$*"; log "ERRO: $*"; finish; }

log "Inicio do estagio, modo=$MODE"
status stage-inicio 91 "modo=$MODE"
log "Kernel: $(uname -a)"

# espera o disco virtio-scsi aparecer
i=0
while [ ! -b /dev/sda ] && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done
[ -b /dev/sda ] || fail "/dev/sda nao apareceu"
log "Disco: $(cat /sys/block/sda/size 2>/dev/null) setores"
status stage-disco-ok 91 "sda presente"
sgdisk -p /dev/sda >> /run/stage.log 2>&1 || true

mount -o ro /dev/sda1 /mnt/root || fail "nao montou /dev/sda1 (root ext4)"
BASE=/mnt/root/root/oracle-winarm
[ -f "$BASE/iso-extract/sources/install.wim" ] || [ -f "$BASE/iso-extract/sources/install.swm" ] || fail "install.wim/swm nao encontrado"
[ -f "$BASE/iso-extract/efi/boot/$BOOT_EFI" ] || fail "$BOOT_EFI nao encontrado (ISO da arquitetura errada?)"
[ -f "$BASE/staging/autounattend.xml" ] || fail "autounattend.xml nao encontrado"
log "Arquivos do instalador OK: $(du -sh $BASE/iso-extract 2>/dev/null | cut -f1)"
status stage-arquivos-ok 92 "install.wim $BOOT_EFI autounattend presentes arch=$ARCH"
ls "$BASE/iso-extract/\$WinPEDriver\$" >> /run/stage.log 2>&1 || log "sem pasta de drivers"

if [ "$MODE" = "dryrun" ]; then
  status dryrun-ok 92 "nada alterado; voltando ao Ubuntu"
  log "DRY-RUN OK: disco, root e arquivos acessiveis. Nada foi alterado."
  umount /mnt/root
  finish
fi

# ---------------- modo install (destrutivo) ----------------
[ "$MODE" = "install" ] || fail "modo desconhecido: $MODE"
[ -f "$BASE/INSTALL-CONFIRMED" ] || fail "INSTALL-CONFIRMED ausente; abortando"
log "INSTALL confirmado. Preparando particoes..."
status stage-install-inicio 93 "INSTALL-CONFIRMED presente"
umount /mnt/root

# 1) encolhe o ext4 do Linux (tamanho dinamico: minimo + 6G, teto 40G)
e2fsck -fy /dev/sda1 >> /run/stage.log 2>&1 || log "e2fsck retornou $?"
MIN_BLOCKS=$(resize2fs -P /dev/sda1 2>/dev/null | awk -F': ' '/minimum size/{print $2}')
[ -n "$MIN_BLOCKS" ] || MIN_BLOCKS=7340032
SHRINK_G=$((MIN_BLOCKS * 4 / 1048576 + 6))
[ "$SHRINK_G" -lt 20 ] && SHRINK_G=20
[ "$SHRINK_G" -gt 40 ] && SHRINK_G=40
log "Encolhendo root para ${SHRINK_G}G (minimo ${MIN_BLOCKS} blocos)"
status stage-shrink 93 "root para ${SHRINK_G}G"
resize2fs /dev/sda1 ${SHRINK_G}G >> /run/stage.log 2>&1 || fail "resize2fs falhou"
ROOT_START=$(sgdisk -i 1 /dev/sda | awk '/First sector/{print $3}')
DISK_SECTORS=$(cat /sys/block/sda/size)
# layout final (setores de 512B): ESP p15 no inicio | MSR 16MiB | Windows | Installer 16GiB no fim
INSTALLER_SECTORS=33554432
INSTALLER_START=$((DISK_SECTORS - INSTALLER_SECTORS - 34))
WIN_START=$((ROOT_START + 32768))
WIN_END=$((INSTALLER_START - 1))
log "ROOT_START=$ROOT_START WIN=$WIN_START-$WIN_END INSTALLER_START=$INSTALLER_START"

sgdisk -d 1 /dev/sda >> /run/stage.log 2>&1 || fail "sgdisk -d 1 falhou"
sgdisk -n 1:${ROOT_START}:+${SHRINK_G}G -t 1:8300 -c 1:linux-root /dev/sda >> /run/stage.log 2>&1 || fail "recriar p1 falhou"
sgdisk -n 3:${INSTALLER_START}:$((DISK_SECTORS - 34)) -t 3:0700 -c 3:WININSTALL /dev/sda >> /run/stage.log 2>&1 || fail "criar p3 falhou"
sync; sleep 2
[ -b /dev/sda3 ] || fail "/dev/sda3 nao apareceu"
status stage-particao-instaladora 94 "p3 criada"

# 2) formata a particao instaladora em FAT32 (install.wim >4GiB vai dividido em .swm)
mkfs.vfat -F 32 -n WININSTALL /dev/sda3 >> /run/stage.log 2>&1 || fail "mkfs.vfat falhou"
mount -o ro /dev/sda1 /mnt/root || fail "remontar root ro falhou"
mount -t vfat /dev/sda3 /mnt/installer || fail "montar installer FAT32 falhou"
log "Copiando instalador do Windows para a particao instaladora..."
status stage-copia 94 "copiando instalador para p3"
cp -a /mnt/root/root/oracle-winarm/iso-extract/. /mnt/installer/ || fail "copia do instalador falhou"
cp /mnt/root/root/oracle-winarm/staging/autounattend.xml /mnt/installer/autounattend.xml || fail "copia autounattend falhou"
sync
[ -f /mnt/installer/sources/install.wim ] || [ -f /mnt/installer/sources/install.swm ] || fail "install.wim/swm nao chegou na particao instaladora"
log "Copia OK: $(du -sh /mnt/installer 2>/dev/null | cut -f1)"
status stage-copia-ok 95 "instalador na particao FAT32"
 persist_status /mnt/installer
umount /mnt/installer; umount /mnt/root

# 3) boot do instalador tambem pelo ESP, ANTES de apagar o Linux:
# se a copia falhar aqui, o Ubuntu (encolhido) ainda existe p/ recuperar
mkdir -p /mnt/esp
mount -t vfat /dev/sda15 /mnt/esp || fail "montar ESP (sda15) falhou"
mount -t vfat -o ro /dev/sda3 /mnt/installer || fail "remontar instaladora p/ ESP falhou"
  mkdir -p /mnt/esp/EFI/BOOT /mnt/esp/EFI/Microsoft/Boot
  cp /mnt/installer/efi/boot/$BOOT_EFI /mnt/esp/EFI/BOOT/$BOOT_FALLBACK || fail "copia BOOT fallback p/ ESP falhou"
  cp /mnt/installer/bootmgfw.efi /mnt/esp/EFI/Microsoft/Boot/bootmgfw.efi || fail "copia bootmgfw p/ ESP falhou"
  cp -a /mnt/installer/efi/microsoft/boot/. /mnt/esp/EFI/Microsoft/Boot/ || fail "copia Microsoft/Boot p/ ESP falhou"
  [ -f /mnt/esp/EFI/Microsoft/Boot/bcd ] || [ -f /mnt/esp/EFI/Microsoft/Boot/BCD ] || fail "BCD nao chegou ao ESP"
  status stage-esp-ok 96 "boot Microsoft + BCD verificados no ESP"
  cp /run/stage.log /mnt/esp/winarm-stage.log 2>/dev/null || true
  persist_status /mnt/esp
  umount /mnt/installer
  log "Arquivos de boot copiados para o ESP (fallback $BOOT_FALLBACK)"
sync; umount /mnt/esp

# 4) apaga o Linux e cria MSR + particao do Windows
sgdisk -d 1 /dev/sda >> /run/stage.log 2>&1 || fail "apagar p1 falhou"
sgdisk -n 4:${ROOT_START}:$((WIN_START - 1)) -t 4:0c01 -c 4:MSR /dev/sda >> /run/stage.log 2>&1 || fail "criar MSR falhou"
sgdisk -n 2:${WIN_START}:${WIN_END} -t 2:0700 -c 2:Windows /dev/sda >> /run/stage.log 2>&1 || fail "criar p2 Windows falhou"
sgdisk -p /dev/sda >> /run/stage.log 2>&1 || true
sync; sleep 2
for n in 2 3 4 15; do
  sgdisk -i $n /dev/sda >> /run/stage.log 2>&1 || fail "particao $n nao foi criada"
done
log "Particoes 2/3/4/15 verificadas"
status stage-particoes-ok 95 "MSR Windows instaladora ESP verificadas"

# 5) entrada UEFI para o instalador, BootOrder permanente + BootNext
if efibootmgr -c -d /dev/sda -p 3 -L "Windows Installer" -l "\\efi\\boot\\$BOOT_EFI" >> /run/stage.log 2>&1; then
  NUM=$(efibootmgr | awk -F'[* ]' '/Windows Installer/{gsub("Boot","",$1); print $1; exit}')
  if [ -n "$NUM" ]; then
    efibootmgr -n "$NUM" >> /run/stage.log 2>&1 || true
    OLD_ORDER=$(efibootmgr | awk -F': ' '/BootOrder/{print $2}')
    efibootmgr -o "$NUM,$OLD_ORDER" >> /run/stage.log 2>&1 || true
  fi
  log "BootOrder/BootNext definidos para Windows Installer ($NUM)"
  status stage-boot-entries 96 "windows-installer=$NUM"
else
  log "AVISO: efibootmgr falhou; firmware pode precisar de selecao manual"
fi
efibootmgr -v >> /run/stage.log 2>&1 || true
BOOTORDER_READBACK=$(efibootmgr 2>/dev/null | awk -F': ' '/BootOrder/{print $2}')
status stage-bootorder-lido 96 "BootOrder=$BOOTORDER_READBACK"

# guarda o log na particao instaladora
if mount -t vfat /dev/sda3 /mnt/installer 2>/dev/null; then
  cp /run/stage.log /mnt/installer/winarm-stage.log 2>/dev/null
  persist_status /mnt/installer
  sync; umount /mnt/installer
fi

status stage-reboot-winpe 96 "reboot para o instalador do Windows"
log "Particoes prontas. Reiniciando para o instalador do Windows..."
sleep 5
reboot -f
sleep 30
echo b > /proc/sysrq-trigger
