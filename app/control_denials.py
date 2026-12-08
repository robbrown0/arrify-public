"""Bounded, identifier-free evidence for remote-control refusals only."""
from collections import deque
import logging
import threading
import time


class ControlDenialLog:
    ENDPOINTS = {
        '/api/v1/native/local-presence': 'local-presence',
        '/api/v1/native/remote-media': 'remote-media',
        '/api/v1/native/remote-media/extension': 'remote-extension',
        '/api/v1/native/live-activity': 'live-activity',
    }
    ACTIONS = {'challenge', 'publish', 'read', 'register', 'control', 'receipt', 'verify', 'end', 'stop'}
    CODES = {'local_network_required', 'owner_session_required', 'account_unavailable',
             'unauthenticated', 'invalid_grant', 'playback_changed', 'rate_limited'}
    REASONS = {'presence-unavailable', 'presence-owner-mismatch', 'same-owner-session',
               'binding-unavailable', 'binding-mismatch'}

    def __init__(self, clock=time.monotonic, emit=None):
        self.clock = clock
        self.emit = emit or logging.getLogger(__name__).warning
        self.lock = threading.Lock()
        self.recent = deque(maxlen=12)

    def record(self, path, data, status, code, reason=None):
        endpoint = self.ENDPOINTS.get(path)
        if endpoint is None or status not in {401, 403, 409, 429}:
            return
        action = data.get('action') if isinstance(data, dict) else None
        action = action if isinstance(action, str) and action in self.ACTIONS else 'other'
        code = code if isinstance(code, str) and code in self.CODES else 'other'
        reason = reason if isinstance(reason, str) and reason in self.REASONS else 'unspecified'
        signature = (endpoint, action, status, code, reason)
        now = self.clock()
        with self.lock:
            while self.recent and now - self.recent[0][0] >= 60:
                self.recent.popleft()
            # At most twelve lines/minute process-wide, one per signature/10s.
            if len(self.recent) >= 12 or any(now - at < 10 and previous == signature for at, previous in self.recent):
                return
            self.recent.append((now, signature))
        # Diagnostic failure must never change a refusal response or authorization.
        try:
            self.emit('native-control-denied endpoint=%s action=%s status=%s code=%s reason=%s', *signature)
        except Exception:
            pass


control_denials = ControlDenialLog()
