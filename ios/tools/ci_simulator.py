#!/usr/bin/env python3
"""Select an available CI device on exactly the requested simulator runtime."""
import argparse
import json
import sys


def select_device(payload: dict, family: str, runtime: str) -> dict:
    if family not in ('iPhone', 'iPad'):
        raise ValueError(f'Unsupported device family: {family}')
    devices = payload.get('devices', {}).get(runtime, [])
    choices = [d for d in devices if d.get('isAvailable') is True
               and isinstance(d.get('name'), str) and d['name'].startswith(family)
               and isinstance(d.get('udid'), str) and d['udid']]
    if not choices:
        raise ValueError(f'No available {family} on required runtime {runtime}; refusing fallback')
    return min(choices, key=lambda d: (d['name'], d['udid']))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--family', choices=('iPhone', 'iPad'), required=True)
    parser.add_argument('--runtime', required=True)
    args = parser.parse_args()
    device = select_device(json.load(sys.stdin), args.family, args.runtime)
    print(f'Selected CI simulator: runtime={args.runtime} family={args.family} '
          f'name={device["name"]} udid={device["udid"]}', file=sys.stderr)
    print(device['udid'])


if __name__ == '__main__':
    main()
