#!/usr/bin/env bash
set -euo pipefail

# Calix GP1101X ONT Management Stack — Dependency Installer
# Targets: Ubuntu 20.04+, Debian 11+
# Idempotent: safe to re-run on an already-configured system

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/install.log"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }
die() { log "FATAL: $*"; exit 1; }

check_root() {
    if [[ $EUID -ne 0 ]]; then
        die "This script must be run as root (use sudo)"
    fi
}

detect_os() {
    if [[ ! -f /etc/os-release ]]; then
        die "Cannot detect OS — /etc/os-release missing"
    fi
    . /etc/os-release
    case "$ID" in
        ubuntu|debian) log "Detected OS: $PRETTY_NAME" ;;
        *) die "Unsupported OS: $ID. This script targets Ubuntu/Debian only." ;;
    esac

    ARCH=$(dpkg --print-architecture)
    log "Architecture: $ARCH"
}

install_base_packages() {
    log "Installing base system packages..."
    apt-get update -qq
    apt-get install -y --no-install-recommends \
        curl \
        wget \
        gnupg2 \
        ca-certificates \
        apt-transport-https \
        software-properties-common \
        build-essential \
        git \
        jq \
        unzip \
        lsb-release

    log "Base packages installed."
}

install_networking_tools() {
    log "Installing networking tools..."
    apt-get install -y --no-install-recommends \
        net-tools \
        iproute2 \
        vlan \
        bridge-utils \
        ethtool \
        tcpdump \
        nmap \
        iperf3 \
        traceroute \
        dnsutils

    # Enable 8021q VLAN kernel module
    modprobe 8021q 2>/dev/null || true
    if ! grep -q "^8021q" /etc/modules 2>/dev/null; then
        echo "8021q" >> /etc/modules
    fi

    log "Networking tools installed. 8021q module loaded."
}

install_snmp() {
    log "Installing SNMP suite..."
    apt-get install -y --no-install-recommends \
        snmp \
        snmpd \
        snmp-mibs-downloader \
        libsnmp-dev

    # Enable MIB loading (disabled by default on Debian/Ubuntu)
    if [[ -f /etc/snmp/snmp.conf ]]; then
        sed -i 's/^mibs :$/# mibs :/' /etc/snmp/snmp.conf
    fi

    # Download standard MIBs
    download-mibs 2>/dev/null || true

    # Validate
    snmpget --version 2>&1 | head -1 | tee -a "$LOG_FILE"
    log "SNMP suite installed."
}

install_python_stack() {
    log "Installing Python 3 and libraries..."
    apt-get install -y --no-install-recommends \
        python3 \
        python3-pip \
        python3-venv \
        python3-dev

    # Create a dedicated virtualenv for ONT tools
    local VENV_DIR="/opt/ont-mgmt/venv"
    if [[ ! -d "$VENV_DIR" ]]; then
        python3 -m venv "$VENV_DIR"
    fi

    "$VENV_DIR/bin/pip" install --upgrade pip setuptools wheel

    "$VENV_DIR/bin/pip" install \
        pysnmp \
        paramiko \
        scapy \
        pexpect \
        requests \
        jinja2 \
        pyyaml \
        cryptography

    # Validate
    "$VENV_DIR/bin/python" -c "import pysnmp, paramiko, scapy, pexpect; print('Python libraries OK')"
    log "Python stack installed at $VENV_DIR"
}

install_expect() {
    log "Installing expect (TCL)..."
    apt-get install -y --no-install-recommends expect
    expect -v 2>&1 | tee -a "$LOG_FILE"
    log "expect installed."
}

install_wireshark() {
    log "Installing tshark/wireshark (non-interactive)..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        tshark \
        wireshark-common

    # Allow non-root capture
    setcap cap_net_raw,cap_net_admin+eip "$(which dumpcap)" 2>/dev/null || true

    tshark --version 2>&1 | head -1 | tee -a "$LOG_FILE"
    log "tshark installed."
}

install_genieacs() {
    log "Installing GenieACS (TR-069 ACS server)..."

    # Install Node.js LTS if not present
    if ! command -v node &>/dev/null; then
        log "Installing Node.js LTS..."
        curl -fsSL https://deb.nodesource.com/setup_lts.x | bash -
        apt-get install -y nodejs
    fi
    node --version | tee -a "$LOG_FILE"

    # Install MongoDB (required by GenieACS)
    if ! command -v mongod &>/dev/null; then
        log "Installing MongoDB..."
        curl -fsSL https://www.mongodb.org/static/pgp/server-7.0.asc | \
            gpg --dearmor -o /usr/share/keyrings/mongodb-server-7.0.gpg 2>/dev/null
        echo "deb [signed-by=/usr/share/keyrings/mongodb-server-7.0.gpg] https://repo.mongodb.org/apt/ubuntu $(lsb_release -cs)/mongodb-org/7.0 multiverse" \
            > /etc/apt/sources.list.d/mongodb-org-7.0.list
        apt-get update -qq
        apt-get install -y mongodb-org || {
            log "WARN: MongoDB repo install failed; trying community package..."
            apt-get install -y mongodb || die "Cannot install MongoDB"
        }
    fi

    # Install GenieACS
    if ! command -v genieacs-cwmp &>/dev/null; then
        npm install -g genieacs
    fi

    # Create GenieACS system user
    if ! id -u genieacs &>/dev/null; then
        useradd --system --no-create-home --shell /bin/false genieacs
    fi

    # Create data directories
    mkdir -p /opt/genieacs/ext
    chown -R genieacs:genieacs /opt/genieacs

    log "GenieACS installed."
}

install_binwalk() {
    log "Installing binwalk (firmware analysis)..."
    apt-get install -y --no-install-recommends \
        binwalk \
        squashfs-tools \
        mtd-utils \
        cramfsprogs 2>/dev/null || apt-get install -y binwalk squashfs-tools

    binwalk --help 2>&1 | head -1 | tee -a "$LOG_FILE"
    log "binwalk installed."
}

print_summary() {
    log ""
    log "========================================="
    log " INSTALLATION COMPLETE"
    log "========================================="
    log ""
    log "Installed components:"
    log "  • net-snmp (snmpwalk, snmpget, snmptrap)"
    log "  • Python 3 + pysnmp/paramiko/scapy/pexpect (/opt/ont-mgmt/venv)"
    log "  • expect (TCL-based CLI automation)"
    log "  • tshark/wireshark (packet capture & OMCI dissection)"
    log "  • GenieACS (TR-069 ACS — cwmp, nbi, fs, ui)"
    log "  • nmap, tcpdump, iproute2, vlan tools"
    log "  • binwalk (firmware extraction)"
    log "  • 8021q VLAN kernel module"
    log ""
    log "Next step: run 02-configure.sh to set up interfaces and daemons"
    log ""
}

main() {
    check_root
    detect_os
    install_base_packages
    install_networking_tools
    install_snmp
    install_python_stack
    install_expect
    install_wireshark
    install_genieacs
    install_binwalk
    print_summary
}

main "$@"
