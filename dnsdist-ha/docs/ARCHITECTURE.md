# Architecture

## Design goals

1. **No single point of failure at the load-balancer tier.** Each site runs
   an active/backup dnsdist pair; the VIP moves automatically if the active
   node stops answering health checks.
2. **Locality-aware backend selection.** Queries hitting Site A should be
   served by Site A's Knot servers whenever possible (lower latency, less
   inter-site traffic), while still being able to survive a total Site A
   backend outage by failing over to Site B's Knot servers, and vice versa.
3. **Caching to absorb repeat query load** so the authoritative/resolving
   Knot tier isn't hit for every single query.
4. **Basic query-layer abuse protection** independent of anything the
   backend Knot servers do themselves.

## Component roles

### dnsdist (query distribution + caching + firewall)

Each of the 4 nodes runs an identical dnsdist instance for its site (A1/A2
share one config, B1/B2 share another) so either node can take over the
VIP with zero config drift.

- **Packet cache** (`newPacketCache`): 100,000-entry cache, `minTTL=10`,
  `maxTTL=300` (clamps very long/short TTLs to sane bounds), `staleTTL=60`
  (serves a stale answer for 60s if the backend is failing —
  `temporaryFailureTTL=30` — rather than returning SERVFAIL/timeout to the
  client), `dontAge=false` (TTLs count down normally rather than freezing).
- **Server selection policy**: `wrandom` — weighted random. Combined with
  the weights below, this is what implements "prefer local, fall back to
  remote."
- **Backend weighting**: local Knot pair = weight 100 each, remote-site Knot
  pair = weight 1 each. With `wrandom`, as long as at least one local
  backend passes its health check, essentially all traffic (200/202 ≈ 99%)
  goes local. Only when *both* local backends fail health checks does
  dnsdist have no choice but to route to the weight-1 remote pair, which is
  then still available and answering.
- **Health checks**: each `newServer{}` block runs its own independent
  `checkType="A"` query for `_dns-health.domain.local` against the backend.
  This is separate from, and more granular than, the keepalived check
  described below — it monitors each individual Knot server's DNS-answering
  health, not just "is the process up."
- **Security rules**:
  - `MaxQPSIPRule(1000)` + `DropAction()` — silently drops (no reply) any
    single source IP sustaining more than 1000 queries/sec, mitigating
    single-source flood/DoS.
  - `QTypeRule(DNSQType.ANY)` + `RCodeAction(REFUSED)` — refuses `ANY`
    queries outright. `ANY` queries are rarely needed by legitimate
    resolvers and are a classic amplification vector (small query, large
    response), so refusing them is standard hardening.
- **Web server** (`webserver("0.0.0.0:8083")`): exposes dnsdist's stats/API
  interface for monitoring and live reconfiguration.
- **Ring buffers** (`setRingBuffersSize(500000)`): in-memory buffer of the
  last 500,000 queries/responses, used by the web UI and console for live
  traffic inspection (`grepq`, `topQueries`, etc.).

### keepalived (VIP failover)

Two independent VRRP instances, one per site, each with its own virtual
router ID so they don't collide with each other or anything else on the
same broadcast domain:

- **Site A** — `VI_DNS`, `virtual_router_id 51`, VIP `10.10.10.10/24`,
  auth pass `DNSVIPA`. A1 = MASTER (priority 200), A2 = BACKUP (priority 100).
- **Site B** — `VI_DNS`, `virtual_router_id 52`, VIP `10.10.10.20/24`,
  auth pass `DNSVIPB`. B1 = MASTER (priority 200), B2 = BACKUP (priority 100).

Both instances use `vrrp_script chk_dnsdist` (`check-dnsdist.sh`, interval
2s, timeout 2s, `rise=2`/`fall=2` for debounce, `weight=-50`) to tie VRRP
priority to actual dnsdist health, not just node liveness. If dnsdist fails
its check twice in a row, the local priority drops by 50 (200 → 150 on a
MASTER, 100 → 50 on a BACKUP) — enough to trigger a VRRP re-election and
hand the VIP to the peer.

`enable_script_security` + `script_user root` in `global_defs` is required
by modern keepalived to run `track_script` scripts at all (keepalived
refuses to run scripts as an unspecified user for security reasons).

### The health check script

`check-dnsdist.sh` performs three checks, each of which must pass:

1. `systemctl is-active --quiet dnsdist` — process/unit is running.
2. `ss -lnup | grep -q ":53 "` — something is actually listening on
   UDP/53 (catches the case where the process is "active" per systemd but
   crashed/hung after binding failed).
3. `dig @127.0.0.1 _dns-health.domain.local A` — end-to-end proof dnsdist
   can accept a query and return *an* answer (not necessarily NOERRO — this
   just confirms it isn't timing out/refusing).

Any single failure exits 1, which keepalived's `track_script` interprets as
a failed check.

## Traffic flow / failover behavior

**Normal operation:**
1. Client sends a DNS query to a site VIP (e.g. `10.10.10.10`).
2. Whichever node currently holds the VIP (normally the site's MASTER,
   A1 or B1) receives it.
3. dnsdist checks its packet cache; on a hit, answers immediately.
4. On a cache miss, dnsdist's `wrandom` policy selects a healthy backend,
   weighted heavily toward the local Knot pair.
5. Response is cached (bounded by the TTL rules above) and returned to the
   client.

**Node failure (e.g. A1 dies):**
1. `chk_dnsdist` on A1 stops passing (or A1 stops sending VRRP
   advertisements entirely).
2. A2 stops hearing A1's advertisements within `advert_int` × missed
   intervals, promotes itself to MASTER, and gratuitously ARPs the VIP.
3. Traffic to `10.10.10.10` now lands on A2, which has an identical
   dnsdist config, so behavior is unchanged from the client's perspective.
4. When A1 recovers, because it has higher priority (200 vs 100) it will
   preempt and reclaim MASTER (default keepalived behavior — see the
   Installation guide if you'd rather set `nopreempt`).

**Backend failure (e.g. both Knot-A2 and Knot-A3 down):**
1. dnsdist's per-backend health checks mark both local Knot-A2 and
   Knot-A3 as down.
2. `wrandom` now has only the weight-1 remote backends (Knot-B2/B3)
   available and routes all Site A traffic to Site B over the backend
   network.
3. Latency for Site A clients increases (cross-site hop) but service
   continues uninterrupted.
4. Symmetric logic applies at Site B.

**Total site failure (e.g. entire Site A network segment down):**
- Clients configured to query the Site A VIP will fail over at the client
  or resolver-forwarding layer (this is outside the scope of this
  dnsdist/keepalived tier — plan DNS client redundancy, e.g. multiple
  forwarders/VIPs configured on upstream resolvers, separately).

## Security hardening (recommended before production)

These are worth fixing before this fleet is trusted with real or
internet-facing traffic. None of them affect the HA/load-balancing logic
above — they're independent hardening items.

1. **Open ACL (`setACL({"0.0.0.0/0"})`).** This allows any source IP to
   query the resolver. This is normal/expected for an internal recursive
   resolver serving your whole network, but if these nodes are reachable
   from the public internet, an open resolver is a well-known DDoS
   amplification vector. Restrict to your actual client subnets, e.g.:
   ```lua
   setACL({"10.0.0.0/8", "192.168.0.0/16", "127.0.0.1/32"})
   ```
2. **Weak, plaintext web UI/API password (`admin123`).** Anyone who can
   reach TCP/8083 and knows (or guesses) this password gets read access to
   query stats and, depending on API permissions, live reconfiguration
   access. Recommended fixes:
   - Generate a strong password/API key (`dnsdist -c 'showVersion()'`
     environment aside, use `pwgen 32 1` or similar) and store it out of
     version control (e.g. via a secrets manager or a `.conf` file with
     `0600` permissions, not committed).
   - Bind the web server to a management-only interface/IP instead of
     `0.0.0.0`, e.g. `webserver("10.10.10.1:8083")`.
   - Consider adding `setWebserverConfig({password=..., apiKey=...,
     aclList={"10.10.10.0/24"}})` to also restrict by source.
3. **VRRP auth type `PASS`.** VRRPv2 "simple password" authentication is
   sent in near-plaintext on the wire and is officially deprecated in the
   VRRP spec — it deters accidental misconfiguration (two unrelated
   clusters colliding on the same VRID) but is not a real security
   boundary. If VRRP traffic crosses any untrusted segment, isolate it on
   a dedicated VLAN rather than relying on `auth_pass`.
4. **Consider TSIG or DoT/DoH** between dnsdist and clients/backends if
   confidentiality or backend authentication matters for your environment
   (not configured here — backend `newServer{}` blocks currently use plain
   UDP/53 to the Knot servers).
