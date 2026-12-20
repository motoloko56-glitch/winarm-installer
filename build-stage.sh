#!/usr/bin/env bash
# Monta o initramfs do estagio WinARM e as entradas do GRUB (dryrun/install).
# Rodar como root NO SERVIDOR Oracle. Nao reinicia nada sozinho.
set -Eeuo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD=/root/oracle-winarm/stage-build
ROOTFS="$BUILD/rootfs"
KVER="$(uname -r)"
ARCH="${WINARM_ARCH:-}"
if [ -z "$ARCH" ]; then
  case "$(uname -m)" in aarch64) ARCH=arm64 ;; x86_64) ARCH=amd64 ;;
    *) echo "Arquitetura nao suportada: $(uname -m)" >&2; exit 1 ;; esac
fi

rm -rf "$BUILD"
mkdir -p "$ROOTFS"/{bin,sbin,usr/bin,usr/sbin,proc,sys,dev,mnt/root,mnt/installer,run,lib/modules,etc}

# busybox estatico como shell + applets
cp "$(command -v busybox)" "$ROOTFS/bin/busybox"
for a in sh mount umount mkdir cat echo sleep reboot sync ls cp du awk grep cut \
         uname date mdev modprobe insmod lsmod dmesg head tail wc df blkid; do
  ln -sf busybox "$ROOTFS/bin/$a"
done

# ferramentas reais + bibliotecas
copy_bin() {
  local bin="$1" dest
  dest="$ROOTFS$bin"
  mkdir -p "$(dirname "$dest")"
  cp -L "$bin" "$dest"
  ldd "$bin" 2>/dev/null | awk '/=> \//{print $3} /^\//{print $1}' | while read -r lib; do
    mkdir -p "$ROOTFS$(dirname "$lib")"
    cp -L "$lib" "$ROOTFS$lib" 2>/dev/null || true
  done
  # loader dinamico
  local loader
  loader="$(ldd "$bin" 2>/dev/null | awk '/ld-linux/{print $1; exit}')"
  if [ -n "$loader" ] && [ -f "$loader" ]; then
    mkdir -p "$ROOTFS$(dirname "$loader")"
    cp -L "$loader" "$ROOTFS$loader" || true
  fi
}
for t in sgdisk e2fsck resize2fs mkfs.ntfs mkfs.vfat efibootmgr ntfs-3g; do
  copy_bin "$(command -v "$t")"
done

# modulo ntfs3 (montar NTFS rw sem FUSE)
NTFS3="$(find "/lib/modules/$KVER" -name 'ntfs3.ko*' | head -1 || true)"
if [ -n "$NTFS3" ]; then
  case "$NTFS3" in
    *.zst) zstd -dc "$NTFS3" > "$ROOTFS/lib/modules/ntfs3.ko" ;;
    *.xz)  xz -dc "$NTFS3" > "$ROOTFS/lib/modules/ntfs3.ko" ;;
    *.gz)  gzip -dc "$NTFS3" > "$ROOTFS/lib/modules/ntfs3.ko" ;;
    *)     cp "$NTFS3" "$ROOTFS/lib/modules/ntfs3.ko" ;;
  esac
  echo "ntfs3: $NTFS3"
else
  echo "AVISO: ntfs3.ko nao encontrado para $KVER"
fi

cp "$DIR/stage-init.sh" "$ROOTFS/init"
chmod +x "$ROOTFS/init"

mkdir -p /boot/winarm
cp "/boot/vmlinuz-$KVER" /boot/winarm/vmlinuz
( cd "$ROOTFS" && find . -print0 | cpio --null -o -H newc 2>/dev/null | gzip -9 ) > /boot/winarm/initrd.img
ls -lh /boot/winarm/

# /boot pode ser particao separada (Oracle Ubuntu 24.04: sda16); o GRUB
# precisa do UUID da particao que contem /boot/winarm e do caminho nela.
BOOT_SRC="$(findmnt -no SOURCE /boot 2>/dev/null || true)"
if [ -n "$BOOT_SRC" ] && [ "$BOOT_SRC" != "$(findmnt -no SOURCE /)" ]; then
  ROOT_UUID="$(blkid -s UUID -o value "$BOOT_SRC")"
  WINARM_PREFIX="/winarm"
else
  ROOT_UUID="$(blkid -s UUID -o value "$(findmnt -no SOURCE /)")"
  WINARM_PREFIX="/boot/winarm"
fi
echo "GRUB stage: uuid=$ROOT_UUID prefixo=$WINARM_PREFIX"
cat > /etc/grub.d/40_winarm <<EOF
#!/bin/sh
exec tail -n +3 \$0
menuentry 'Oracle WinARM stage (dryrun)' --id winarm-dryrun {
    insmod part_gpt
    insmod ext2
    search --no-floppy --fs-uuid --set=root $ROOT_UUID
    linux $WINARM_PREFIX/vmlinuz console=tty0 console=ttyAMA0,115200 winarm_mode=dryrun winarm_arch=$ARCH
    initrd $WINARM_PREFIX/initrd.img
}
menuentry 'Oracle WinARM stage (INSTALL)' --id winarm-install {
    insmod part_gpt
    insmod ext2
    search --no-floppy --fs-uuid --set=root $ROOT_UUID
    linux $WINARM_PREFIX/vmlinuz console=tty0 console=ttyAMA0,115200 winarm_mode=install winarm_arch=$ARCH
    initrd $WINARM_PREFIX/initrd.img
}
EOF
chmod +x /etc/grub.d/40_winarm
# grub-reboot precisa de GRUB_DEFAULT=saved
sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
# timeout visivel: sem isso nao da para interromper o GRUB na console serial
if grep -q '^GRUB_TIMEOUT=' /etc/default/grub; then
  sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=10/' /etc/default/grub
else
  echo 'GRUB_TIMEOUT=10' >> /etc/default/grub
fi
sed -i 's/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=menu/' /etc/default/grub
grep -q '^GRUB_SAVEDEFAULT' /etc/default/grub || echo 'GRUB_SAVEDEFAULT=false' >> /etc/default/grub
update-grub
grub-set-default 0
grep -E "^menuentry" /boot/grub/grub.cfg
echo "Stage pronto. Teste com: grub-reboot winarm-dryrun && reboot"
