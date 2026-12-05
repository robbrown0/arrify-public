"""Strict, portable evidence checks for the four-shard UI qualification layout."""
import re


IPHONE_SKIPS = frozenset({
    'LaunchTests/testTabletNewSearchLeavesPreviousDetail',
    'LaunchTests/testTabletSearchKeepsHeaderAndPlayerVisible',
    'LaunchTests/testTabletVolumeVisibleSliderStaysCenteredAfterLateLayoutAndRotation',
})
METHOD = re.compile(r'\w+/test\w+')


def expected_skips(device, methods):
    if device not in ('iPhone', 'iPad'):
        raise ValueError('Unknown UI device')
    return IPHONE_SKIPS.intersection(methods) if device == 'iPhone' else set()


def audit_results(log, expected, device):
    if (not expected or len(expected) != len(set(expected))
            or any(not isinstance(name, str) or not METHOD.fullmatch(name) for name in expected)):
        raise ValueError('Expected unique UI method identities')
    rows = re.findall(r"Test Case '-\[(?:ArrifyUITests\.)?(\w+) (test\w+)\]' (passed|skipped|failed)\b", log)
    names = [f'{suite}/{method}' for suite, method, _ in rows]
    if len(names) != len(set(names)) or set(names) != set(expected):
        raise ValueError('UI terminal results omit, duplicate or add a method')
    if any(status == 'failed' for _, _, status in rows):
        raise ValueError('A UI method failed')
    skipped = {f'{suite}/{method}' for suite, method, status in rows if status == 'skipped'}
    if skipped != expected_skips(device, expected):
        raise ValueError('Unexpected named UI skips')
    counts = re.findall(r'Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?'
                        r'(\d+) failures? \((\d+) unexpected\)', log)
    if (not counts or tuple(int(value or 0) for value in counts[-1]) != (len(expected), len(skipped), 0, 0)
            or '** TEST SUCCEEDED **' not in log):
        raise ValueError('Incomplete UI terminal summary')
    return sorted(skipped)
