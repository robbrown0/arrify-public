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
import tempfile
import uuid


def verified_symbols(symbols):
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
        actual = subprocess.check_output(["xcrun", "dwarfdump", "--uuid", str(path)], text=True, stderr=subprocess.PIPE)
        for arch, binary in rows:
            binary = str(uuid.UUID(binary)).upper()
            verified = {(a, u.upper()) for u, a in re.findall(r"UUID: ([0-9A-Fa-f-]{36}) \(([^)]+)\)", actual)}
            if (arch, binary) not in verified: raise ValueError("Symbol UUID mismatch")
            if binary in index and index[binary] != (path, arch): raise ValueError("Ambiguous binary UUID")
            index[binary] = (path, arch)
    return manifest, index


def symbolicate(report, symbols):
    _, index = verified_symbols(symbols)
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
                # MetricKit supplies an image offset, not a runtime address with
                # load address zero. Use the explicit mode supported since Xcode 13.3.
                symbol = subprocess.check_output(["xcrun", "atos", "-o", str(path), "-arch", arch, "-offset", hex(offset)], text=True, stderr=subprocess.PIPE).strip()
                row["symbol"] = symbol[:1000]
                row["resolved"] = bool(symbol) and re.match(r"^(?:0x[0-9a-fA-F]+|\?{3})(?:\s|$)", symbol) is None
            output["frames"].append(row)
        result.append(output)
    return result


def validate_archived_main(binary, symbols):
    """Exercise exact archived symbols with a generated frame, never a crash report.

    nm supplies the known link-time _main address; otool supplies __TEXT's base.
    Passing their difference through the normal offset symbolicator also checks
    its atos offset convention. No application code is executed.
    """
    manifest, index = verified_symbols(symbols)
    rows = manifest.get("exportedUUIDs", {}).get(binary.name)
    if not rows:
        raise ValueError("Missing exported main executable UUIDs")
    actual = subprocess.check_output(["xcrun", "dwarfdump", "--uuid", str(binary)], text=True, stderr=subprocess.PIPE)
    archived = {(a, u.upper()) for u, a in re.findall(r"UUID: ([0-9A-Fa-f-]{36}) \(([^)]+)\)", actual)}
    proof = {"schema": 1, "purpose": "synthetic-release-symbolication-validation", "realCrash": False,
             "source": manifest["source"], "build": manifest["build"], "version": manifest["version"],
             "archivedBinarySHA256": hashlib.sha256(binary.read_bytes()).hexdigest(), "frames": []}
    for arch, binary_uuid in rows:
        binary_uuid = str(uuid.UUID(binary_uuid)).upper()
        if (arch, binary_uuid) not in archived or binary_uuid not in index or index[binary_uuid][1] != arch:
            raise ValueError("Synthetic validation binary UUID mismatch")
        path, _ = index[binary_uuid]
        names = subprocess.check_output(["xcrun", "nm", "-arch", arch, "-n", str(path)], text=True, stderr=subprocess.PIPE)
        addresses = {int(a, 16) for a in re.findall(r"^([0-9a-fA-F]{1,16})\s+[Tt]\s+_main\s*$", names, re.M)}
        if len(addresses) != 1:
            raise ValueError("Missing unique known main text symbol")
        address = addresses.pop()
        commands = subprocess.check_output(["xcrun", "otool", "-arch", arch, "-l", str(binary)], text=True, stderr=subprocess.PIPE)
        segments = []
        for block in re.split(r"(?m)^Load command \d+\s*$", commands):
            header = block.split("Section", 1)[0]
            if re.search(r"(?m)^\s*cmd LC_SEGMENT_64\s*$", header) and re.search(r"(?m)^\s*segname __TEXT\s*$", header):
                start = re.search(r"(?m)^\s*vmaddr (0x[0-9a-fA-F]+)\s*$", header)
                size = re.search(r"(?m)^\s*vmsize (0x[0-9a-fA-F]+)\s*$", header)
                if start and size: segments.append((int(start[1], 16), int(size[1], 16)))
        if len(segments) != 1 or not segments[0][0] <= address < sum(segments[0]):
            raise ValueError("Known main symbol is outside the archived text segment")
        offset = address - segments[0][0]
        with tempfile.TemporaryDirectory() as temporary:
            report = Path(temporary) / "synthetic-validation.json"
            report.write_text(json.dumps([{"kind": "appLaunch", "frames": [{"binaryUUID": binary_uuid, "offset": offset}]}]))
            result = symbolicate(report, symbols)
        frame = result[0]["frames"][0]
        # Retain neither source paths nor atos text; only the proven known name.
        if not frame["resolved"] or not re.match(r"^main\s+\(in " + re.escape(binary.name) + r"\)(?:\s|$)", frame.get("symbol", "")):
            raise ValueError("Synthetic known main frame did not resolve correctly")
        proof["frames"].append({"architecture": arch, "binaryUUID": binary_uuid, "offset": offset,
                                "expectedSymbol": "main", "resolved": True,
                                "symbolSHA256": hashlib.sha256(path.read_bytes()).hexdigest()})
    return proof


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--symbols", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output.write_text(json.dumps(symbolicate(args.report, args.symbols), indent=2) + "\n")
    print("Symbolication finished; detailed output remains private. Unmatched UUIDs are marked unresolved.")


if __name__ == "__main__": main()
