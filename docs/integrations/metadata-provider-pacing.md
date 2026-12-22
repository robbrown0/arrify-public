# Metadata provider pacing

MusicBrainz and Hardcover attempts start at least four seconds apart **per
provider across all callers**. Retries use the same gate. Longer `Retry-After`
values persist across callers and restarts. Cached results do not consume a
slot. Playback, catalog and account locks are not needed by this gate.

Hardcover additionally reserves the top-level GraphQL query cost against a
5,000-per-UTC-day allowance. Callers supply `cost`, counting aliases separately.
Daily response headers also account for traffic from other clients of the same
account. The token must grant only `read:catalog`. The optional `HardcoverAPI`
client requires an explicit authenticated VPN proxy and never falls back to
direct access. It does not replace the audiobook provider or change book IDs.

## Deployment contract

This is a coordinated **server-only** rollout. Updating one process's interval
does not establish a limit for a shared public IP. The rollout owner must:

1. Bind the same host state directory into the player, requests service and
   background discovery service. Set `ARRIFY_METADATA_STATE` to that container
   path in each service. Example Compose files use `/metadata`.
2. Make the shared directory writable by the existing service UID/GID. Keep
   directory group inheritance when host maintenance workers also use it;
   preserve existing `state.json` and `provider.lock` circuit-breaker data.
3. Package `app/__init__.py` and `app/provider_pacing.py` in helper images,
   including background discovery. `Dockerfile.requests` does this for the
   requests image. Existing bind-mounted helper overrides must be updated or
   removed as part of this same rollout, so an older file cannot mask the gate.
4. Give the host exact-song acquisition worker the same shared state directory
   and the immutable `app` package containing `provider_pacing.py` on its
   `PYTHONPATH`; update its deployed `metadata_transport.py` together with it.
   Do not restart an old helper with a new adapter and a missing common module.
5. For any Hardcover caller, provision the private catalog-only token separately,
   configure its existing VPN proxy and the same per-provider state directory.
   Do not put credentials in source, Compose examples, logs or browser code.

The native app, existing library mappings, listening progress and personal data
are outside this change. Review and production deployments retain their own
credentials; callers sharing a public IP must still share its provider gate.
If the deployments use different machines, use a common egress service rather
than unrelated local directories.

## Validation

`tests/test_provider_pacing.py` launches real player, discovery and acquisition
call paths in three separate processes against stubbed HTTP responses, then
checks their actual request start times are four seconds apart. It also covers
shared provider backoff, independent provider queues, deadline rejection, UTC
quota rollover, corrupted-state refusal and authenticated proxy-only Hardcover
catalog access. No live provider requests are needed by those tests.

Before promotion, verify every deployed caller's state mapping, keep the
current server owner's rollout/backup procedure, and observe aggregate request
spacing. Global provider overload can still produce HTTP 503 responses even
when the local rate is below the provider's published limit.
