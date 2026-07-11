#!/usr/bin/env bash
set -euo pipefail

# Calix GP1101X ONT Management Stack — Configuration
# Sets up network interfaces, management VLANs, credentials, and daemon configs.
# Idempotent: re-running updates configs without breaking a working setup.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/configure.log"
CONFIG_DIR="/opt/ont-mgmt"
SECRETS_DIR="${CONFIG_DIR}/secrets"

# Defaults — override via environment or edit here
ONT_MGMT_IFACE="${ONT_MGMT_IFACE:-eth1}"          # NIC connected to ONT mgmt port
ONT_MGMT_IP="${ONT_MGMT_IP:-192.168.1.2/24}"       # Host IP on management subnet
ONT_IP="${ONT_IP:-192.168.1.1}"                     # ONT default management IP
ONT_MGMT_VLAN="${ONT_MGMT_VLAN:-}"                  # Set to e.g. "100" if VLAN tagged
SNMP_COMMUNITY="${SNMP_COMMUNITY:-public}"
ONT_TELNET_USER="${ONT_TELNET_USER:-admin}"
ONT_TELNET_PASS="${ONT_TELNET_PASS:-admin}"
GENIEACS_ACS_PORT="${GENIEACS_ACS_PORT:-7547}"
GENIEACS_NBI_PORT="${GENIEACS_NBI_PORT:-7557}"
GENIEACS_UI_PORT="${GENIEACS_UI_PORT:-3000}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }
die() { log "FATAL: $*"; exit 1; }

check_root() {
    [[ $EUID -eq 0 ]] || die "Must run as root"
}

