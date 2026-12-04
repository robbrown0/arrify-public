#!/usr/bin/env python3
"""Symbolicate sanitized MetricKit offsets on a disposable macOS runner.

Never substitute symbols from a rebuild. Unknown UUIDs remain explicitly unresolved.
Input is a JSON array from Arrify's sanitized MetricKit export, not arbitrary code.
"""
import argparse
import hashlib
import json
import math
import re
from pathlib import Path
import subprocess
import uuid


def symbolicate(report, symbols):
    manifest = json.loads((symbols / "manifest.json").read_text())
    index = {}
    for relative, rows in manifest["symbolUUIDs"].items():
        candidate = symbols / relative
        path = candidate.resolve()
        if not path.is_relative_to(symbols.resolve()) or any(p.is_symlink() for p in (candidate, *candidate.parents)):
            raise ValueError("Invalid symbol path")
        expected = manifest["files"].get(relative)
        if not expected or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError("Symbol checksum mismatch")
        actual = subprocess.check_output(["xcrun", "dwarfdump", "--uuid", str(path)], text=True)
        for arch, binary in rows:
            binary = str(uuid.UUID(binary)).upper()
            verified = {(a, u.upper()) for u, a in re.findall(r"UUID: ([0-9A-Fa-f-]{36}) \(([^)]+)\)", actual)}
            if (arch, binary) not in verified: raise ValueError("Symbol UUID mismatch")
            if binary in index and index[binary] != (path, arch): raise ValueError("Ambiguous binary UUID")
            index[binary] = (path, arch)
    if report.stat().st_size > 1024 * 1024:
        raise ValueError("Report exceeds diagnostic export bound")
    records = json.loads(report.read_text())
    if not isinstance(records, list) or len(records) > 256:
        raise ValueError("Expected sanitized MetricKit records")
    result = []
    for record in records:
        if record.get("kind") not in ("crash", "hang", "cpuException", "memoryException", "diskWriteException", "appLaunch"):
            continue
        output = {"kind": record["kind"], "frames": []}
        for key in ("collectedStart", "collectedEnd", "receivedAt"):
            if isinstance(record.get(key), (int, float)) and math.isfinite(record[key]): output[key] = record[key]
        for frame in record.get("frames", [])[:64]:
            binary = str(uuid.UUID(frame["binaryUUID"])).upper()
            offset = frame.get("offset")
            if type(offset) is not int or not 0 <= offset < 2 ** 64:
                raise ValueError("Invalid binary offset")
            row = {"binaryUUID": binary, "offset": offset, "resolved": False}
            for key in ("thread", "depth", "parent"):
                if type(frame.get(key)) is int and 0 <= frame[key] < 128: row[key] = frame[key]
            if type(frame.get("attributed")) is bool: row["attributed"] = frame["attributed"]
            if binary in index:
                path, arch = index[binary]
                symbol = subprocess.check_output(["xcrun", "atos", "-o", str(path), "-arch", arch, "-l", "0", hex(offset)], text=True).strip()
                row["symbol"] = symbol[:1000]
                row["resolved"] = bool(symbol) and re.fullmatch(r"0x[0-9a-fA-F]+", symbol) is None
            output["frames"].append(row)
        result.append(output)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--symbols", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output.write_text(json.dumps(symbolicate(args.report, args.symbols), indent=2) + "\n")
    print("Symbolication finished; detailed output remains private. Unmatched UUIDs are marked unresolved.")


if __name__ == "__main__": main()
