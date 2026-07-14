#!/usr/bin/env bash
set -Eeuo pipefail

# ─────────────────────────────────────────────────────────────
#  Chromium Widevine CDM Installer
# ─────────────────────────────────────────────────────────────

# -------------------------
# Configuration
# -------------------------
INSTALL_DIR="/usr/lib/chromium/WidevineCdm"
LICENSE_DIR="/usr/share/licenses/chromium-widevine"
SYMLINK="/usr/lib/chromium/libwidevinecdm.so"
MARKER_FILE="$INSTALL_DIR/.installed-by-widevine-installer"

# -------------------------
# Colors & logging
# -------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
RESET='\033[0m'

info()    { echo -e "${BLUE}==>${RESET} $*"; }
success() { echo -e "${GREEN}✔${RESET} $*"; }
warn()    { echo -e "${YELLOW}⚠${RESET} $*"; }
fatal()   { echo -e "${RED}✖${RESET} $*" >&2; exit 1; }

# -------------------------
# Cleanup
# -------------------------
cleanup() {
  local ec=$?
  [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"
  (( ec != 0 )) && echo -e "${RED}✖${RESET} Script failed (exit code $ec)" >&2
  exit "$ec"
}
trap cleanup EXIT

# -------------------------
# Root check
# -------------------------
if [[ $EUID -ne 0 ]]; then
  warn "This installer must be run as root."
  echo "Please re-run using sudo." >&2
  exit 1
fi

# -------------------------
# Dependencies
# -------------------------
for dep in bash curl jq unzip sha512sum; do
  command -v "$dep" &>/dev/null || fatal "Missing dependency: $dep"
done

# -------------------------
# Uninstall function
# -------------------------
do_uninstall() {
  [[ -f "$MARKER_FILE" ]] || fatal "Installer marker not found — refusing uninstall"

  info "Uninstalling Widevine CDM"
  rm -f "$SYMLINK"
  rm -rf "$INSTALL_DIR" "$LICENSE_DIR"

  success "Widevine CDM uninstalled"
  exit 0
}

# -------------------------
# CLI uninstall mode
# -------------------------
if [[ "${1:-}" == "--uninstall" ]]; then
  do_uninstall
fi

# -------------------------
# Existing install detection
# -------------------------
if [[ -f "$MARKER_FILE" ]]; then
  warn "Widevine CDM was installed by this installer"

  # Ensure interactive terminal exists
  [[ -t 1 ]] || fatal "No interactive terminal available"

  echo
  echo "Choose an action:"
  echo "  [1] Reinstall"
  echo "  [2] Uninstall"
  echo "  [3] Abort"
  read -rp "Selection [1-3]: " choice </dev/tty

  case "$choice" in
    1) info "Reinstalling…" ;;
    2) do_uninstall ;;
    *) fatal "Aborted by user" ;;
  esac
fi

# -------------------------
# Fetch metadata
# -------------------------
info "Fetching Widevine metadata from Mozilla"

WIDEVINE_JSON="$(curl -fsSL \
  https://raw.githubusercontent.com/mozilla-firefox/firefox/refs/heads/main/toolkit/content/gmp-sources/widevinecdm.json
)"

HASH_FUNCTION="$(jq -r '.hashFunction' <<<"$WIDEVINE_JSON")"
SOURCE_URL="$(jq -r '.vendors["gmp-widevinecdm"].platforms["Linux_x86_64-gcc3"].mirrorUrls[0]' <<<"$WIDEVINE_JSON")"
HASH_VALUE="$(jq -r '.vendors["gmp-widevinecdm"].platforms["Linux_x86_64-gcc3"].hashValue' <<<"$WIDEVINE_JSON")"

[[ "$HASH_FUNCTION" == "sha512" ]] || fatal "Unsupported hash function: $HASH_FUNCTION"
[[ -n "$SOURCE_URL" && "$SOURCE_URL" != "null" ]] || fatal "Failed to retrieve download URL"
[[ -n "$HASH_VALUE" && "$HASH_VALUE" != "null" ]] || fatal "Failed to retrieve checksum"

