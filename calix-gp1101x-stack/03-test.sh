#!/usr/bin/env bash
set -euo pipefail

# Calix GP1101X ONT Management Stack — Connectivity Test
# Validates the full stack by probing the ONT via each configured protocol.
# Exit 0 = all critical tests pass. Non-zero = something failed.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="/opt/ont-mgmt"
SECRETS_DIR="${CONFIG_DIR}/secrets"

# Load credentials
if [[ -f "${SECRETS_DIR}/ont-credentials.env" ]]; then
    set -a
    source "${SECRETS_DIR}/ont-credentials.env"
    set +a
else
    echo "ERROR: Credentials file not found. Run 02-configure.sh first."
    exit 1
fi

PASS=0
FAIL=0
WARN=0

pass() { echo "  [PASS] $*"; ((PASS++)); }
fail() { echo "  [FAIL] $*"; ((FAIL++)); }
warn() { echo "  [WARN] $*"; ((WARN++)); }

section() { echo ""; echo "=== $* ==="; }

# --- Test 1: Layer 2/3 Connectivity ---
section "Layer 2/3 Connectivity"

echo "  Pinging ONT at ${ONT_IP}..."
if ping -c 3 -W 2 "$ONT_IP" &>/dev/null; then
    pass "ICMP ping to $ONT_IP successful"
else
    fail "Cannot ping $ONT_IP — check cable and interface config"
fi

# ARP check
if arp -n | grep -q "$ONT_IP"; then
    ONT_MAC=$(arp -n | grep "$ONT_IP" | awk '{print $3}')
    pass "ARP entry exists: $ONT_IP → $ONT_MAC"
else
    warn "No ARP entry for $ONT_IP (may need traffic first)"
fi

# --- Test 2: Port Scan ---
section "Service Discovery (nmap)"

echo "  Scanning common management ports on $ONT_IP..."
SCAN_RESULT=$(nmap -Pn -p 23,22,80,443,161,7547 --open "$ONT_IP" 2>/dev/null || true)
echo "$SCAN_RESULT" | grep -E "^[0-9]" | while read -r line; do
    echo "    $line"
done

if echo "$SCAN_RESULT" | grep -q "23/tcp.*open"; then
    pass "Telnet (port 23) is open"
elif echo "$SCAN_RESULT" | grep -q "22/tcp.*open"; then
    pass "SSH (port 22) is open"
else
    warn "Neither Telnet nor SSH detected — CLI access may require enabling"
fi

if echo "$SCAN_RESULT" | grep -q "80/tcp.*open\|443/tcp.*open"; then
    pass "HTTP/HTTPS web GUI detected"
fi

# --- Test 3: SNMP ---
section "SNMP Connectivity"

echo "  Querying sysDescr (SNMPv2c, community='${SNMP_COMMUNITY}')..."
SYSDESCR=$(snmpget -v2c -c "$SNMP_COMMUNITY" -t 5 -r 1 "$ONT_IP" \
    .1.3.6.1.2.1.1.1.0 2>&1 || true)

if echo "$SYSDESCR" | grep -qi "calix\|gpon\|ont\|GP1101"; then
    pass "SNMP sysDescr: $(echo "$SYSDESCR" | grep -oP 'STRING:.*' | head -1)"
elif echo "$SYSDESCR" | grep -q "STRING:"; then
    pass "SNMP responding (sysDescr may not mention Calix explicitly)"
    echo "    Response: $SYSDESCR"
elif echo "$SYSDESCR" | grep -qi "timeout\|no response"; then
    fail "SNMP timeout — community string may be wrong or SNMP disabled"
else
    warn "SNMP unexpected response: $SYSDESCR"
fi

# Try Calix enterprise OID
echo "  Probing Calix enterprise OID (.1.3.6.1.4.1.6321)..."
CALIX_OID=$(snmpwalk -v2c -c "$SNMP_COMMUNITY" -t 5 -r 1 "$ONT_IP" \
    .1.3.6.1.4.1.6321 2>&1 | head -5 || true)

if echo "$CALIX_OID" | grep -q "="; then
    pass "Calix enterprise MIB responds — OIDs available for enumeration"
    echo "$CALIX_OID" | head -3 | sed 's/^/    /'
else
    warn "Calix enterprise OID tree empty or inaccessible"
fi

# --- Test 4: Telnet CLI ---
section "Telnet CLI Access"

