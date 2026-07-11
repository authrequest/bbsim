# Calix GP1101X ONT Management Stack — Architecture & Connection Guide

## Connection Paths (Decision Matrix)

### Option A: Management Ethernet Port (RECOMMENDED for lab/dev)

The GP1101X exposes a 10/100 Ethernet management port (typically on the back panel, sometimes labeled "MGMT" or shared with LAN1 in management mode).

**How it works:**
- Direct L2 Ethernet connection from your Linux host NIC to the ONT management port
- ONT ships with a default IP (commonly `192.168.1.1/24` or `192.168.100.1/24`)
- Protocols available: Telnet (default), SSH (if enabled), SNMP, HTTP/HTTPS web GUI

**Hardware needed:**
- One spare Ethernet NIC on your Linux host (or USB-Ethernet adapter)
- Cat5e/Cat6 cable
- No fiber, no OLT required

**Tradeoffs:**
- ✅ Simplest setup, no GPON infrastructure needed
- ✅ Full CLI access, can enable SSH
- ✅ Works without active fiber service
- ❌ Only reaches management plane — can't observe OMCI or GPON data plane
- ❌ Some features may be locked without an upstream OLT session

### Option B: In-Band via GPON (OLT-mediated OMCI)

The ONT is managed via OMCI messages carried over the GPON bearer channel, originated by an OLT.

**How it works:**
- Your Linux host runs an OLT simulator (this is where bbsim comes in)
- BBSim speaks OpenOLT gRPC and simulates the GPON transport
- OMCI messages are exchanged via the `omci-lib-go` library
- You can inject arbitrary OMCI MEs (Managed Entities) and observe responses

**Hardware needed:**
- For pure simulation: no extra hardware (bbsim runs entirely in software)
- For real fiber: an SFP+ GPON OLT module + compatible NIC, or a real OLT chassis

**Tradeoffs:**
- ✅ Full OMCI access — can read/write all 300+ Managed Entities
- ✅ BBSim already implements the ONU state machine and OMCI responder
- ✅ Best for reverse engineering the ONT's OMCI capabilities
- ❌ Real fiber path requires expensive OLT hardware (~$2-10K)
- ❌ Simulation mode can't reach the physical device (only tests your tooling)

### Option C: Hybrid — Management Ethernet + OMCI Proxy

**Recommended approach for real-device exploration:**

1. Connect via management Ethernet for CLI/SNMP/TR-069 access
2. Use bbsim's OMCI library to craft and decode OMCI packets
3. If you obtain a GPON SFP module later, bridge the two

## Protocol Viability for GP1101X

| Protocol | Available? | Access Path | Open-Source Tool |
|----------|-----------|-------------|-----------------|
| Telnet/SSH CLI | ✅ Yes | Mgmt Ethernet | `expect`/`paramiko` |
| SNMP v2c/v3 | ✅ Yes | Mgmt Ethernet | `net-snmp`, `pysnmp` |
| TR-069 (CWMP) | ✅ Yes | Mgmt Ethernet (ONT→ACS) | `genieacs` |
| OMCI | ✅ Yes | GPON bearer only | `omci-lib-go` (in bbsim) |
| HTTP/HTTPS GUI | ✅ Yes | Mgmt Ethernet | `curl`/`selenium` |
| NETCONF | ❌ No | Not supported on GP1101X | — |
| Calix CMS/SMx | ⚠️ Proprietary | Requires Calix cloud | No OSS equivalent |

## Reverse Engineering Techniques

### 1. SNMP OID Discovery
```bash
# Walk entire MIB tree
snmpwalk -v2c -c public <ont-ip> .1
# Focus on enterprise OIDs (Calix = 1.3.6.1.4.1.6321)
snmpwalk -v2c -c public <ont-ip> .1.3.6.1.4.1.6321
```

### 2. CLI Command Fuzzing
- Connect via Telnet, try `?` at each menu level
- Common hidden commands: `debug`, `diag`, `shell`, `linuxshell`, `su`
- Default credentials to try: `admin/admin`, `support/support`, `root/root`

### 3. TR-069 Interception
- Run GenieACS as your ACS server
- Configure ONT to point to your ACS URL
- Capture full data model (Device.*, InternetGatewayDevice.*)
- Issue GetParameterNames recursively to map the tree

### 4. OMCI ME Enumeration
- Use omci-lib-go to send MIB Upload requests
- Parse MIB Upload Next responses to discover all instantiated MEs
- Probe undocumented class IDs in the vendor-specific range (240-255)

### 5. Firmware Analysis
- If you can download firmware via TR-069 or TFTP, run `binwalk` on it
- Look for squashfs/cramfs filesystems
- Extract and analyze the OMCI handler binary

## Stack Components (What the Scripts Deploy)

1. **net-snmp** — SNMP polling and trap receiver
2. **GenieACS** — TR-069 ACS server (Node.js)
3. **expect** — Telnet/SSH CLI automation
4. **Python (pysnmp + paramiko + scapy)** — Custom scripting
5. **Wireshark/tshark** — Packet capture and OMCI dissection
6. **bbsim tooling** — OMCI library reference (already in this repo)
7. **nmap** — Service discovery and port scanning
