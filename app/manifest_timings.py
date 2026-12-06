"""Bounded manifest evidence; request threads never perform diagnostic disk I/O."""
from collections import deque
from contextlib import contextmanager
import json
import os
from pathlib import Path
import secrets
import threading
import time
from .catalog_lookup import LOOKUP_STAGES


STAGES = frozenset(('authorization', 'admission', 'queue', 'lookup', 'revision', 'mime',
                    'prepare', 'size', 'grant', 'duration', 'metadata', 'complete'))


class ManifestTimings:
    def __init__(self, clock=time.monotonic, wall=time.time, capacity=64, directory=None):
        self.clock, self.wall, self.capacity = clock, wall, capacity
        self.lock = threading.Lock()
        self.active = {}
        self.recent = deque(maxlen=capacity)
        self.sequence = 0
        self.dropped = 0
        self.directory = Path(directory) if directory is not None else None
        self.storage_status = 'disabled' if self.directory is None else 'pending'
        self.dirty = threading.Event()
        self.stopped = threading.Event()
        self.worker = None
        if self.directory is not None:
            self.worker = threading.Thread(target=self._persist_loop, name='manifest-evidence', daemon=True)
            self.worker.start()

    @contextmanager
    def request(self, current_only, queue_ms=0):
        trace = _Trace(self, current_only, queue_ms)
        with self.lock:
            self.sequence += 1
            trace.ticket = self.sequence
            if len(self.active) < self.capacity:
                self.active[trace.ticket] = trace
            else:
                self.dropped += 1
        self.dirty.set()
        outcome = 'failed'
        try:
            yield trace
            outcome = 'complete'
        finally:
            with self.lock:
                trace._mark('complete')
                self.active.pop(trace.ticket, None)
                self.recent.append(trace._snapshot(outcome))
            self.dirty.set()

    def snapshot(self):
        with self.lock:
            return {'status': 'complete', 'dropped': self.dropped,
                    'active': [trace._snapshot('pending') for trace in self.active.values()],
                    'recent': list(self.recent)}

    def health(self):
        # Public health stays aggregate. Detailed timing stays in a private file.
        with self.lock:
            stages = {}
            for trace in self.active.values(): stages[trace.stage] = stages.get(trace.stage, 0) + 1
            return {'status': 'complete', 'active': len(self.active), 'recent': len(self.recent),
                    'dropped': self.dropped, 'active_stages': stages, 'storage': self.storage_status}

    def close(self):
        self.stopped.set()
        if self.worker is not None: self.worker.join(timeout=1)

    def _persist_loop(self):
        while not self.stopped.wait(1): self._persist_once()
        self._persist_once()

    def _persist_once(self):
        if self.directory is None or not self.dirty.is_set(): return
        self.dirty.clear()
        temporary = None
        try:
            data = json.dumps(self.snapshot(), separators=(',', ':')).encode()
            if len(data) > 128 * 1024: raise ValueError('Manifest evidence exceeds bound')
            self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
            temporary = self.directory / ('manifest-' + secrets.token_hex(8) + '.tmp')
            fd = os.open(temporary, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, 'wb') as stream:
                stream.write(data); stream.flush(); os.fsync(stream.fileno())
            os.replace(temporary, self.directory / 'native-manifests.json')
            with self.lock: self.storage_status = 'ready'
        except (OSError, ValueError):
            with self.lock: self.storage_status = 'failed'
        finally:
            if temporary is not None:
                try: temporary.unlink(missing_ok=True)
                except OSError: pass


class _Trace:
    def __init__(self, owner, current_only, queue_ms):
        self.owner = owner
        self.current_only = current_only is True
        self.queue_ms = max(0, min(86_400_000, int(queue_ms)))
        self.ticket = 0
        self.started = self.changed = owner.clock()
        self.timestamp = int(owner.wall())
        self.stage = 'authorization'
        self.times = {}
        self.lookup_times = {}
        self.lookup_stage = None
        self.lookup_changed = self.changed

    @staticmethod
    def _ms(seconds):
        return max(0, min(86_400_000, int(seconds * 1000)))

    def _mark(self, stage):
        now = self.owner.clock()
        if self.lookup_stage is not None:
            self.lookup_times[self.lookup_stage] = self.lookup_times.get(self.lookup_stage, 0) + max(0, now - self.lookup_changed)
            self.lookup_stage = None
        self.times[self.stage] = self.times.get(self.stage, 0) + max(0, now - self.changed)
        self.stage, self.changed = stage, now

    def mark(self, stage):
        if stage not in STAGES:
            raise ValueError('Unknown manifest stage')
        with self.owner.lock:
            self._mark(stage)
        self.owner.dirty.set()

    def mark_lookup(self, stage):
        if stage not in LOOKUP_STAGES:
            raise ValueError('Unknown catalog lookup stage')
        with self.owner.lock:
            if self.stage != 'lookup':
                raise ValueError('Lookup observer outside lookup stage')
            now = self.owner.clock()
            if self.lookup_stage is not None:
                self.lookup_times[self.lookup_stage] = self.lookup_times.get(self.lookup_stage, 0) + max(0, now - self.lookup_changed)
            self.lookup_stage, self.lookup_changed = stage, now
        self.owner.dirty.set()

    def _snapshot(self, outcome):
        now = self.owner.clock()
        times = dict(self.times)
        times[self.stage] = times.get(self.stage, 0) + max(0, now - self.changed)
        result = {'at': self.timestamp,
                'current_only': self.current_only, 'queue_ms': self.queue_ms, 'stage': self.stage,
                'outcome': outcome, 'elapsed_ms': self._ms(now - self.started),
                'stages_ms': {key: self._ms(value) for key, value in times.items()}}
        lookup_times = dict(self.lookup_times)
        if self.lookup_stage is not None:
            lookup_times[self.lookup_stage] = lookup_times.get(self.lookup_stage, 0) + max(0, now - self.lookup_changed)
        if lookup_times:
            result['lookup_stages_ms'] = {key: self._ms(value) for key, value in lookup_times.items()}
        return result
