#!/usr/bin/env bash
#
# Happ Desktop Installer
# https://github.com/DeadFlamingo/happ-steamdeck-installer
#
# Supported systems:
#   - SteamOS / Steam Deck
#   - Bazzite, ChimeraOS, Nobara
#   - Arch Linux and other rolling distros
#   - Immutable / read-only root filesystems (no sudo required)
#
# Installs Happ Desktop into ~/.local; configures happd via sudo (TUN/VPN).

set -Eeuo pipefail

INSTALLER_VERSION="1.1.0"
HAPPD_SERVICE_PATH="/etc/systemd/system/happd.service"
UPSTREAM_REPO="Happ-proxy/happ-desktop"
LATEST_API="https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest"

PREFIX="${HOME}/.local"
BIN_DIR="${PREFIX}/bin"
APP_DIR="${PREFIX}/share/applications"
ICON_DIR="${PREFIX}/share/icons/hicolor/256x256/apps"
MARKER_FILE="${PREFIX}/share/happ-installer/installed.json"
HAPP_OPT_DIR="${PREFIX}/opt/happ"
HAPP_BIN="${HAPP_OPT_DIR}/bin/Happ"

TMP_DIR=""
STAGING_DIR=""

# --- output helpers ----------------------------------------------------------

if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]; then
  C_GREEN='\033[0;32m'
  C_BLUE='\033[0;34m'
  C_YELLOW='\033[1;33m'
  C_RED='\033[0;31m'
  C_RESET='\033[0m'
else
  C_GREEN='' C_BLUE='' C_YELLOW='' C_RED='' C_RESET=''
fi

info()  { echo -e "${C_BLUE}==>${C_RESET} $*"; }
ok()    { echo -e "${C_GREEN}==>${C_RESET} $*"; }
warn()  { echo -e "${C_YELLOW}warning:${C_RESET} $*" >&2; }
error() { echo -e "${C_RED}error:${C_RESET} $*" >&2; }

die() {
  error "$1"
  exit "${2:-1}"
}

# --- cleanup -----------------------------------------------------------------

cleanup() {
  local code=$?
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
  if [[ -n "${STAGING_DIR}" && -d "${STAGING_DIR}" ]]; then
    rm -rf "${STAGING_DIR}"
  fi
  return "${code}"
}

trap cleanup EXIT

# --- dependencies ------------------------------------------------------------

require_cmd() {
  local cmd=$1
  local hint=${2:-}
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    die "Required command not found: ${cmd}${hint:+ (${hint})}"
  fi
}

check_tar_zstd() {
  if tar --help 2>&1 | grep -q -- '--zstd'; then
    TAR_EXTRACT=(tar --zstd -xf)
    return 0
  fi
  if command -v bsdtar >/dev/null 2>&1; then
    TAR_EXTRACT=(bsdtar -xf)
    return 0
  fi
  die "Need GNU tar with zstd support or bsdtar to extract .pkg.tar.zst"
}

# --- architecture ------------------------------------------------------------

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "${machine}" in
    x86_64|amd64)
      echo "x64"
      ;;
    aarch64|arm64)
      echo "arm64"
      ;;
    *)
      die "Unsupported CPU architecture: ${machine} (supported: x86_64, aarch64)"
      ;;
  esac
}

# --- GitHub API (jq or python3) ----------------------------------------------

fetch_latest_json() {
  local json
  json="$(curl -fsSL \
    -H "Accept: application/vnd.github+json" \
    -H "User-Agent: happ-steamdeck-installer/${INSTALLER_VERSION}" \
    "${LATEST_API}")" || die "Failed to fetch latest release from GitHub API"
  echo "${json}"
}

json_get_asset() {
  local json=$1
  local arch=$2
  local field=$3
  local pkg_name="Happ.linux.${arch}.pkg.tar.zst"

  if command -v jq >/dev/null 2>&1; then
    case "${field}" in
      url)
        echo "${json}" | jq -r --arg n "${pkg_name}" \
          '.assets[] | select(.name == $n) | .browser_download_url'
        ;;
      version)
        echo "${json}" | jq -r '.tag_name'
        ;;
    esac
    return 0
  fi

  if command -v python3 >/dev/null 2>&1; then
    local py_tmp
    py_tmp="$(mktemp "${TMPDIR:-/tmp}/happ-json.XXXXXX")"
    printf '%s' "${json}" > "${py_tmp}"
    python3 - "${py_tmp}" "${pkg_name}" "${field}" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
name = sys.argv[2]
field = sys.argv[3]
asset = next((a for a in data.get("assets", []) if a.get("name") == name), None)
if asset is None:
    sys.exit(1)
if field == "url":
    print(asset["browser_download_url"])
elif field == "version":
    print(data["tag_name"])
