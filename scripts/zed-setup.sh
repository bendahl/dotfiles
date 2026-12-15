#!/usr/bin/env bash

set -euo pipefail

readonly REPO="zed-industries/zed"
readonly API_URL="https://api.github.com/repos/${REPO}/releases/latest"

readonly CONFIG_DIR="${HOME}/.config/zed"
readonly CONFIG_FILE="${CONFIG_DIR}/settings.json"
readonly KEYMAP_FILE="${CONFIG_DIR}/keymap.json"
readonly INSTALL_DIR="${HOME}/.local/zed.app"
readonly BIN_DIR="${HOME}/.local/bin"
readonly BIN_LINK="${BIN_DIR}/zed"

log() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
}

die() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

# Check operating system and privileges.
[[ "$(uname -s)" == "Linux" ]] \
    || die "This script only supports Linux."

[[ "${EUID}" -ne 0 ]] \
    || die "Do not run this script as root."

# Check required dependencies.
log "Checking dependencies..."

for cmd in curl jq tar mktemp mkdir rm mv ln uname; do
    command -v "${cmd}" >/dev/null 2>&1 \
        || die "Missing dependency: ${cmd}"
done

# Determine CPU architecture.
case "$(uname -m)" in
    x86_64)
        ARCH="x86_64"
        ;;
    aarch64|arm64)
        ARCH="aarch64"
        ;;
    *)
        die "Unsupported architecture: $(uname -m)"
        ;;
esac

readonly ASSET="zed-linux-${ARCH}.tar.gz"

log "Detected architecture: ${ARCH}"

# Create the configuration only if it does not exist.
log "Checking Zed configuration..."

if [[ -e "${CONFIG_FILE}" || -L "${CONFIG_FILE}" ]]; then
    log "Existing configuration found. Leaving it untouched."
else
    log "Creating privacy-conscious default configuration..."

    mkdir -p -- "${CONFIG_DIR}"

    (
        umask 077
        set -o noclobber

        cat > "${CONFIG_FILE}" <<'EOF'
{
  "base_keymap": "JetBrains",
  "disable_ai": true,
  "telemetry": {
    "diagnostics": false,
    "metrics": false
  },
  "project_panel": {
    "dock": "left"
  },
  "git_panel": {
    "dock": "left"
  }
}
EOF
    )

    log "Configuration created: ${CONFIG_FILE}"
fi

if [[ -e "${KEYMAP_FILE}" || -L "${KEYMAP_FILE}" ]]; then
    log "Existing keymap found. Leaving it untouched."
else
    log "Creating default configuration..."

    mkdir -p -- "${CONFIG_DIR}"

    (
        umask 077
        set -o noclobber

        cat > "${KEYMAP_FILE}" <<'EOF'
[
    {
    "context": "Editor",
    "bindings": {
        "ctrl-alt-up": [
        "editor::AddSelectionAbove",
        { "skip_soft_wrap": true }
        ],
        "ctrl-alt-down": [
        "editor::AddSelectionBelow",
        { "skip_soft_wrap": true }
        ]
      }
    }
]
EOF
    )

    log "Keymap created: ${KEYMAP_FILE}"
fi

# Configure curl to fail on HTTP errors and require HTTPS.
CURL_OPTS=(
    --fail
    --silent
    --show-error
    --location
    --proto '=https'
    --proto-redir '=https'
    --tlsv1.2
    --retry 3
    --connect-timeout 15
)

# Resolve the latest stable release.
log "Querying GitHub for the latest stable Zed release..."

RELEASE_JSON="$(
    curl "${CURL_OPTS[@]}" \
        --header "Accept: application/vnd.github+json" \
        "${API_URL}"
)"

VERSION="$(
    jq -er '
        select(.draft == false and .prerelease == false)
        | .tag_name
    ' <<< "${RELEASE_JSON}"
)"

DOWNLOAD_URL="$(
    jq -er --arg asset "${ASSET}" '
        .assets[]
        | select(.name == $asset)
        | .browser_download_url
    ' <<< "${RELEASE_JSON}"
)"

