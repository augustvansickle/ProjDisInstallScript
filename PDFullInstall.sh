#!/usr/bin/env bash
#
# install-pd-tools.sh
# Automated ProjectDiscovery toolchain install for Ubuntu / Debian.
# Based on a working run; fixes naabu libpcap failure and massdns/shuffledns gap.
#
# Usage:   sudo ./install-pd-tools.sh
# Re-run:  safe — idempotent (pdtm -update-all will refresh existing tools)
#
set -euo pipefail

GO_VERSION="1.23.4"
GO_TARBALL="go${GO_VERSION}.linux-amd64.tar.gz"
GO_URL="https://go.dev/dl/${GO_TARBALL}"

# Determine target user's home (handles sudo correctly)
TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
SHELL_RC="${TARGET_HOME}/.bashrc"
[[ -f "${TARGET_HOME}/.zshrc" ]] && SHELL_RC="${TARGET_HOME}/.zshrc"

log()  { echo -e "\033[1;34m[*]\033[0m $*"; }
ok()   { echo -e "\033[1;32m[+]\033[0m $*"; }
warn() { echo -e "\033[1;33m[!]\033[0m $*"; }

# ---------- 1. System prereqs ----------
log "Installing system prerequisites (build tools, libpcap for naabu)..."
apt-get update -qq
apt-get install -y -qq \
    build-essential git curl wget \
    libpcap-dev \
    nmap

# ---------- 2. Go ----------
if ! command -v go >/dev/null 2>&1 || [[ "$(go version 2>/dev/null)" != *"${GO_VERSION}"* ]]; then
    log "Installing Go ${GO_VERSION}..."
    cd /tmp
    wget -q "${GO_URL}"
    rm -rf /usr/local/go
    tar -C /usr/local -xzf "${GO_TARBALL}"
    rm -f "${GO_TARBALL}"
    ok "Go installed to /usr/local/go"
else
    ok "Go already installed: $(go version)"
fi

# ---------- 3. PATH setup (idempotent, PREPENDED so PD tools win collisions) ----------
# NOTE: Ubuntu ships a Python `httpx` in /usr/bin that shadows PD httpx.
# We prepend the PD dirs so PD binaries take precedence, and add an explicit
# `httpx-pd` alias as a belt-and-suspenders guarantee.
PATH_LINE='export PATH='"${TARGET_HOME}"'/.pdtm/go/bin:'"${TARGET_HOME}"'/go/bin:/usr/local/go/bin:$PATH'
ALIAS_LINE='alias httpx-pd='"'${TARGET_HOME}/.pdtm/go/bin/httpx'"
if ! grep -qF "/.pdtm/go/bin" "${SHELL_RC}" 2>/dev/null; then
    log "Prepending Go + pdtm bin dirs to ${SHELL_RC}..."
    echo "" >> "${SHELL_RC}"
    echo "# ProjectDiscovery toolchain (prepended so PD httpx wins over /usr/bin/httpx)" >> "${SHELL_RC}"
    echo "${PATH_LINE}" >> "${SHELL_RC}"
    echo "${ALIAS_LINE}" >> "${SHELL_RC}"
    ok "PATH + httpx-pd alias added"
else
    ok "PATH already configured in ${SHELL_RC}"
fi

# Remove the old appended PATH line from the previous script version if present
sed -i '\|^export PATH=\$PATH:/usr/local/go/bin:.*\.pdtm/go/bin$|d' "${SHELL_RC}" 2>/dev/null || true

# Remove Ubuntu's python3-httpx to eliminate any PATH collision with PD httpx
log "Removing python3-httpx to prevent collision with PD httpx..."
apt remove -y python3-httpx 2>/dev/null || true

# Export for current script session (prepended)
export PATH="${TARGET_HOME}/.pdtm/go/bin:${TARGET_HOME}/go/bin:/usr/local/go/bin:$PATH"

# ---------- 4. massdns (needed by shuffledns) ----------
if ! command -v massdns >/dev/null 2>&1; then
    log "Building massdns from source..."
    cd /tmp
    rm -rf massdns
    git clone -q https://github.com/blechschmidt/massdns.git
    cd massdns
    make -s
    install -m 0755 bin/massdns /usr/local/bin/massdns
    cd /tmp && rm -rf massdns
    ok "massdns installed to /usr/local/bin/massdns"
else
    ok "massdns already present"
fi

# ---------- 5. pdtm + all tools ----------
log "Installing pdtm (ProjectDiscovery Tool Manager)..."
sudo -u "${TARGET_USER}" -H bash -c "
    export PATH=\$PATH:/usr/local/go/bin:${TARGET_HOME}/go/bin:${TARGET_HOME}/.pdtm/go/bin
    go install -v github.com/projectdiscovery/pdtm/cmd/pdtm@latest
"

log "Installing all ProjectDiscovery tools via pdtm..."
sudo -u "${TARGET_USER}" -H bash -c "
    export PATH=\$PATH:/usr/local/go/bin:${TARGET_HOME}/go/bin:${TARGET_HOME}/.pdtm/go/bin
    pdtm -install-all
"

# ---------- 6. naabu raw-socket capability (skip sudo for SYN scans) ----------
NAABU_BIN="${TARGET_HOME}/.pdtm/go/bin/naabu"
if [[ -x "${NAABU_BIN}" ]]; then
    log "Granting raw-socket capabilities to naabu..."
    setcap cap_net_raw,cap_net_admin=eip "${NAABU_BIN}" || warn "setcap failed (non-fatal)"
    ok "naabu can now run SYN scans without sudo"
else
    warn "naabu binary not found at ${NAABU_BIN} — check pdtm output above"
fi

# ---------- 7. Nuclei templates ----------
log "Updating nuclei templates..."
sudo -u "${TARGET_USER}" -H bash -c "
    export PATH=\$PATH:/usr/local/go/bin:${TARGET_HOME}/go/bin:${TARGET_HOME}/.pdtm/go/bin
    nuclei -update-templates -silent
" || warn "nuclei template update failed (non-fatal)"

# ---------- 8. Sanity check ----------
log "Verifying install (checking which binary wins on PATH)..."
sudo -u "${TARGET_USER}" -H bash -c "
    export PATH=${TARGET_HOME}/.pdtm/go/bin:${TARGET_HOME}/go/bin:/usr/local/go/bin:\$PATH
    for t in subfinder httpx nuclei naabu katana dnsx tlsx uncover chaos asnmap mapcidr shuffledns; do
        resolved=\$(command -v \$t 2>/dev/null || echo 'NOT FOUND')
        if [[ \"\$resolved\" == *\"/.pdtm/go/bin/\"* ]]; then
            printf '  \033[1;32m[+]\033[0m %-12s %s\n' \"\$t\" \"\$resolved\"
        elif [[ \"\$resolved\" == 'NOT FOUND' ]]; then
            printf '  \033[1;33m[!]\033[0m %-12s NOT FOUND\n' \"\$t\"
        else
            printf '  \033[1;31m[-]\033[0m %-12s WRONG BINARY: %s (expected ~/.pdtm/go/bin/)\n' \"\$t\" \"\$resolved\"
        fi
    done
"

ok "Done."
echo ""
warn "Open a new shell or run:  source ${SHELL_RC}"
echo ""
echo "Smoke test:"
echo "  echo example.com | subfinder -silent | httpx -silent | nuclei -silent -severity medium,high,critical"
