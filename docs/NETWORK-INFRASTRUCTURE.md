# Network resilience: transport verification and operations

Checked 2026-12-04 UTC (2026-12-03 Eastern). This is a read-only assessment and
operator procedure for the stability candidate. No proxy, firewall, kernel,
WireGuard, DNS, or production service configuration was changed.

## What has actually been verified

The inspected home HTTPS proxy has an MPTCP listener. A same-host Linux connection
to that listener negotiated MPTCP: the remote key was received, the fallback flag
was clear, and one total subflow was reported. MP_CAPABLE counters increased;
MP_JOIN counters did not. This was a transport-only connection over loopback, with
no HTTP request, media transfer, or TLS qualification. It does **not** establish
public VPS support, iOS behavior, multiple subflows, or cellular handover.

Public endpoint kernel/build/configuration inventories and active connection
evidence remain unverified. No trusted VPS administration connection was available
in this workspace. Host addresses, installed versions, collection timestamps, and
the local security patch assessment are in the private operational handoff.

## Where Multipath applies

For `client → HTTPS proxy → WireGuard → backend`, MPTCP can terminate at the HTTPS
proxy. The proxy's backend connection is a separate transport connection; neither
the backend nor WireGuard needs to negotiate MPTCP for the client leg to benefit.
This is an architectural inference from TCP termination, not a measured property
of the deployed public path.