# Ensure the download URL belongs to the official repository.
EXPECTED_URL="https://github.com/${REPO}/releases/download/${VERSION}/${ASSET}"

[[ "${DOWNLOAD_URL}" == "${EXPECTED_URL}" ]] \
    || die "Unexpected release download URL."

log "Latest stable release: ${VERSION}"

# Create a temporary staging directory on the same filesystem
# as the installation directory.
mkdir -p -- "${HOME}/.local" "${BIN_DIR}"

TMP_DIR="$(mktemp -d "${HOME}/.local/.zed-install.XXXXXXXX")"

readonly TMP_DIR
readonly TARBALL="${TMP_DIR}/${ASSET}"
readonly BACKUP_DIR="${TMP_DIR}/previous-zed.app"

cleanup() {
    local status=$?

    trap - EXIT

    # Restore the previous installation if replacement failed.
    if [[ -e "${BACKUP_DIR}" || -L "${BACKUP_DIR}" ]]; then
        if (( status != 0 )); then
            warn "Installation failed. Restoring previous version..."

            if ! rm -rf -- "${INSTALL_DIR}" \
                || ! mv -T -- "${BACKUP_DIR}" "${INSTALL_DIR}"; then
                warn "Rollback failed. Backup retained at ${BACKUP_DIR}"
                exit 1
            fi
        fi
    fi

    log "Removing temporary installation artifacts..."
    rm -rf -- "${TMP_DIR}"

    if (( status != 0 )); then
        warn "Installation did not complete successfully."
    fi

    exit "${status}"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Download the release archive.
log "Downloading ${ASSET}..."

curl "${CURL_OPTS[@]}" \
    --output "${TARBALL}" \
    "${DOWNLOAD_URL}"

# Verify the SHA-256 digest if GitHub provides one.
DIGEST="$(
    jq -r --arg asset "${ASSET}" '
        .assets[]
        | select(.name == $asset)
        | .digest // empty
    ' <<< "${RELEASE_JSON}"
)"

if [[ "${DIGEST}" =~ ^sha256:[a-fA-F0-9]{64}$ ]]; then
    log "Verifying SHA-256 checksum..."

    command -v sha256sum >/dev/null 2>&1 \
        || die "Missing dependency: sha256sum"

    printf '%s  %s\n' "${DIGEST#sha256:}" "${TARBALL}" \
        | sha256sum --check --status \
        || die "SHA-256 checksum verification failed."

    log "Checksum verification successful."
else
    warn "No SHA-256 digest provided by GitHub."
    warn "Continuing without checksum verification."
fi

# Extract the application bundle.
log "Extracting release archive..."

tar --extract \
    --gzip \
    --file "${TARBALL}" \
    --directory "${TMP_DIR}" \
    --no-same-owner \
    --no-same-permissions

[[ -x "${TMP_DIR}/zed.app/bin/zed" ]] \
    || die "Expected Zed executable not found in archive."

# Preserve the previous installation until replacement succeeds.
if [[ -e "${INSTALL_DIR}" || -L "${INSTALL_DIR}" ]]; then
    log "Backing up existing Zed installation..."

    mv -T -- "${INSTALL_DIR}" "${BACKUP_DIR}"
fi

# Install the new application bundle.
log "Installing Zed ${VERSION}..."

mv -T -- "${TMP_DIR}/zed.app" "${INSTALL_DIR}"

# Create or replace the executable symlink.
log "Creating executable symlink..."

ln -sfnT -- "${INSTALL_DIR}/bin/zed" "${BIN_LINK}"

# Check whether the binary directory is on PATH.
case ":${PATH}:" in
    *":${BIN_DIR}:"*)
        ;;
    *)
        warn "${BIN_DIR} is not on your PATH."
        warn 'Consider adding: export PATH="$HOME/.local/bin:$PATH"'
        ;;
esac

log "Successfully installed Zed ${VERSION}."
log "Executable: ${BIN_LINK}"
log "Configuration: ${CONFIG_FILE}"