if command -v expect &>/dev/null && [[ -f "${CONFIG_DIR}/scripts/ont-telnet.exp" ]]; then
    echo "  Attempting Telnet login as '${ONT_TELNET_USER}'..."
    TELNET_OUT=$(timeout 15 expect "${CONFIG_DIR}/scripts/ont-telnet.exp" "show version" 2>&1 || true)

    if echo "$TELNET_OUT" | grep -qi "calix\|version\|software\|GP1101\|hardware"; then
        pass "Telnet CLI login successful"
        echo "$TELNET_OUT" | grep -i "version\|software\|hardware\|model" | head -5 | sed 's/^/    /'
    elif echo "$TELNET_OUT" | grep -qi "login failed\|invalid\|denied"; then
        fail "Telnet login rejected — check credentials in ${SECRETS_DIR}/ont-credentials.env"
    elif echo "$TELNET_OUT" | grep -qi "refused\|Connection closed"; then
        warn "Telnet connection refused — port may be disabled"
    else
        warn "Telnet result inconclusive:"
        echo "$TELNET_OUT" | tail -5 | sed 's/^/    /'
    fi
else
    warn "Skipping Telnet test (expect not installed or script missing)"
fi

# --- Test 5: TR-069 / GenieACS ---
section "TR-069 (GenieACS ACS)"

if systemctl is-active --quiet genieacs-cwmp 2>/dev/null; then
    pass "GenieACS CWMP daemon is running"

    # Check if ONT has registered
    DEVICES=$(curl -s "http://127.0.0.1:7557/devices?query=%7B%7D" 2>/dev/null || true)
    if echo "$DEVICES" | jq -e '.[0]._id' &>/dev/null; then
        DEVICE_ID=$(echo "$DEVICES" | jq -r '.[0]._id')
        pass "ONT registered with ACS as: $DEVICE_ID"
    else
        warn "No devices registered yet — ONT may need ACS URL configured"
        echo "    Set ONT ACS URL to: http://$(hostname -I | awk '{print $1}'):7547"
    fi
else
    warn "GenieACS CWMP not running — start with: systemctl start genieacs-cwmp"
fi

# --- Test 6: HTTP GUI ---
section "HTTP/HTTPS Web GUI"

HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 5 \
    "http://${ONT_IP}/" 2>/dev/null || echo "000")

if [[ "$HTTP_CODE" == "200" || "$HTTP_CODE" == "301" || "$HTTP_CODE" == "302" ]]; then
    pass "HTTP GUI accessible (status $HTTP_CODE)"
elif [[ "$HTTP_CODE" == "401" || "$HTTP_CODE" == "403" ]]; then
    pass "HTTP GUI requires auth (status $HTTP_CODE) — accessible"
else
    HTTPS_CODE=$(curl -sk -o /dev/null -w "%{http_code}" --connect-timeout 5 \
        "https://${ONT_IP}/" 2>/dev/null || echo "000")
    if [[ "$HTTPS_CODE" != "000" ]]; then
        pass "HTTPS GUI accessible (status $HTTPS_CODE)"
    else
        warn "Web GUI not responding on HTTP or HTTPS"
    fi
fi

# --- Test 7: SNMP Trap Receiver ---
section "Local Services"

if systemctl is-active --quiet snmptrapd 2>/dev/null; then
    pass "SNMP trap receiver (snmptrapd) is running"
else
    warn "snmptrapd not running — start with: systemctl start snmptrapd"
fi

if systemctl is-active --quiet mongod 2>/dev/null || systemctl is-active --quiet mongodb 2>/dev/null; then
    pass "MongoDB is running (required for GenieACS)"
else
    warn "MongoDB not running — GenieACS won't work without it"
fi

# --- Summary ---
section "RESULTS"
echo ""
echo "  Passed: $PASS"
echo "  Failed: $FAIL"
echo "  Warnings: $WARN"
echo ""

if [[ $FAIL -gt 0 ]]; then
    echo "  ❌ $FAIL test(s) FAILED — review output above"
    echo ""
    echo "  Troubleshooting:"
    echo "    1. Verify cable connection between host and ONT management port"
    echo "    2. Check interface is up: ip addr show $ONT_MGMT_IFACE"
    echo "    3. Try alternate ONT IPs: 192.168.1.1, 192.168.100.1, 10.0.0.1"
    echo "    4. Check if ONT needs factory reset (hold reset button 10s)"
    exit 1
elif [[ $WARN -gt 3 ]]; then
    echo "  ⚠️  Many warnings — partial connectivity. Check warnings above."
    exit 0
else
    echo "  ✅ Stack operational — ONT is reachable and manageable"
    echo ""
    echo "  Next steps:"
    echo "    • Full SNMP walk: /opt/ont-mgmt/scripts/ont_snmp.py walk .1"
    echo "    • Explore CLI: /opt/ont-mgmt/scripts/ont-telnet.exp '?'"
    echo "    • Configure TR-069: set ONT ACS URL to http://<host>:7547"
    echo "    • Packet capture: /opt/ont-mgmt/capture-omci.sh"
    exit 0
fi