Additional subflows must reach the **same MPTCP endpoint** that holds the original
connection state. Independent VPS addresses, DNS failover, or a second server do
not provide MPTCP connection failover. Any L4 balancing/CDN layer needs a separate
compatibility assessment. [MPTCP deployment guidance](https://www.mptcp.dev/load-balancer.html)

TLS and HTTP/1.1 or HTTP/2 can run over the negotiated TCP connection. HTTP/3 uses
QUIC/UDP and must be measured separately; a successful HTTP/3 request is not proof
of MPTCP. Caddy supports `h1`, `h2`, and `h3`; retain the production protocol policy
until controlled comparisons justify a change. [Caddy protocols](https://caddyserver.com/docs/caddyfile/options#protocols),
[MPTCP and QUIC](https://www.mptcp.dev/faq.html#mptcp-vs-quic)

Arrify's URLSession policy does not configure AVPlayer's independent requests.
Neither a signed entitlement nor a configured `.handover` policy proves negotiated
use. Record the task's `isMultipath` and negotiated HTTP protocol where metrics
exist; otherwise record unknown. A false value on a QUIC or local-cache
transaction must not be labeled a failed TCP negotiation.
[Apple transaction metrics](https://developer.apple.com/documentation/foundation/urlsessiontasktransactionmetrics/ismultipath)

Apple documents server support and Wi-Fi Assist limitations, including background
cellular restrictions and data limits. Do not promise that background playback
will retain a connection through every handoff. Wireless Insights is a client
prediction service and requires no Arrify proxy changes.
[Apple Multipath guidance](https://developer.apple.com/documentation/foundation/improving-network-reliability-using-multipath-tcp),
[Wireless Insights](https://developer.apple.com/documentation/wirelessinsights)

## Listener configuration is different from kernel support

`net.mptcp.enabled=1` permits MPTCP sockets; it does not convert arbitrary TCP
listeners. Check the proxy's actual network namespace, build, and listener.
Container networking can differ from the host namespace.
[Linux MPTCP configuration](https://docs.kernel.org/networking/mptcp-sysctl.html),
[Linux setup](https://www.mptcp.dev/setup.html)

Go supports `ListenConfig.SetMultipathTCP` and `Dialer.SetMultipathTCP`, with TCP
fallback when unsupported. Their explicit settings override `GODEBUG`.
The inspected Go 1.27.3 source defaults listeners to MPTCP and dialers to TCP;
the inspected Caddy 2.11.9 source uses `net.ListenConfig` for ordinary HTTP
listeners without an explicit Multipath override. These facts explain the local
listener, but must not be extrapolated to an unknown VPS binary or plugin.
[Go API](https://pkg.go.dev/net#ListenConfig.SetMultipathTCP),
[Go 1.27.3 source](https://github.com/golang/go/blob/go1.27.3/src/net/dial.go),
[Caddy 2.11.9 listener setup](https://github.com/caddyserver/caddy/blob/v2.11.9/modules/caddyhttp/app.go)

Do not blanket-enable `GODEBUG=multipathtcp=1`: it also affects Go dialers and may
change unrelated backend traffic. A supported listener-only configuration, if
needed, must be reviewed against the installed Go source and existing settings.
Do not add private/LAN/WireGuard addresses as publicly advertised MPTCP endpoints.

## Read-only collection on each public endpoint

Run through an already trusted administrative connection. Keep outputs private;
socket, route, DNS, and firewall data can identify infrastructure and clients.
Record results separately for every termination point, IP family, and proxy
namespace. Run commands in that namespace where applicable.

```sh
date -u +%FT%TZ
uname -r
uname -v
sysctl net.mptcp.enabled net.mptcp.allow_join_initial_addr_port
rg 'CONFIG_(MPTCP|INET_MPTCP_DIAG)' "/boot/config-$(uname -r)"
caddy version
caddy build-info
# If Go is installed, this independently inspects the same binary:
go version -m "$(command -v caddy)"
ip mptcp endpoint show
ip mptcp limits show
sudo ss -M -l -n -p
sudo ss -M -i -n state established
nstat -asz | rg '^MPTcpExt'
```

For a containerized Caddy, obtain `caddy version` and `caddy build-info` inside the
existing container. Determine its PID and network mode using narrow `docker
inspect` fields, then use `nsenter -t PID -n` for the network commands. Do not dump
container environments or service units containing credentials. Inspect only the
`GODEBUG` entry and any explicit listener overrides locally.

Also review, without changing them:

- Public A/AAAA records, actual listener bindings, IPv4 and IPv6 routes, any L4
  proxy/CDN, and whether all subflows reach the same socket endpoint.
- Host, container, and provider firewalls for TCP-option stripping/filtering and
  additional client-initiated subflows on the existing HTTPS port. Opening new
  ports or advertising extra server addresses is not inherently required.
- Current TLS/ALPN and HTTP protocols, normal authenticated request behavior,
  ranged media GET support, and response/transfer timing. Do not publish headers,
  authenticated URLs, packet captures, or media bodies.
- Existing WireGuard routes/MTU, request errors, retransmission deltas, and backend
  latency independently of client MPTCP. No endpoint-selection policy changes.

## Evidence needed to pass transport acceptance

1. Snapshot counters, UTC time, proxy build, network namespace and active listener.
2. On a physical entitled iPhone, perform an eligible Arrify request with Wi-Fi and
   cellular available. Correlate sanitized task metrics with the test interval.
3. Inspect the associated established MPTCP connection during the transfer. A
   successful MP_CAPABLE exchange proves negotiation; a subsequent MP_JOIN and
   additional subflow prove another path was established. Record active subflow
   counts rather than assuming Wi-Fi/cellular overlap.
4. Transition Wi-Fi/cellular while continuing the same eligible transfer. Measure
   continuity, bytes, stall time, and connection reuse. Repeat in both directions,
   on IPv4/IPv6 where available, and with foreground/background differences.
5. Compare Multipath enabled/disabled and a server without MPTCP. Ordinary TCP
   fallback must complete without adding a second mutating playback command.
   Evaluate HTTP/3 independently instead of globally disabling it to force a pass.

Counters are namespace-wide and cumulative; deltas alone cannot identify an
Arrify request. Combine them with a controlled test window, socket information,
and client metrics. `ss -M` listener presence is not enough. On Linux 5.16+, a
successful `MPTCP_INFO` read can help distinguish an active MPTCP connection from
fallback; newer kernels additionally expose `TCP_IS_MPTCP`. Subflow total and
additional-subflow fields have different meanings.
[MPTCP diagnostics](https://www.mptcp.dev/debugging.html),
[MPTCP socket information](https://www.mptcp.dev/mptcp-info.html)

No public endpoint negotiation, physical iPhone handover, dual-radio subflow,
physical CarPlay, or cellular data/battery result has passed through this audit.

## Deployment prerequisites and rollback

Before enabling or expanding public listeners, verify the **running** vendor
kernel includes applicable TCP/MPTCP security fixes. Checking a major kernel
version or an installed-but-not-booted package is insufficient. Ubuntu currently
identifies CVE-2026-98432 and lists fixed package versions; the issue is in IPv4
TCP handling and must not be dismissed merely by disabling MPTCP. Check the
applicable distribution/flavor and any livepatch evidence.
[Ubuntu advisory](https://ubuntu.com/security/CVE-2026-98432),
[Go security-team discussion](https://github.com/golang/go/issues/82717)

Any required proxy/runtime/kernel/firewall change remains an operator-reviewed
proposal. First record exact configuration files, image/binary digest, environment
overrides, namespace settings, and health/negotiation baseline in private backups.
Validate a staging or isolated listener before scheduling production maintenance.
Use the existing deployment/backup process and retain TLS/authentication/routing.

Rollback a future proxy change by restoring the recorded proxy image/binary and
the specific configuration or environment overrides, then using its established
restart/deployment process during authorized maintenance. Verify ordinary HTTPS,
range responses, playback commands, and TCP fallback afterward. Restore only
settings changed by that operation; do not flush firewall rules, reset all MPTCP
endpoints, or restart WireGuard as a blanket fix. Keep security kernel fixes in
place. Client Multipath and prediction controls can be disabled independently
without discarding valid cached media. This assessment itself needs no rollback
because it made no production changes.
