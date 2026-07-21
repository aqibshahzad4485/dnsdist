# Installation guide

Target: 4 nodes — `DNSDist-A1`, `DNSDist-A2` (Site A), `DNSDist-B1`,
`DNSDist-B2` (Site B) — each on Debian/Ubuntu with a single network
interface `eth0` on the `10.10.10.0/24` management/DNS subnet. Adjust
interface names and subnets to match your environment.

## 0. Prerequisites

- 4 hosts (VMs or bare metal), each reachable on `10.10.10.0/24`.
- Root or sudo access on all 4.
- The 4 Knot DNS backend servers (`Knot-A2`, `Knot-A3`, `Knot-B2`,
  `Knot-B3`) already deployed and answering on UDP/53 at `10.10.10.12`,
  `.13`, `.22`, `.23` respectively.
- A resolvable/answerable health-check record `_dns-health.domain.local`
  (any RRType is fine as long as `checkType="A"` gets a response — an `A`
  record is simplest) served by **every** Knot backend. This is what both
  dnsdist's per-backend health check and keepalived's `check-dnsdist.sh`
  rely on.
- Firewall rules permitting:
  - UDP/TCP 53 inbound from clients to each dnsdist node and to the VIPs.
  - UDP 53 between dnsdist nodes and all 4 Knot backends (both same-site
    and cross-site).
  - VRRP (protocol 112) and/or multicast `224.0.0.18` between the two
    nodes of each site pair (A1↔A2 on one broadcast domain, B1↔B2 on
    another).
  - TCP 8083 from your management network to each node, for the dnsdist
    web UI/API (see hardening note in ARCHITECTURE.md before exposing
    this beyond a management VLAN).

## 1. Install packages (all 4 nodes)

```bash
apt update
apt install -y dnsdist keepalived dnsutils
```

`dnsutils` provides `dig`, used by `check-dnsdist.sh`.

## 2. Deploy the health-check script (all 4 nodes)

Identical on every node:

```bash
install -m 755 -o root -g root \
    scripts/check-dnsdist.sh /usr/local/bin/check-dnsdist.sh

# sanity check
/usr/local/bin/check-dnsdist.sh; echo "exit code: $?"
```

At this point it will likely exit non-zero (dnsdist isn't configured/running
yet) — that's expected until step 4.

## 3. Deploy dnsdist config

Copy the matching config for each node's site (A1 and A2 use the same
`dnsdist.conf`; B1 and B2 use the same `dnsdist.conf`):

```bash
# On DNSDist-A1 and DNSDist-A2:
cp configs/site-a/dnsdist-A1/dnsdist.conf /etc/dnsdist/dnsdist.conf

# On DNSDist-B1 and DNSDist-B2:
cp configs/site-b/dnsdist-B1/dnsdist.conf /etc/dnsdist/dnsdist.conf
```

> Before starting the service, change the web UI password from the
> placeholder `admin123` — see
> [ARCHITECTURE.md § Security hardening](ARCHITECTURE.md#security-hardening-recommended-before-production).
> Edit the `setWebserverConfig({...})` block in each node's
> `/etc/dnsdist/dnsdist.conf` after copying.

Validate syntax before enabling the service:

```bash
dnsdist --check-config --config /etc/dnsdist/dnsdist.conf
```

## 4. Deploy keepalived config (node-specific — do not cross-copy)

Each node gets **its own** `keepalived.conf` — these are not
interchangeable between nodes, even within the same site pair (MASTER vs
BACKUP, differing `router_id` and `priority`):

```bash
# On DNSDist-A1:
cp configs/site-a/dnsdist-A1/keepalived.conf /etc/keepalived/keepalived.conf
# On DNSDist-A2:
cp configs/site-a/dnsdist-A2/keepalived.conf /etc/keepalived/keepalived.conf
# On DNSDist-B1:
cp configs/site-b/dnsdist-B1/keepalived.conf /etc/keepalived/keepalived.conf
# On DNSDist-B2:
cp configs/site-b/dnsdist-B2/keepalived.conf /etc/keepalived/keepalived.conf
```

Confirm `interface eth0` in each file matches your actual interface name
(`ip -br link` to check) before proceeding.

## 5. Enable IP forwarding requirements for VRRP (all 4 nodes)

keepalived needs `NET_ADMIN`/raw-socket capability, which the Debian/Ubuntu
package grants by default via systemd. Just confirm non-local binds are
permitted for the VIP:

```bash
sysctl -w net.ipv4.ip_nonlocal_bind=1
echo "net.ipv4.ip_nonlocal_bind=1" >> /etc/sysctl.d/99-keepalived.conf
```

(Not strictly required if dnsdist's `setLocal("0.0.0.0:53")` already binds
to all interfaces — as it does here — but it's a common gotcha if you ever
narrow that bind later, so it's included for robustness.)

## 6. Start services (all 4 nodes)

Start dnsdist first, then keepalived (so the first health check the
`vrrp_script` runs already has something real to check):

```bash
systemctl enable --now dnsdist
systemctl status dnsdist --no-pager

systemctl enable --now keepalived
systemctl status keepalived --no-pager
```

## 7. Verify

**Per-node dnsdist sanity check:**
```bash
dig @127.0.0.1 _dns-health.domain.local A +short
echo "showServers()" | dnsdist -c
```
`showServers()` should list all 4 backends visible from that node (2 local
at weight 100, 2 remote at weight 1) with an `Up` state.

**VIP ownership (run on both nodes of a site pair):**
```bash
ip addr show eth0 | grep -E "10\.10\.10\.(10|20)"
```
Only the current MASTER should show the VIP address; on the BACKUP it
should be absent.

**End-to-end through the VIP:**
```bash
dig @10.10.10.10 example.com A     # Site A VIP
dig @10.10.10.20 example.com A     # Site B VIP
```

**Failover test (Site A example):**
```bash
# On A1 (current MASTER):
systemctl stop dnsdist
# Watch A2 promote itself:
journalctl -u keepalived -f   # run on A2, in parallel

# Confirm the VIP moved:
ip addr show eth0 | grep 10.10.10.10   # should now be empty on A1, present on A2

# Confirm queries still resolve:
dig @10.10.10.10 example.com A

# Restore:
systemctl start dnsdist        # on A1
# A1 will re-preempt back to MASTER (priority 200 > 100) once its
# vrrp_script passes rise=2 consecutive checks.
```

## 8. Ongoing operations

| Task | Command |
|---|---|
| Reload dnsdist config without dropping traffic | `dnsdist -c 'reconfigure()'` *(or restart the unit — dnsdist has no true hitless reload for all directives; test in staging)* |
| View live query stats | `dig @<node-ip>:8083` is not applicable — use the web UI at `http://<node-ip>:8083/` or `dnsdist -c` console commands like `topQueries()`, `topResponses()` |
| Check keepalived VRRP state history | `journalctl -u keepalived --since "1 hour ago"` |
| Confirm which backends are currently marked down | `echo "showServers()" \| dnsdist -c` — look for `Down` in the state column |

## Rollback

If a config change breaks a node, the fastest safe rollback is:

```bash
systemctl stop dnsdist keepalived
cp <known-good-backup>/dnsdist.conf /etc/dnsdist/dnsdist.conf
cp <known-good-backup>/keepalived.conf /etc/keepalived/keepalived.conf
systemctl start dnsdist keepalived
```

Since the BACKUP node in each pair is already serving traffic when the
MASTER is down, a single-node rollback carries no service-wide outage risk
as long as you don't stop both nodes of a site pair at once.
