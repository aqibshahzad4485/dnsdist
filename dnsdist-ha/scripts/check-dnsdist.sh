#!/bin/bash
# ---------------------------------------------------------------------------
# check-dnsdist.sh
# keepalived vrrp_script health check for dnsdist.
# Deploy identically to: /usr/local/bin/check-dnsdist.sh on every node
# (DNSDist-A1, DNSDist-A2, DNSDist-B1, DNSDist-B2). Must be executable
# (chmod +x) and owned by root (script_user root in keepalived.conf).
# ---------------------------------------------------------------------------

# 1. Verify the dnsdist process/unit is active
systemctl is-active --quiet dnsdist || exit 1

# 2. Verify dnsdist is actually bound to and listening on UDP/53
ss -lnup | grep -q ":53 " || exit 1

# 3. Verify dnsdist can resolve a health-check name via itself (end-to-end
#    proof that the process is not just running, but actually serving DNS)
dig @127.0.0.1 _dns-health.domain.local A +time=1 +tries=1 >/dev/null 2>&1 || exit 1

exit 0