PY
    local py_status=$?
    rm -f "${py_tmp}"
    return "${py_status}"
  fi

  die "Install jq or python3 to read GitHub release metadata"
}

# --- install steps -----------------------------------------------------------

install_happ_payload() {
  local opt_src="${STAGING_DIR}/opt/happ"

  [[ -d "${opt_src}" ]] || die "Happ application tree not found in package: opt/happ"
  [[ -f "${opt_src}/bin/Happ" ]] || die "Happ binary not found in package: opt/happ/bin/Happ"

  rm -rf "${HAPP_OPT_DIR}"
  mkdir -p "${PREFIX}/opt"
  cp -a "${opt_src}" "${PREFIX}/opt/"

  printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$HAPP_BIN" > "$BIN_DIR/happ"
  chmod +x "${BIN_DIR}/happ"
  ensure_happ_executables
}

ensure_happ_executables() {
  local path
  for path in bin bin/core bin/tun bin/tun2 bin/antifilter; do
    if [[ -d "${HAPP_OPT_DIR}/${path}" ]]; then
      find "${HAPP_OPT_DIR}/${path}" -type f -exec chmod +x {} + 2>/dev/null || true
    fi
  done
}

install_happd_service() {
  local tmp_service

  if ! command -v systemctl >/dev/null 2>&1; then
    warn "systemctl not found; skipping happd (TUN mode may not work)"
    return 0
  fi

  if ! command -v sudo >/dev/null 2>&1; then
    warn "sudo not found; skipping happd (TUN mode may not work)"
    return 0
  fi

  info "Configuring happd system service (sudo — needed for TUN/VPN)..."
  if ! sudo -v; then
    warn "sudo cancelled or failed; skipping happd (use proxy mode in Happ, or re-run installer)"
    return 0
  fi

  sudo systemctl stop happd.service 2>/dev/null || true

  tmp_service="$(mktemp "${TMPDIR:-/tmp}/happd-service.XXXXXX")"
  cat > "${tmp_service}" <<EOF
[Unit]
Description=Happ Process Control Daemon
After=network.target

[Service]
Type=simple
User=root
Group=root
ExecStart=${HAPP_OPT_DIR}/bin/happd
Restart=on-failure
RestartSec=5s
NoNewPrivileges=false
TimeoutStopSec=10s
KillMode=mixed
KillSignal=SIGTERM

[Install]
WantedBy=multi-user.target
EOF

  sudo install -Dm644 "${tmp_service}" "${HAPPD_SERVICE_PATH}" \
    || die "Failed to install ${HAPPD_SERVICE_PATH}"
  rm -f "${tmp_service}"

  sudo systemctl daemon-reload || die "systemctl daemon-reload failed"
  sudo systemctl enable happd.service || warn "systemctl enable happd.service failed"
  if sudo systemctl restart happd.service 2>/dev/null \
    || sudo systemctl start happd.service 2>/dev/null; then
    ok "happd.service is running (TUN / VPN mode)"
  else
    warn "happd.service installed but did not start — run: sudo systemctl status happd"
  fi
}

install_icon() {
  local src=$1
  local size dir
  for size in 48 128 256; do
    dir="${PREFIX}/share/icons/hicolor/${size}x${size}/apps"
    mkdir -p "${dir}"
    install -Dm644 "${src}" "${dir}/happ.png"
  done

  if command -v xdg-icon-resource >/dev/null 2>&1; then
    xdg-icon-resource install --novendor --size 256 "${ICON_DIR}/happ.png" happ 2>/dev/null || true
    xdg-icon-resource forceupdate 2>/dev/null || true
  fi
}

