#!/bin/sh
set -eu

OS=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$OS" in
  linux*) OS="linux" ;;
  darwin*) OS="macos" ;;
  *) echo "Unsupported OS: $OS" >&2; exit 1 ;;
esac
ARCH=$(uname -m)
case "$ARCH" in
  x86_64|amd64) ARCH="x86_64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

INSTALL_DIR="${KLUA_INSTALL_DIR:-$HOME/.local/bin}"
URL="https://github.com/kiru0414/klua/releases/latest/download/klua-${OS}-${ARCH}.tar.gz"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading klua for ${OS}-${ARCH}..."
curl -fsSL "$URL" -o "$TMP_DIR/klua.tar.gz"
tar -xzf "$TMP_DIR/klua.tar.gz" -C "$TMP_DIR"

mkdir -p "$INSTALL_DIR"
install -m 755 "$TMP_DIR/klua" "$INSTALL_DIR/klua"
echo "Installed klua to $INSTALL_DIR/klua"
case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *)
    case "${SHELL:-}" in
      */zsh)  RC_FILE="$HOME/.zshrc" ;;
      */bash) RC_FILE="$HOME/.bashrc" ;;
      *)      RC_FILE="$HOME/.profile" ;;
    esac

    EXPORT_LINE="export PATH=\"$INSTALL_DIR:\$PATH\""

    if [ ! -f "$RC_FILE" ] || ! grep -Fq "$INSTALL_DIR" "$RC_FILE"; then
      echo "" >> "$RC_FILE"
      echo "# Added by klua installer" >> "$RC_FILE"
      echo "$EXPORT_LINE" >> "$RC_FILE"
      echo "Added $INSTALL_DIR to PATH in $RC_FILE"
    fi

    echo "Please restart your terminal or run: source $RC_FILE"
    ;;
esac
