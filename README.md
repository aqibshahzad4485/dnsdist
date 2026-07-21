# DNS High-Availability Load Balancer (dnsdist + keepalived)

A two-site, active/backup DNS load-balancing tier built on **dnsdist** (query
distribution, caching, rate-limiting) and **keepalived** (VRRP-based VIP
failover), fronting a **Knot DNS** authoritative/resolving backend fleet.

```
                          ┌───────────────────────────┐        ┌───────────────────────────┐
                          │          Site A           │        │          Site B           │
                          │   VIP 10.10.10.10 (VRID51)│        │  VIP 10.10.10.20 (VRID52) │
                          │                           │        │                           │
   clients ──────────────▶│  DNSDist-A1 (MASTER)      │        │  DNSDist-B1 (MASTER)      │◀────────────── clients
                          │  DNSDist-A2 (BACKUP)      │        │  DNSDist-B2 (BACKUP)      │
                          │        │        │         │        │        │        │         │
                          │   w=100│   w=100│         │        │   w=100│   w=100│         │
                          │        ▼        ▼         │        │        ▼        ▼         │
                          │   Knot-A2   Knot-A3        │        │   Knot-B2   Knot-B3        │
                          │  10.10.10.12 10.10.10.13   │        │  10.10.10.22 10.10.10.23   │
                          └─────────┬─────────────────┘        └─────────┬─────────────────┘
                                    │   w=1 (remote backup, cross-site)  │
                                    └─────────────────────────────────────┘
```

## What this is

- **4 dnsdist nodes**, 2 per site (A1/A2, B1/B2), each running an identical
  dnsdist config for its site.
- **keepalived** on each pair provides a floating VIP per site
  (`10.10.10.10` for Site A, `10.10.10.20` for Site B) so clients always
  have one stable IP to query even if a node fails.
- **Server-weighted load balancing**: each site's dnsdist prefers its own
  local Knot servers (`weight=100`) and only falls back to the other site's
  Knot servers (`weight=1`) if all local backends fail their health checks —
  giving you both local performance and cross-site disaster recovery.
- **Shared packet cache** (100k entries, 10–300s TTL clamp) reduces load on
  the Knot backends and speeds up repeat queries.
- **Basic abuse protection**: per-source-IP QPS limiting and `ANY` query
  refusal.

## Repository layout

```
dnsdist-ha/
├── README.md                     <- you are here
├── docs/
│   ├── ARCHITECTURE.md           <- design rationale, traffic flow, failover behavior
│   └── INSTALLATION.md           <- step-by-step install/deploy guide
├── configs/
│   ├── site-a/
│   │   ├── dnsdist-A1/{dnsdist.conf, keepalived.conf}
│   │   └── dnsdist-A2/{dnsdist.conf, keepalived.conf}
│   └── site-b/
│       ├── dnsdist-B1/{dnsdist.conf, keepalived.conf}
│       └── dnsdist-B2/{dnsdist.conf, keepalived.conf}
└── scripts/
    └── check-dnsdist.sh          <- keepalived vrrp_script health check (identical on all 4 nodes)
```

## Node/VIP reference

| Node | Site | Role | Priority | Router ID | VRID | Auth pass | VIP |
|---|---|---|---|---|---|---|---|
| DNSDist-A1 | A | MASTER | 200 | DNSDIST_A1 | 51 | DNSVIPA | 10.10.10.10/24 |
| DNSDist-A2 | A | BACKUP | 100 | DNSDIST_A2 | 51 | DNSVIPA | 10.10.10.10/24 |
| DNSDist-B1 | B | MASTER | 200 | DNSDIST_B1 | 52 | DNSVIPB | 10.10.10.20/24 |
| DNSDist-B2 | B | BACKUP | 100 | DNSDIST_B2 | 52 | DNSVIPB | 10.10.10.20/24 |

| Backend | IP | Preferred by | Weight |
|---|---|---|---|
| Knot-A2 | 10.10.10.12:53 | Site A (local) | 100 |
| Knot-A3 | 10.10.10.13:53 | Site A (local) | 100 |
| Knot-B2 | 10.10.10.22:53 | Site B (local) | 100 |
| Knot-B3 | 10.10.10.23:53 | Site B (local) | 100 |
| Knot-A2/A3 | — | Site B (remote backup) | 1 |
| Knot-B2/B3 | — | Site A (remote backup) | 1 |

## Quick start

See **[docs/INSTALLATION.md](docs/INSTALLATION.md)** for the full step-by-step
build. In short, on each of the 4 nodes:

```bash
apt update && apt install -y dnsdist keepalived
cp configs/<site>/<node>/dnsdist.conf     /etc/dnsdist/dnsdist.conf
cp configs/<site>/<node>/keepalived.conf  /etc/keepalived/keepalived.conf
install -m 755 scripts/check-dnsdist.sh   /usr/local/bin/check-dnsdist.sh
systemctl enable --now dnsdist keepalived
```

## ⚠ Before you go to production

The configs here are a faithful copy of what was captured from the running
nodes, plus organization/documentation. Two things in the source config
should be changed before this is internet-facing or handles real traffic —
see **[docs/ARCHITECTURE.md § Security hardening](docs/ARCHITECTURE.md#security-hardening-recommended-before-production)**
for details and exact remediation:

1. `setACL({"0.0.0.0/0"})` currently permits queries from **any** source —
   fine for an internal-only resolver, but if these nodes are reachable
   from the internet this is an open-resolver / amplification-attack risk.
2. `setWebserverConfig({password="admin123"})` — the dnsdist web UI/API
   password is a weak, guessable default checked into plaintext config.

## Operations cheat-sheet

```bash
# dnsdist console (interactive Lua REPL)
dnsdist -c

# Check backend server health/state
echo "showServers()" | dnsdist -c

# Check which node currently holds the VIP
ip addr show eth0 | grep 10.10.10.10   # (or .20 on Site B)

# Tail keepalived state transitions
journalctl -u keepalived -f

# Test resolution through the VIP
dig @10.10.10.10 example.com A
```
