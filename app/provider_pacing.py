"""Cross-process spacing and quotas for public metadata providers.

All callers for a provider must mount the same ARRIFY_METADATA_STATE directory.
No account credentials or request contents are written to this directory.
"""
import contextlib
import fcntl
import json
import math
import os
import re
import time
import uuid
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
from pathlib import Path
from urllib.error import HTTPError

MINIMUM_INTERVAL_SECONDS = 4.0
HARDCOVER_DAILY_LIMIT = 5000


class ProviderDeferred(RuntimeError):
    def __init__(self, provider, seconds, reason):
        self.provider = provider
        self.retry_after = max(1, math.ceil(seconds))
        self.reason = reason
        super().__init__(f'{provider} deferred; retry in {self.retry_after} seconds ({reason})')


def state_directory(fallback):
    return Path(os.environ.get('ARRIFY_METADATA_STATE') or fallback)


def _save(path, value):
    temporary = path.with_name(path.name + '.' + uuid.uuid4().hex + '.tmp')
    try:
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o660)
        with os.fdopen(fd, 'w') as handle:
            json.dump(value, handle)
            handle.flush()
            os.fsync(handle.fileno())
        temporary.chmod(0o660)
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def _retry_after(headers, now):
    value = headers.get('retry-after', '')
    try:
        seconds = float(value)
        return max(0, seconds) if math.isfinite(seconds) else 0
    except (ValueError, TypeError):
        try:
            return max(0, parsedate_to_datetime(value).timestamp() - now)
        except (ValueError, TypeError, OverflowError):
            return 0


class _Slot:
    def __init__(self, provider, state, clock, cost):
        self.provider, self.state, self.clock, self.cost = provider, state, clock, cost

    def rollover(self):
        if self.provider == 'hardcover':
            day = datetime.fromtimestamp(self.clock.time(), timezone.utc).date().isoformat()
            if self.state['day'] != day:
                # Conservatively charge an in-flight attempt to both days.
                self.state.update(day=day, used=self.cost, daily_reset=0)

    def observe(self, headers):
        """Record provider cooldown/quota headers without saving the response."""
        headers = {str(k).lower(): str(v) for k, v in (headers or {}).items()}
        now = self.clock.time()
        self.rollover()
        delay = _retry_after(headers, now)
        if delay:
            self.state['not_before'] = max(self.state.get('not_before', 0), now + delay)
        if self.provider != 'hardcover':
            return
        remaining = headers.get('x-ratelimit-daily-remaining')
        modern = re.search(r'"daily"\s*;\s*r=(\d+)\s*;\s*t=(\d+)', headers.get('ratelimit', ''))
        if modern:
            remaining = modern[1]
            self.state['daily_reset'] = now + int(modern[2])
        if remaining is not None and str(remaining).isdigit():
            used = HARDCOVER_DAILY_LIMIT - min(HARDCOVER_DAILY_LIMIT, int(remaining))
            self.state['used'] = max(self.state.get('used', 0), used)


@contextlib.contextmanager
def provider_slot(provider, directory, *, deadline=None, cost=1, clock=time):
    """Reserve an actual attempt, including retries, under one provider lock.

Hardcover cost is the number of top-level GraphQL fields, including aliases.
Callers must reserve that cost before sending; response headers also account
for requests made by other tools using the same Hardcover account.
"""
    if provider not in ('musicbrainz', 'hardcover'):
        raise ValueError('Unknown metadata provider')
    if isinstance(cost, bool) or not isinstance(cost, int) or cost < 1:
        raise ValueError('A positive request cost is required')
    directory = Path(directory)
    directory.mkdir(mode=0o770, parents=True, exist_ok=True)
    deadline = clock.monotonic() + 40 if deadline is None else deadline
    lock_path = directory / (provider + '.pacing.lock')
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o660)
    with os.fdopen(fd, 'a') as lock:
        if os.stat(lock_path).st_uid == os.getuid():
            os.chmod(lock_path, 0o660)
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if clock.monotonic() >= deadline:
                    raise ProviderDeferred(provider, 4, 'busy')
                clock.sleep(min(.05, max(0, deadline - clock.monotonic())))
        try:
            path = directory / (provider + '.pacing.json')
            try:
                state = json.loads(path.read_text()) if path.exists() else {}
                if not isinstance(state, dict):
                    raise ValueError('Invalid provider state')
                for key in ('last_request', 'last_finished', 'lease_until', 'not_before', 'used', 'daily_reset'):
                    value = state.get(key, 0)
                    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
                        raise ValueError('Invalid provider state')
                if not isinstance(state.get('used', 0), int):
                    raise ValueError('Invalid provider quota')
            except (OSError, ValueError):
                raise ProviderDeferred(provider, 60, 'state unavailable') from None
            now = clock.time()
            today = datetime.fromtimestamp(now, timezone.utc).date()
            if provider == 'hardcover':
                if state.get('day') != today.isoformat():
                    state.update(day=today.isoformat(), used=0, daily_reset=0)
                if state['used'] + cost > HARDCOVER_DAILY_LIMIT:
                    midnight = datetime.combine(today + timedelta(days=1), datetime.min.time(), timezone.utc).timestamp()
                    raise ProviderDeferred(provider, max(midnight, state.get('daily_reset', 0)) - now, 'daily quota')
            wait = max(0, max(state.get('last_request', 0), state.get('last_finished', 0)) + MINIMUM_INTERVAL_SECONDS - now,
                       state.get('not_before', 0) - now, state.get('lease_until', 0) - now)
            if clock.monotonic() + wait >= deadline:
                raise ProviderDeferred(provider, max(wait, 1), 'cooldown')
            if wait:
                clock.sleep(wait)
            # A queued attempt belongs to the day it actually starts on.
            if provider == 'hardcover':
                started_day = datetime.fromtimestamp(clock.time(), timezone.utc).date().isoformat()
                if state['day'] != started_day:
                    state.update(day=started_day, used=0, daily_reset=0)
            state['last_request'] = clock.time()
            # A crashed process may have sent a request without reaching its
            # finalizer. Its lease covers the wait deadline plus bounded I/O.
            state['lease_until'] = clock.time() + max(0, deadline - clock.monotonic()) + 64
            if provider == 'hardcover':
                state['used'] += cost
            _save(path, state)  # Reserve durably before making any external request.
            slot = _Slot(provider, state, clock, cost)
            try:
                if clock.monotonic() >= deadline:
                    raise ProviderDeferred(provider, 4, 'deadline')
                yield slot
            except HTTPError as exc:
                slot.observe(exc.headers)
                raise
            finally:
                slot.rollover()
                state.update(last_finished=clock.time(), lease_until=0)
                # Spacing after completion also prevents slow disk writes
                # from turning delayed reservations into a request burst.
                _save(path, state)
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