configure_management_interface() {
    log "Configuring management interface: $ONT_MGMT_IFACE"

    # Verify interface exists
    if ! ip link show "$ONT_MGMT_IFACE" &>/dev/null; then
        die "Interface $ONT_MGMT_IFACE does not exist. Available interfaces: $(ls /sys/class/net/ | tr '\n' ' ')"
    fi

    local TARGET_IFACE="$ONT_MGMT_IFACE"

    # If VLAN is specified, create VLAN sub-interface
    if [[ -n "$ONT_MGMT_VLAN" ]]; then
        TARGET_IFACE="${ONT_MGMT_IFACE}.${ONT_MGMT_VLAN}"
        log "Creating VLAN interface: $TARGET_IFACE"

        ip link set "$ONT_MGMT_IFACE" up
        if ! ip link show "$TARGET_IFACE" &>/dev/null; then
            ip link add link "$ONT_MGMT_IFACE" name "$TARGET_IFACE" type vlan id "$ONT_MGMT_VLAN"
        fi
    fi

    # Bring up and assign IP
    ip link set "$TARGET_IFACE" up
    if ! ip addr show "$TARGET_IFACE" | grep -q "${ONT_MGMT_IP%%/*}"; then
        ip addr flush dev "$TARGET_IFACE" 2>/dev/null || true
        ip addr add "$ONT_MGMT_IP" dev "$TARGET_IFACE"
    fi

    log "Interface $TARGET_IFACE configured with $ONT_MGMT_IP"

    # Write netplan config for persistence (Ubuntu) or interfaces.d (Debian)
    if command -v netplan &>/dev/null; then
        local NETPLAN_FILE="/etc/netplan/90-ont-mgmt.yaml"
        cat > "$NETPLAN_FILE" <<YAML
network:
  version: 2
  ethernets:
    ${ONT_MGMT_IFACE}:
      dhcp4: false
      addresses:
        - ${ONT_MGMT_IP}
YAML
        if [[ -n "$ONT_MGMT_VLAN" ]]; then
            cat >> "$NETPLAN_FILE" <<YAML
  vlans:
    ${TARGET_IFACE}:
      id: ${ONT_MGMT_VLAN}
      link: ${ONT_MGMT_IFACE}
      addresses:
        - ${ONT_MGMT_IP}
YAML
        fi
        log "Wrote persistent netplan config: $NETPLAN_FILE"
    else
        local IFACE_FILE="/etc/network/interfaces.d/ont-mgmt"
        cat > "$IFACE_FILE" <<EOF
auto ${TARGET_IFACE}
iface ${TARGET_IFACE} inet static
    address ${ONT_MGMT_IP%%/*}
    netmask 255.255.255.0
EOF
        if [[ -n "$ONT_MGMT_VLAN" ]]; then
            echo "    vlan-raw-device ${ONT_MGMT_IFACE}" >> "$IFACE_FILE"
        fi
        log "Wrote persistent interface config: $IFACE_FILE"
    fi
}

configure_secrets() {
    log "Setting up credentials store..."

    mkdir -p "$SECRETS_DIR"
    chmod 700 "$SECRETS_DIR"

    # ONT credentials file
    cat > "${SECRETS_DIR}/ont-credentials.env" <<EOF
ONT_IP=${ONT_IP}
ONT_TELNET_USER=${ONT_TELNET_USER}
ONT_TELNET_PASS=${ONT_TELNET_PASS}
SNMP_COMMUNITY=${SNMP_COMMUNITY}
EOF
    chmod 600 "${SECRETS_DIR}/ont-credentials.env"

    # SNMP v3 credentials (template — user fills in)
    if [[ ! -f "${SECRETS_DIR}/snmpv3.env" ]]; then
        cat > "${SECRETS_DIR}/snmpv3.env" <<EOF
# Fill these in if ONT supports SNMPv3
SNMPV3_USER=ontadmin
SNMPV3_AUTH_PROTO=SHA
SNMPV3_AUTH_PASS=changeme123
SNMPV3_PRIV_PROTO=AES
SNMPV3_PRIV_PASS=changeme456
EOF
        chmod 600 "${SECRETS_DIR}/snmpv3.env"
    fi

    log "Credentials stored in ${SECRETS_DIR}/ (mode 600)"
}

configure_snmp_trapd() {
    log "Configuring SNMP trap receiver..."

    cat > /etc/snmp/snmptrapd.conf <<EOF
# Accept traps from the ONT management subnet
authCommunity log,execute,net ${SNMP_COMMUNITY}
disableAuthorization yes

# Log traps to file
[snmptrapd]
doNotLogTraps no
logOption f /var/log/snmptrapd.log
EOF

    # Create systemd override for trap daemon
    mkdir -p /etc/systemd/system/snmptrapd.service.d
    cat > /etc/systemd/system/snmptrapd.service.d/override.conf <<EOF
[Service]
ExecStart=
ExecStart=/usr/sbin/snmptrapd -f -Lo -c /etc/snmp/snmptrapd.conf
EOF

    systemctl daemon-reload
    systemctl enable snmptrapd 2>/dev/null || true

    log "SNMP trap receiver configured."
}

configure_genieacs() {
    log "Configuring GenieACS services..."

    mkdir -p /opt/genieacs/ext
    mkdir -p /var/log/genieacs

    # GenieACS environment config
    cat > "${CONFIG_DIR}/genieacs.env" <<EOF
GENIEACS_CWMP_ACCESS_LOG_FILE=/var/log/genieacs/cwmp-access.log
GENIEACS_NBI_ACCESS_LOG_FILE=/var/log/genieacs/nbi-access.log
GENIEACS_FS_ACCESS_LOG_FILE=/var/log/genieacs/fs-access.log
GENIEACS_UI_ACCESS_LOG_FILE=/var/log/genieacs/ui-access.log
GENIEACS_DEBUG_FILE=/var/log/genieacs/debug.log
GENIEACS_EXT_DIR=/opt/genieacs/ext
GENIEACS_CWMP_PORT=${GENIEACS_ACS_PORT}
GENIEACS_NBI_PORT=${GENIEACS_NBI_PORT}
GENIEACS_FS_PORT=7567
GENIEACS_UI_PORT=${GENIEACS_UI_PORT}
GENIEACS_MONGODB_CONNECTION_URL=mongodb://127.0.0.1/genieacs
EOF

    # systemd service units for each GenieACS component
    for svc in cwmp nbi fs ui; do
        cat > "/etc/systemd/system/genieacs-${svc}.service" <<EOF
[Unit]
Description=GenieACS ${svc}
After=network.target mongodb.service mongod.service

[Service]
User=genieacs
EnvironmentFile=${CONFIG_DIR}/genieacs.env
ExecStart=$(which genieacs-${svc})
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    done

    systemctl daemon-reload
    for svc in cwmp nbi fs ui; do
        systemctl enable "genieacs-${svc}" 2>/dev/null || true
    done

    log "GenieACS configured (ACS on port $GENIEACS_ACS_PORT, UI on port $GENIEACS_UI_PORT)"
    log "  → Point ONT TR-069 ACS URL to: http://<host-ip>:${GENIEACS_ACS_PORT}"
}

configure_packet_capture() {
    log "Setting up OMCI/GPON capture profiles..."

    mkdir -p "${CONFIG_DIR}/captures"

    # tshark capture script for OMCI analysis
    cat > "${CONFIG_DIR}/capture-omci.sh" <<'CAPTURE'
#!/usr/bin/env bash
# Capture and decode OMCI frames on the management interface
# Usage: capture-omci.sh [interface] [duration_seconds]
IFACE="${1:-eth1}"
DURATION="${2:-60}"
OUTFILE="/opt/ont-mgmt/captures/omci-$(date +%Y%m%d-%H%M%S).pcap"

echo "Capturing on $IFACE for ${DURATION}s → $OUTFILE"
timeout "$DURATION" tshark -i "$IFACE" \
    -f "ether proto 0x88a8 or ether proto 0x8100 or port 162" \
    -w "$OUTFILE" 2>/dev/null

echo "Capture saved. Decode with:"
echo "  tshark -r $OUTFILE -V -Y omci"
CAPTURE
    chmod +x "${CONFIG_DIR}/capture-omci.sh"

    log "Capture profiles created."
}

configure_cli_automation() {
    log "Setting up CLI automation templates..."

    mkdir -p "${CONFIG_DIR}/scripts"

    # Expect script template for Telnet to GP1101X
    cat > "${CONFIG_DIR}/scripts/ont-telnet.exp" <<'EXPECT'
#!/usr/bin/expect -f
# Telnet into Calix GP1101X and run a command
# Usage: ont-telnet.exp <command>

set timeout 10
set ont_ip [exec bash -c {source /opt/ont-mgmt/secrets/ont-credentials.env && echo $ONT_IP}]
set username [exec bash -c {source /opt/ont-mgmt/secrets/ont-credentials.env && echo $ONT_TELNET_USER}]
set password [exec bash -c {source /opt/ont-mgmt/secrets/ont-credentials.env && echo $ONT_TELNET_PASS}]
set command [lindex $argv 0]

if {$command eq ""} {
    set command "show system"
}

spawn telnet $ont_ip
expect {
    "login:" { send "$username\r" }
    "Username:" { send "$username\r" }
    timeout { puts "ERROR: Connection timeout"; exit 1 }
}
expect {
    "Password:" { send "$password\r" }
    "password:" { send "$password\r" }
    timeout { puts "ERROR: No password prompt"; exit 1 }
}
expect {
    "#" { }
    ">" { }
    timeout { puts "ERROR: Login failed"; exit 1 }
}
send "$command\r"
expect {
    "#" { }
    ">" { }
    timeout { }
}
send "exit\r"
expect eof
EXPECT
    chmod +x "${CONFIG_DIR}/scripts/ont-telnet.exp"

    # Python SNMP query wrapper
    cat > "${CONFIG_DIR}/scripts/ont_snmp.py" <<'PYTHON'
#!/opt/ont-mgmt/venv/bin/python3
"""SNMP query utility for Calix GP1101X ONT."""
import os
import sys
from pathlib import Path

# Load credentials
env_file = Path("/opt/ont-mgmt/secrets/ont-credentials.env")
creds = {}
if env_file.exists():
    for line in env_file.read_text().splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1)
            creds[k] = v

ONT_IP = creds.get("ONT_IP", "192.168.1.1")
COMMUNITY = creds.get("SNMP_COMMUNITY", "public")


def snmp_walk(oid=".1.3.6.1.2.1.1"):
    """Walk an OID subtree on the ONT."""
    from pysnmp.hlapi import (
        SnmpEngine, CommunityData, UdpTransportTarget,
        ContextData, ObjectType, ObjectIdentity, nextCmd
    )

    engine = SnmpEngine()
    results = []

    for errorIndication, errorStatus, errorIndex, varBinds in nextCmd(
        engine,
        CommunityData(COMMUNITY),
        UdpTransportTarget((ONT_IP, 161), timeout=5, retries=2),
        ContextData(),
        ObjectType(ObjectIdentity(oid)),
        lexicographicMode=False
    ):
        if errorIndication:
            print(f"SNMP Error: {errorIndication}", file=sys.stderr)
            break
        if errorStatus:
            print(f"SNMP Status Error: {errorStatus.prettyPrint()}", file=sys.stderr)
            break
        for varBind in varBinds:
            oid_str = str(varBind[0])
            val_str = str(varBind[1])
            results.append((oid_str, val_str))
            print(f"{oid_str} = {val_str}")

    return results


def snmp_get(oid):
    """Get a single OID value."""
    from pysnmp.hlapi import (
        SnmpEngine, CommunityData, UdpTransportTarget,
        ContextData, ObjectType, ObjectIdentity, getCmd
    )

    errorIndication, errorStatus, errorIndex, varBinds = next(getCmd(
        SnmpEngine(),
        CommunityData(COMMUNITY),
        UdpTransportTarget((ONT_IP, 161), timeout=5, retries=2),
        ContextData(),
        ObjectType(ObjectIdentity(oid))
    ))

    if errorIndication:
        print(f"Error: {errorIndication}", file=sys.stderr)
        return None
    if errorStatus:
        print(f"Error: {errorStatus.prettyPrint()}", file=sys.stderr)
        return None

    for varBind in varBinds:
        print(f"{varBind[0]} = {varBind[1]}")
        return str(varBind[1])


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: ont_snmp.py <walk|get> <oid>")
        print("Examples:")
        print("  ont_snmp.py walk .1.3.6.1.2.1.1          # System MIB")
        print("  ont_snmp.py walk .1.3.6.1.4.1.6321       # Calix enterprise MIB")
        print("  ont_snmp.py get .1.3.6.1.2.1.1.1.0       # sysDescr")
        sys.exit(1)

    action = sys.argv[1]
    oid = sys.argv[2] if len(sys.argv) > 2 else ".1.3.6.1.2.1.1"

    if action == "walk":
        snmp_walk(oid)
    elif action == "get":
        snmp_get(oid)
    else:
        print(f"Unknown action: {action}")
        sys.exit(1)
PYTHON
    chmod +x "${CONFIG_DIR}/scripts/ont_snmp.py"

    log "CLI automation templates created in ${CONFIG_DIR}/scripts/"
}

print_summary() {
    log ""
    log "========================================="
    log " CONFIGURATION COMPLETE"
    log "========================================="
    log ""
    log "Network:"
    log "  Interface: $ONT_MGMT_IFACE → $ONT_MGMT_IP"
    log "  ONT expected at: $ONT_IP"
    [[ -n "$ONT_MGMT_VLAN" ]] && log "  VLAN: $ONT_MGMT_VLAN"
    log ""
    log "Services:"
    log "  SNMP trap receiver: snmptrapd (port 162)"
    log "  GenieACS CWMP:      port $GENIEACS_ACS_PORT"
    log "  GenieACS UI:        port $GENIEACS_UI_PORT"
    log ""
    log "Tools:"
    log "  ${CONFIG_DIR}/scripts/ont-telnet.exp <command>"
    log "  ${CONFIG_DIR}/scripts/ont_snmp.py walk <oid>"
    log "  ${CONFIG_DIR}/capture-omci.sh [iface] [seconds]"
    log ""
    log "Secrets: ${SECRETS_DIR}/ (edit credentials there)"
    log ""
    log "Next step: run 03-test.sh to verify connectivity"
    log ""
}

main() {
    check_root
    configure_management_interface
    configure_secrets
    configure_snmp_trapd
    configure_genieacs
    configure_packet_capture
    configure_cli_automation
    print_summary
}

main "$@"
