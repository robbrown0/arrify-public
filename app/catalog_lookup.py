"""Request-scoped, bounded lookup stages; no paths or storage in this observer."""
from contextlib import contextmanager
import threading


LOOKUP_STAGES = frozenset(('lookup-lock', 'lookup-open', 'lookup-query', 'lookup-sources',
                           'lookup-path', 'lookup-stat', 'lookup-exclusions'))
_local = threading.local()


@contextmanager
def observe_lookup(mark):
    previous = getattr(_local, 'mark', None)
    _local.mark = mark
    try:
        yield
    finally:
        if previous is None:
            del _local.mark
        else:
            _local.mark = previous


def mark_lookup_stage(stage):
    if stage not in LOOKUP_STAGES:
        raise ValueError('Unknown catalog lookup stage')
    mark = getattr(_local, 'mark', None)
    if mark is not None:
        mark(stage)
