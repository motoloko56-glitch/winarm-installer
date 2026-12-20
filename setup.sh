#!/usr/bin/env bash
# setup.sh - bootstrap de um comando do Oracle WinARM (nosso, do zero).
# Baixa o pacote do instalador, confere o SHA-256 (se informado), extrai
# e chama o winarm.sh repassando todos os outros argumentos.
#
# Uso (como root, na instancia Oracle ARM64):
#   (wget https://raw.githubusercontent.com/motoloko56-glitch/winarm-installer/main/setup.sh -O setup.sh \
#     || curl -Lo setup.sh https://raw.githubusercontent.com/motoloko56-glitch/winarm-installer/main/setup.sh) \
#     && bash setup.sh --iso-url '<link temporario da ISO oficial ARM64 pt-BR>'
#
# A URL do pacote vem de --package-url ou da variavel WINARM_PACKAGE_URL.
# O placeholder abaixo NAO e uma URL real: hospede o ZIP no seu GitHub
# (Releases) e troque, ou passe --package-url na linha de comando.
set -Eeuo pipefail

PACKAGE_URL="${WINARM_PACKAGE_URL:-https://github.com/motoloko56-glitch/winarm-installer/archive/refs/heads/main.zip}"
PACKAGE_SHA256="${WINARM_PACKAGE_SHA256:-}"
DEST="${WINARM_DEST:-$PWD/oracle-winarm-pkg}"
PASS_ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --package-url) PACKAGE_URL="$2"; shift 2 ;;
    --sha256) PACKAGE_SHA256="$2"; shift 2 ;;
    --dest) DEST="$2"; shift 2 ;;
    *) PASS_ARGS+=("$1"); shift ;;
  esac
done

ARCH_RAW="${WINARM_ARCH_OVERRIDE:-$(uname -m)}"
case "$ARCH_RAW" in
  aarch64|arm64) echo "[winarm-setup] Arquitetura: ARM64 (aarch64)" ;;
  x86_64|amd64)  echo "[winarm-setup] Arquitetura: AMD/Intel x86_64" ;;
  *) echo "ERRO: arquitetura '$ARCH_RAW' nao suportada (suportado: aarch64 e x86_64 com UEFI; BIOS legacy/OpenVZ/LXC nao)." >&2; exit 1 ;;
esac
[ -d /sys/firmware/efi ] || echo "[winarm-setup] AVISO: UEFI nao detectado aqui; o instalador vai abortar (BIOS legacy nao suportado)." >&2

mkdir -p "$DEST"
PKG="$DEST/pacote.zip"
echo "[winarm-setup] Baixando pacote: $PACKAGE_URL"
if command -v curl >/dev/null 2>&1; then
  curl -fL --retry 3 -o "$PKG.part" "$PACKAGE_URL"
elif command -v wget >/dev/null 2>&1; then
  wget -O "$PKG.part" "$PACKAGE_URL"
else
  echo "ERRO: precisa de curl ou wget." >&2; exit 1
fi
mv "$PKG.part" "$PKG"

if [ -n "$PACKAGE_SHA256" ]; then
  echo "[winarm-setup] Conferindo SHA-256..."
  echo "$PACKAGE_SHA256  $PKG" | sha256sum -c - || {
    echo "ERRO: SHA-256 nao confere. Abortando sem executar nada." >&2; exit 1; }
else
  echo "[winarm-setup] AVISO: sem --sha256; integridade do pacote nao conferida."
  sha256sum "$PKG" || true
fi

echo "[winarm-setup] Extraindo em $DEST ..."
if command -v unzip >/dev/null 2>&1; then
  unzip -o -q "$PKG" -d "$DEST"
elif command -v python3 >/dev/null 2>&1; then
  python3 -m zipfile -e "$PKG" "$DEST"
else
  echo "ERRO: precisa de unzip ou python3 para extrair." >&2; exit 1
fi

WINARM="$(find "$DEST" -maxdepth 3 -name winarm.sh -type f | head -1)"
[ -n "$WINARM" ] || { echo "ERRO: winarm.sh nao encontrado no pacote." >&2; exit 1; }
chmod +x "$WINARM" "$(dirname "$WINARM")"/*.sh 2>/dev/null || true
echo "[winarm-setup] Chamando: bash $WINARM ${PASS_ARGS[*]:-}"
exec bash "$WINARM" "${PASS_ARGS[@]}"