find_desktop_in_staging() {
  local candidate
  for candidate in \
    "${STAGING_DIR}/usr/share/applications/Happ.desktop" \
    "${STAGING_DIR}/usr/share/applications/happ.desktop"; do
    if [[ -f "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  find "${STAGING_DIR}" -type f -path '*/share/applications/*.desktop' \
    \( -iname 'happ.desktop' -o -iname 'Happ.desktop' \) 2>/dev/null | head -n1
}

find_icon_in_staging() {
  local candidate="${STAGING_DIR}/usr/share/icons/hicolor/256x256/apps/happ.png"
  if [[ -f "${candidate}" ]]; then
    echo "${candidate}"
    return 0
  fi
  find "${STAGING_DIR}" -type f -path '*/share/icons/*/apps/happ.png' 2>/dev/null | head -n1
}

desktop_exec() {
  # GIO looks up the executable before expanding %%, and Exec forbids '='
  # in its name. In these cases pass the launcher as a script argument.
  if [[ $BIN_DIR == *[%=]* ]]; then
    printf 'bash '
  fi
  # Quote one Exec argument, then escape backslashes for the desktop entry.
  printf '%s\n' "${BIN_DIR}/happ" |
    sed 's/[\\"`$]/\\&/g; s/\\/\\\\/g; s/%/%%/g; s/^/"/; s/$/"/'
}

write_desktop_entry_fallback() {
  local dest="${APP_DIR}/happ.desktop"
  local exec_line
  exec_line="$(desktop_exec)"

  mkdir -p "${APP_DIR}"
  cat > "${dest}" <<EOF
[Desktop Entry]
Type=Application
Name=Happ
Exec=${exec_line} %f
Icon=happ
Categories=Network;Utility;
Terminal=false
EOF

  if command -v xdg-desktop-menu >/dev/null 2>&1; then
    xdg-desktop-menu install --novendor "${dest}" 2>/dev/null || true
  fi

  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${APP_DIR}" 2>/dev/null || true
  fi
}

install_desktop_entry() {
  local src=$1
  local dest="${APP_DIR}/happ.desktop"
  local exec_line
  # The Exec value is also a sed replacement here.
  exec_line="$(desktop_exec | sed 's/[\\&|]/\\&/g')"

  mkdir -p "${APP_DIR}"
  sed \
    -e "s|^Exec=.*|Exec=${exec_line}|" \
    -e "s|^Icon=.*|Icon=happ|" \
    "${src}" > "${dest}"

  if command -v xdg-desktop-menu >/dev/null 2>&1; then
    xdg-desktop-menu install --novendor "${dest}" 2>/dev/null || true
  fi

  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${APP_DIR}" 2>/dev/null || true
  fi
}

write_marker() {
  local version=$1
  mkdir -p "$(dirname "${MARKER_FILE}")"
  cat > "${MARKER_FILE}" <<EOF
{
  "installer_version": "${INSTALLER_VERSION}",
  "happ_version": "${version}",
  "installed_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "prefix": "${PREFIX}",
  "happ_opt": "${HAPP_OPT_DIR}"
}
EOF
}

main() {
  clear 2>/dev/null || true
  echo -e "${C_BLUE}=== Happ Desktop Installer v${INSTALLER_VERSION} ===${C_RESET}"
  echo

  require_cmd curl
  check_tar_zstd

  local arch pkg_url version archive_name archive_path
  arch="$(detect_arch)"
  archive_name="Happ.linux.${arch}.pkg.tar.zst"

  info "Detecting latest Happ release (${arch})..."
  local latest_json
  latest_json="$(fetch_latest_json)"

  pkg_url="$(json_get_asset "${latest_json}" "${arch}" url)" || true
  version="$(json_get_asset "${latest_json}" "${arch}" version)" || true

  if [[ -z "${pkg_url}" || "${pkg_url}" == "null" ]]; then
    die "Package not found in latest release: ${archive_name}"
  fi

  ok "Latest version: ${version}"

  TMP_DIR="$(mktemp -d "${HOME}/.cache/happ-installer.XXXXXX")"
  STAGING_DIR="${TMP_DIR}/staging"
  archive_path="${TMP_DIR}/${archive_name}"
  mkdir -p "${STAGING_DIR}" "${BIN_DIR}" "${APP_DIR}"

  info "[1/5] Downloading ${archive_name}..."
  curl -fsSL --progress-bar -o "${archive_path}" "${pkg_url}" \
    || die "Download failed"

  info "[2/5] Extracting package..."
  "${TAR_EXTRACT[@]}" "${archive_path}" -C "${STAGING_DIR}"

  local desktop_src icon_src

  desktop_src="$(find_desktop_in_staging || true)"
  icon_src="$(find_icon_in_staging || true)"

  info "[3/5] Installing to ${PREFIX}..."
  install_happ_payload

  info "[4/5] Configuring system daemon..."
  install_happd_service

  if [[ -n "${icon_src}" && -f "${icon_src}" ]]; then
    install_icon "${icon_src}"
  else
    warn "Icon not found in package; launcher may use a generic icon"
  fi

  if [[ -n "${desktop_src}" && -f "${desktop_src}" ]]; then
    install_desktop_entry "${desktop_src}"
  else
    warn "Desktop entry not found in package; creating a minimal launcher"
    write_desktop_entry_fallback
  fi

  write_marker "${version}"

  info "[5/5] Finalizing..."
  ok "Happ ${version} installed successfully"
  echo
  echo "Next steps:"
  echo "  1. Open the application menu and find Happ (often under Internet)."
  echo "  2. Right-click Happ -> Add to Steam."
  echo "  3. Launch Happ from Gaming Mode on Steam Deck."
  echo
  echo "App files: ${PREFIX}  |  TUN daemon: ${HAPPD_SERVICE_PATH}"
  echo
  echo "To remove: curl -fsSL https://raw.githubusercontent.com/DeadFlamingo/happ-steamdeck-installer/main/uninstall.sh | bash"
}

main "$@"