success "Metadata validated (SHA-512)"

# -------------------------
# Workspace
# -------------------------
TMP_DIR="$(mktemp -d)"
CRX_FILE="$TMP_DIR/$(basename "$SOURCE_URL")"

# -------------------------
# Download
# -------------------------
info "Downloading Widevine CDM"
curl -fL --progress-bar -o "$CRX_FILE" "$SOURCE_URL"
[[ -s "$CRX_FILE" ]] || fatal "Download failed"

# -------------------------
# Verify checksum
# -------------------------
info "Verifying checksum"
echo "${HASH_VALUE}  ${CRX_FILE}" | sha512sum -c -

# -------------------------
# Extract
# -------------------------
info "Extracting Widevine CDM"
unzip -q "$CRX_FILE" -d "$TMP_DIR" 2>/dev/null || true

# -------------------------
# Validate files
# -------------------------
WIDEVINE_SO="$TMP_DIR/_platform_specific/linux_x64/libwidevinecdm.so"
MANIFEST="$TMP_DIR/manifest.json"
LICENSE="$TMP_DIR/LICENSE"

for f in "$WIDEVINE_SO" "$MANIFEST" "$LICENSE"; do
  [[ -f "$f" ]] || fatal "Missing file: $(basename "$f")"
done

# -------------------------
# Install
# -------------------------
info "Installing Widevine CDM"

mkdir -p "$INSTALL_DIR/_platform_specific/linux_x64" "$LICENSE_DIR"

install -Dm755 "$WIDEVINE_SO" \
  "$INSTALL_DIR/_platform_specific/linux_x64/libwidevinecdm.so"

install -Dm644 "$MANIFEST" "$INSTALL_DIR/manifest.json"
install -Dm644 "$LICENSE" "$INSTALL_DIR/LICENSE"
install -Dm644 "$LICENSE" "$LICENSE_DIR/LICENSE"

ln -sf \
  "$INSTALL_DIR/_platform_specific/linux_x64/libwidevinecdm.so" \
  "$SYMLINK"

# -------------------------
# Marker
# -------------------------
cat >"$MARKER_FILE" <<EOF
Installed by chromium-widevine installer
Source: Mozilla Widevine CDM
EOF

success "Widevine CDM installed successfully"

# -------------------------
# Register CDM with per-user browser profiles
# -------------------------
register_for_profile() {
  local cfg_dir="$1"
  local target="$cfg_dir/WidevineCdm/latest-component-updated-widevine-cdm"
  mkdir -p "$(dirname "$target")"
  printf '{"Path":"%s"}' "$INSTALL_DIR" > "$target"
  chown --reference="$cfg_dir" "$target" 2>/dev/null || true
  echo "   -> $target"
}

info "Registering CDM with installed Chromium-based browsers"

# Known profile folder names for common Chromium-based browsers.
# Add more here if you use something not listed.
KNOWN_BROWSER_DIRS=(
  chromium
  chromium-browser
  google-chrome
  google-chrome-beta
  google-chrome-unstable
  brave
  BraveSoftware/Brave-Browser
  vivaldi
  microsoft-edge
  net.imput.helium
  ungoogled-chromium
  Slimjet
)

for home_dir in /home/*; do
  [[ -d "$home_dir/.config" ]] || continue
  for browser in "${KNOWN_BROWSER_DIRS[@]}"; do
    cfg="$home_dir/.config/$browser"
    [[ -d "$cfg" ]] && register_for_profile "$cfg"
  done
done

# Also handle root's own home, and $SUDO_USER if invoked via sudo
for extra_home in "/root" "${SUDO_USER:+/home/$SUDO_USER}"; do
  [[ -n "$extra_home" && -d "$extra_home/.config" ]] || continue
  for browser in "${KNOWN_BROWSER_DIRS[@]}"; do
    cfg="$extra_home/.config/$browser"
    [[ -d "$cfg" ]] && register_for_profile "$cfg"
  done
done

success "CDM registered with detected browser profiles"
info "Restart your browser(s) completely (not just close the tab) for the change to take effect"
