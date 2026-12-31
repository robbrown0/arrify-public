# MusicBrainz metadata fallback

The standalone request helper's shared metadata transport can use the Headphones
VIP MusicBrainz mirror during public-service outages. Public MusicBrainz remains
primary. A successful primary probe ends failover automatically; it does not
wait for a service restart or a manually selected provider. This change only
fetches metadata JSON. It adds no media transfers, indexer calls, or download
routing changes.

Configuration is optional. Without a configuration file, the existing primary
retry behavior remains. Set `ARRIFY_METADATA_FALLBACK_CONFIG`, or use
`headphones.json` inside `ARRIFY_METADATA_STATE`. The file must be a regular,
non-symlink file readable by the service, with no group/other permissions (0600).
Provision it privately; never put account or proxy credentials in source control.

The JSON has `enabled: true`, `username`, `password`, and a `proxy` object with
`host`, `port`, `username`, and `password`. These are the existing VIP account
credentials, separate from the ordinary MusicBrainz account. The proxy is the
existing authenticated VPN HTTP proxy. Both public probes and mirror lookups use
that proxy when fallback is enabled. A failed proxy or a NO_PROXY bypass is an
error, with no direct-network retry.

All calls retain the public `/ws/2/` request and JSON format. The only alternate
host is `https://musicbrainz.codeshy.com`. Basic authentication is attached only
to that host. Redirects are refused, TLS certificates are validated, and caller
Authorization, Proxy-Authorization, Cookie, and Host headers are stripped.

The fresh cache is checked first. A transient primary error (429/500/502/503/504,
connection failure, timeout, or malformed response) records the primary's
cooldown, then tries the mirror once within the caller's deadline. An active
primary cooldown permits the mirror immediately. Once that cooldown expires,
the next uncached request probes the primary first. Empty valid search results
and public 404 responses retain their ordinary meaning and do not trigger a
mirror search. A missing record on the mirror during a primary outage defers
metadata resolution rather than claiming the primary has no such record.

Search and lookup circuits are independent for both providers. Cross-process
locking enforces the existing public minimum of 1.5 seconds and a conservative
four seconds between mirror calls. Both providers honor Retry-After. Rejected
mirror credentials receive a one-hour cooldown; failure of the mirror never
prevents the next eligible public probe. Successful metadata is cached under
the canonical public request URL after releasing the provider lock, preserving
the SQLite contention fix. A permitted stale-cache result does not mark either
provider as recovered.

The health snapshot preserves primary status/lanes and adds a sanitized fallback
status, the last successful provider, and effective per-lane availability. It
never contains credentials, proxy URLs, or raw exception text.

Validation: `PYTHONPATH=request-bridge python3 -m unittest -v
 tests.test_metadata_fallback tests.test_helper_sql_contention` (on one line).
Tests simulate primary failure/recovery, both providers failing, independent
cooldowns, pacing, empty and missing results, private configuration, credential
isolation, proxy bypass rejection, redirects, and cache writes outside the lock.
Live canaries query metadata only, with isolated state and cache.

To disable fallback, privately set `enabled` to false; primary requests retain
the configured VPN proxy. An explicitly configured file is required: removing
it fails closed instead of permitting a direct connection. Existing installations
with no explicit configuration retain their original primary-only behavior.
Credentials are read for each request so
rotation does not require a restart. Updating the Python code itself requires
restarting only its helper processes; the player/native clients are unaffected.
