# Pingmon OpenWrt Client

POSIX-compatible OpenWrt shell scripts for dual-stack IPv4 and IPv6 latency probing, DNS target resolution, and buffered batch delivery over WireGuard for **Pingmon**.

- **Live Dashboard:** [pingmon.pages.dev](https://pingmon.pages.dev)
- **Frontend Repository:** [pingmon-website](https://github.com/kovacsr89/pingmon-website)
- **Backend Repository:** [pingmon-backend](https://github.com/kovacsr89/pingmon-backend)

---

## Overview

The client runs directly on an OpenWrt router without Python. Every two minutes, it runs parallel IPv4 and IPv6 `fping` measurements against configured targets. Each cycle collects 12 probes per target at an 8-second interval and maps the results to 12 consecutive 10-second RRD time slots. Results are buffered locally under `/tmp` and sent in batches over WireGuard to the backend HTTP ingest service.

### Probe Timing vs. Storage Resolution

Pingmon intentionally separates ICMP probe timing from data storage resolution.

Each 120-second measurement cycle collects **12 ICMP samples per target** using an **8-second `fping` interval**. This lets probing finish within the cycle and leaves time for processing and data delivery.

The 12 samples are assigned to **12 consecutive 10-second timestamp slots** in the RRDtool time series. These timestamps represent logical storage intervals, **not the exact transmission times** of the individual ICMP probes.

Canonical target definitions are maintained in the [pingmon-backend](https://github.com/kovacsr89/pingmon-backend) repository (`config/`) and deployed to `/etc/pingmon/` on the router to avoid configuration drift.

### Key Capabilities

- **Dual-Stack Parallel Probing (`measure.sh`):** Runs IPv4 (`fping -4`) and IPv6 (`fping -6`) probes concurrently, with 12 samples per target per two-minute cycle.
- **Resilient Rolling Buffer:** Stores up to 8,640 timestamped sample rows per protocol (24 hours at 10-second resolution) in `/tmp`. Tracks the last successfully delivered timestamp and sends pending data in batches of up to 60 rows after temporary WireGuard or VPS interruptions. The `/tmp` buffer is temporary and does not survive router reboots; this avoids unnecessary flash writes.
- **Parallel IP-Sticky DNS Resolver (`resolve.sh`):** Verifies WAN readiness (`ifstatus`/`ubus`) before querying, runs a short parallel DNS probe when the map file is missing or empty (leaving the map unchanged and exiting `0` if skipped), uses up to 32 concurrent `nslookup` workers (`-type=A`/`-type=AAAA`), retains a previously selected address when still present among multiple answers, and falls back to a prior address if resolution fails. It coordinates with active measurements before processing an existing non-empty map and, if the generated map has actually changed, again before replacing it.
- **Coordinated PPPoE Maintenance (`pppoe-restart.sh`):** Optional scheduled reconnection using atomic `mkdir` locks to coordinate with measurements and DNS updates, with bounded waiting (aborts rather than disconnecting on timeout). See [LOCKING.md](LOCKING.md) for details.
- **BusyBox-Compatible Shell:** Uses POSIX-style shell constructs suitable for OpenWrt BusyBox `ash`, plus standard OpenWrt utilities and the packages listed below.

---

## System Architecture

```text
+-----------------------+      WireGuard      +----------------------------+
|    OpenWrt Router     | ------------------> |      Pingmon Backend       |
| fping (8s intervals)  |    2-min batches    |  Python Ingest + RRDtool   |
+-----------------------+                     +-------------+--------------+
                                                            |
                                                            | Hourly PNG + JSON
                                                            v
+-----------------------+   Pages Functions   +----------------------------+
|    Web Browser UI     | <------------------ |   Cloudflare Pages & R2    |
|  (pingmon.pages.dev)  |    /charts & /api   |    Zero-egress storage     |
+-----------------------+                     +----------------------------+
```

---

## Repository Structure

```text
├── .gitignore
├── LICENSE                       # MIT License
├── LOCKING.md                    # Locking, coordination, and recovery details
├── measure.sh                    # fping runner, buffer, and HTTP uploader
├── pppoe-restart.sh              # Optional scheduled PPPoE reconnect helper
├── README.md
├── resolve.sh                    # Parallel DNS resolver and target map generator
├── targets_ipv4.conf.example     # Example IPv4 target list
└── targets_ipv6.conf.example     # Example IPv6 target list
```

The canonical target lists live in `pingmon-backend/config/`; the `.example` files illustrate their format.

---

## Requirements

The scripts target OpenWrt with BusyBox `ash`. The tested Pingmon environment uses **OpenWrt 25.10**, **BusyBox 1.37.0**, and **fping 5.3**.

Install `fping`, `curl`, and WireGuard support as needed for your OpenWrt setup.

**OpenWrt releases using `apk` (including OpenWrt 25.10):**

```sh
apk update
apk add fping curl wireguard-tools
```

**Older OpenWrt releases using `opkg`:**

```sh
opkg update
opkg install fping curl wireguard-tools
```

The scripts also use OpenWrt/BusyBox utilities such as `awk`, `nslookup`, `logger`, `ifstatus`, and `ubus`. A working WireGuard tunnel and route to the backend container are required for delivery.

**WireGuard Requirement:** Tunnel configuration, routing, and key management are managed separately and are not included in this repository.

---

## Target Configuration and Ingest Format

### Target Lists

Deploy `targets_ipv4.conf` and `targets_ipv6.conf` to `/etc/pingmon/`. Each non-comment line contains four pipe-separated fields:

```text
group|id|host|label
```

- `group`: Provider or category identifier, such as `aws`, `cdn`, or `arelion`.
- `id`: Endpoint identifier, such as `eu_central_1`.
- `host`: IP address or hostname to resolve.
- `label`: Human-readable endpoint label.

The backend repository is the source of truth for these lists.

### Backend Ingest Payload

`measure.sh` posts plain-text data to the configured endpoints, for example:

```text
http://172.19.1.2:8080/ingest/ipv4
http://172.19.1.2:8080/ingest/ipv6
```

Example payload line:

```text
1797170520|aws.eu_central_1=14.5,cdn.cloudflare=6.12,he.frankfurt=U
```

Each line begins with a Unix timestamp aligned to a 10-second slot, followed by comma-separated `group.id=value` pairs. Numeric values are round-trip times in milliseconds; `U` indicates an unavailable measurement (counted as packet loss).

The addresses above reflect the Pingmon deployment topology. Adjust the ingest URLs and routing for your own environment.

---

## Installation and Cron Setup

1. **Install the scripts and target lists:**

   ```sh
   mkdir -p /etc/pingmon
   cp measure.sh resolve.sh pppoe-restart.sh /etc/pingmon/
   # Copy targets_ipv4.conf and targets_ipv6.conf from pingmon-backend/config/
   # into /etc/pingmon/ before running the resolver.
   chmod 755 /etc/pingmon/measure.sh /etc/pingmon/resolve.sh /etc/pingmon/pppoe-restart.sh
   ```

2. **Verify DNS resolution manually:**

   ```sh
   /etc/pingmon/resolve.sh
   ```

   When the map file does not yet exist (or is empty), `resolve.sh` runs an initial DNS probe before reading `targets_*.conf` — even if all targets are static IP addresses. On networks outside the default ISP setup, set the `DNS_SERVER_*` variables (and `DNS_PROBE_EXPECTED_*` if you override `DNS_PROBE_HOST`) to reachable servers; otherwise the probe logs `ISP DNS probe failed; leaving map unchanged` and skips creating the map.

3. **Configure scheduled tasks** using `crontab -e` or LuCI → System → Scheduled Tasks:

   ```cron
   */2 * * * * /etc/pingmon/measure.sh
   1 0 * * * /etc/pingmon/resolve.sh
   1 3 * * 6 /etc/pingmon/pppoe-restart.sh
   ```

   The resolver runs daily at 00:01, and the optional PPPoE reconnect runs on Saturdays at 03:01, using the router's local timezone. The PPPoE helper is intended for deployments where a scheduled session refresh is desired.

> **Note:** The example assumes the router can reach the backend over WireGuard and that the corresponding ingest source-IP restriction and forwarding firewall rules are configured on the VPS.

---

## Configuration Overrides

The scripts expose environment-variable overrides for their deployment-specific settings. The following are the principal options documented for this client:

| Variable | Script | Description | Default |
| :--- | :--- | :--- | :--- |
| `VPS_URL_IPV4` | `measure.sh` | Backend IPv4 ingest URL | `http://172.19.1.2:8080/ingest/ipv4` |
| `VPS_URL_IPV6` | `measure.sh` | Backend IPv6 ingest URL | `http://172.19.1.2:8080/ingest/ipv6` |
| `WAN_INTERFACE` | `measure.sh`, `resolve.sh`, `pppoe-restart.sh` | Logical IPv4 WAN interface | `wan` |
| `WAN6_INTERFACE` | `measure.sh`, `resolve.sh`, `pppoe-restart.sh` | Logical IPv6 WAN interface | `wan_6` |
| `MAX_LINES` | `measure.sh` | Maximum buffered sample rows per protocol | `8640` |
| `BATCH_LINES` | `measure.sh` | Maximum rows per HTTP upload batch | `60` |
| `MAX_PARALLEL` | `resolve.sh` | Concurrent DNS lookup workers | `32` |
| `CACHE_TTL` | `resolve.sh` | DNS cache lifetime in seconds (`0` disables) | `0` |
| `DNS_PROBE_HOST` | `resolve.sh` | Hostname used for the initial DNS readiness probe | `k.root-servers.net` |
| `DNS_PROBE_EXPECTED_IPV4` | `resolve.sh` | Expected IPv4 answer for the DNS probe | `193.0.14.129` |
| `DNS_PROBE_EXPECTED_IPV6` | `resolve.sh` | Expected IPv6 answer for the DNS probe | `2001:7fd::1` |
| `DNS_SERVER_IPV4_PRIMARY` | `resolve.sh` | Primary IPv4 DNS server for the probe (ISP-specific) | `84.2.44.1` |
| `DNS_SERVER_IPV4_SECONDARY` | `resolve.sh` | Secondary IPv4 DNS server for the probe (ISP-specific) | `84.2.46.1` |
| `DNS_SERVER_IPV6_PRIMARY` | `resolve.sh` | Primary IPv6 DNS server for the probe (ISP-specific) | `2001:4c48:1::1` |
| `DNS_SERVER_IPV6_SECONDARY` | `resolve.sh` | Secondary IPv6 DNS server for the probe (ISP-specific) | `2001:4c48:2::1` |

> **Note:** `DNS_PROBE_EXPECTED_*` and `DNS_SERVER_*` use `${VAR-default}` semantics, so explicitly setting them to an empty string does **not** restore their default values. If `DNS_PROBE_EXPECTED_*` is empty, or if both DNS servers for a family are empty, the initial probe fails and leaves the map unchanged. `DNS_PROBE_HOST` uses `${VAR:-default}`, so an empty value falls back to `k.root-servers.net`. The default probe DNS servers are ISP-specific (Magyar Telekom); override them for other networks.

> **Note:** Interface checks (`ifstatus`/`ubus`) are fail-closed across all three scripts: an empty `WAN_INTERFACE` or `WAN6_INTERFACE`, or missing status utilities, disables that address family rather than proceeding blindly. Numeric overrides reject leading zeros (e.g., `01`), and `MAX_WAIT_SECONDS=0` disables the wait timeout in `resolve.sh` and `pppoe-restart.sh`.

> **Locking Note:** Without external `flock`, the scripts coordinate via `mkdir`-based locks under `/tmp`. Both `measure.sh` and `resolve.sh` check the PID inside `pppoe_restart.lock.d` — ignoring a dead PID with a warning (without deleting the directory) while treating a missing or invalid PID conservatively as active. In `resolve.sh`, `acquire_lock()` uses a wall-clock `date +%s` budget, so an NTP clock jump can shorten or extend the timeout, and stale-lock removal has a narrow race window if another `resolve.sh` acquires and populates the lock between the second PID check and `rm -rf`. If a process receives `SIGKILL` while holding `${LOCK_DIR}.recover`, later runs log a timeout referencing that directory for manual inspection. See [LOCKING.md](LOCKING.md) for the full lock protocol and recovery steps.

---

## License

This project is open source and available under the [MIT License](LICENSE).