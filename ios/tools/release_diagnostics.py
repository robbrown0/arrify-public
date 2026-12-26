#!/usr/bin/env python3
"""Retain exact release symbols privately; never upload them as public Actions artifacts.

Archive checkpoint runs before export. Export checkpoint verifies every app/extension
UUID against its dSYM and the archive, before the existing upload command can run.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request

from symbolicate_diagnostics import validate_archived_main


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.PIPE).strip()


def uuids(path):
    rows = re.findall(r"^UUID: ([0-9A-Fa-f-]{36}) \(([^)]+)\)", run("xcrun", "dwarfdump", "--uuid", str(path)), re.M)
    if not rows:
        raise ValueError("Missing binary UUIDs")
    return sorted({(arch, value.upper()) for value, arch in rows})


def executables(app):
    result = {}
    for plist in sorted(app.rglob("Info.plist")):
        if plist.parent.suffix not in (".app", ".appex", ".framework"):
            continue
        info = plistlib.loads(plist.read_bytes())
        name = info.get("CFBundleExecutable", "")
        if not name or Path(name).name != name:
            raise ValueError("Invalid executable name")
        binary = plist.parent / name
        result[str(binary.relative_to(app))] = uuids(binary)
    if not result:
        raise ValueError("No application binaries")
    return result


def verify_matches(binaries, symbols):
    available = {tuple(pair) for rows in symbols.values() for pair in rows}
    for rows in binaries.values():
        if not rows or not set(map(tuple, rows)).issubset(available):
            raise ValueError("Missing exact dSYM UUID for a distributed binary")


def verify_export(archived, exported):
    # Export may thin architecture slices; every distributed slice must still
    # match the same archived executable, not merely some UUID in the archive.
    if archived.keys() != exported.keys() or any(
            not set(map(tuple, rows)).issubset(set(map(tuple, archived[path])))
            for path, rows in exported.items()):
        raise ValueError("Exported UUIDs differ from archived UUIDs")


def qualification(path, source):
    value = json.loads(path.read_text())
    if value.get("source") != source or not re.fullmatch(r"[0-9a-f]{40}", value.get("tree", "")):
        raise ValueError("Qualification source does not match archive checkout")
    jobs = []
    for row in value.get("jobs", []):
        job = {key: row[key] for key in ("job", "methods", "skips", "coreMethods") if isinstance(row.get(key), int)}
        if row.get("conclusion") in ("success", "failure"): job["conclusion"] = row["conclusion"]
        if row.get("conclusion") == "failure" and "selectedCases" not in row:
            raise ValueError("Failed job lacks retained case proof")
        if row.get("failedChecks") and "selectedCases" not in row:
            raise ValueError("Non-test failure lacks retained case proof")
        if "selectedCases" in row:
            selected = row["selectedCases"]
            excluded = row.get("excludedFailures", [])
            skipped = row.get("skippedMethods", [])
            failed_checks = row.get("failedChecks", [])
            valid = lambda values: isinstance(values, list) and 0 < len(values) <= 200 and all(
                isinstance(v, str) and re.fullmatch(r"[A-Za-z0-9_]+/test[A-Za-z0-9_]+", v) for v in values) and len(set(values)) == len(values)
            valid_skips = isinstance(skipped, list) and (not skipped or valid(skipped))
            if (not valid(selected) or row.get("methods") != len(selected) or not valid_skips
                    or row.get("skips") != len(skipped) or not set(skipped) <= set(selected)):
                raise ValueError("Invalid retained case proof")
            metadata_failure = (failed_checks == ["simulator-siri-metadata-extraction"]
                                and row.get("conclusion") == "failure" and not excluded)
            if failed_checks and not metadata_failure:
                raise ValueError("Unreviewed non-test failure proof")
            if (row.get("conclusion") == "failure" or excluded) and not metadata_failure and (not valid(excluded) or set(selected) & set(excluded)):
                raise ValueError("Failed job lacks excluded-case proof")
            job["selectedCases"] = sorted(selected)
            if skipped: job["skippedMethods"] = sorted(skipped)
            if excluded: job["excludedFailures"] = sorted(excluded)
            if metadata_failure: job["failedChecks"] = failed_checks
        if re.fullmatch(r"[0-9a-f]{40}", row.get("checkout", "")):
            job["checkout"] = row["checkout"]
        if re.fullmatch(r"[A-Za-z0-9 (),_-]{1,100}", row.get("name", "")):
            job["name"] = row["name"]
        jobs.append(job)
    if not jobs or any(not job for job in jobs):
        raise ValueError("Missing qualification results")
    return {"source": source, "tree": value["tree"], "jobs": jobs,
            **{key: value[key] for key in ("native_run", "baseline_run") if isinstance(value.get(key), int)}}


def package(archive, exported, receipt, destination):
    source = run("git", "rev-parse", "HEAD")
    if not re.fullmatch(r"[0-9a-f]{40}", source):
        raise ValueError("Invalid source revision")
    app = archive / "Products/Applications/Arrify.app"
    info = plistlib.loads((app / "Info.plist").read_bytes())
    build, version = str(info["CFBundleVersion"]), str(info["CFBundleShortVersionString"])
    if not re.fullmatch(r"[0-9]{1,12}", build) or not re.fullmatch(r"[0-9.]{1,32}", version):
        raise ValueError("Invalid application version")
    if info.get("CFBundleIdentifier") != "com.robnets.arrify" or build != os.environ.get("BUILD_NUMBER"):
        raise ValueError("Unexpected archived application")
    archived = executables(app)
    qualified = qualification(receipt, source)
    if qualified["tree"] != run("git", "rev-parse", "HEAD^{tree}"):
        raise ValueError("Qualification tree does not match archive checkout")
    symbols = {str(p.relative_to(archive)): uuids(p) for p in sorted((archive / "dSYMs").glob("*.dSYM/Contents/Resources/DWARF/*")) if p.is_file()}
    verify_matches(archived, symbols)
    manifest = {"schema": 1, "source": source, "build": build, "version": version,
                "xcode": run("xcodebuild", "-version"), "sdk": run("xcrun", "--sdk", "iphoneos", "--show-sdk-version"),
                "archiveUUIDs": archived, "symbolUUIDs": symbols,
                "qualification": qualified,
                "stage": "archive", "testerAvailability": "not-established"}
    if exported:
        exported_info = plistlib.loads((exported / "Info.plist").read_bytes())
        if any(exported_info.get(key) != info.get(key) for key in ("CFBundleIdentifier", "CFBundleVersion", "CFBundleShortVersionString")):
            raise ValueError("Export identity differs from archive")
        final = executables(exported)
        verify_matches(final, symbols)
        verify_export(archived, final)
        manifest.update(stage="export", exportedUUIDs=final)
    destination.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.TemporaryDirectory() as temp:
        # macOS /var/folders may traverse the system /var -> /private/var link.
        # Canonicalize our freshly created directory, not any supplied symbols.
        root = Path(temp).resolve()
        # Include only the expected symbol bundle components, never adjacent files.
        for relative in symbols:
            source_file = archive / relative
            if any(p.is_symlink() for p in (source_file, *source_file.parents)):
                raise ValueError("Symbol bundles may not contain symlinks")
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source_file, target)
            plist = source_file.parents[2] / "Info.plist"
            if plist.is_file() and not plist.is_symlink():
                shutil.copyfile(plist, target.parents[2] / "Info.plist")
        # No IPA, profiles, signing keychain, raw logs, environment or credentials.
        manifest["files"] = {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
                             for p in sorted(root.rglob("*")) if p.is_file()}
        (root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        if exported:
            # This generated frame proves the exact archived symbols can resolve
            # a known function. It is explicitly not a crash or build-62 evidence.
            proof = validate_archived_main(app / info["CFBundleExecutable"], root)
            proof_path = root / "synthetic-symbolication-proof.json"
            proof_path.write_text(json.dumps(proof, indent=2) + "\n")
            manifest["files"][proof_path.name] = hashlib.sha256(proof_path.read_bytes()).hexdigest()
            manifest["syntheticSymbolicationVerified"] = True
            (root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        output = destination / (manifest["stage"] + "-diagnostics.tar.gz")
        with tarfile.open(output, "w:gz") as bundle:
            for path in sorted(root.iterdir()):
                bundle.add(path, arcname=path.name)
        os.chmod(output, 0o600)
    return output, manifest


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise ValueError("Private artifact requests may not redirect")


def private_upload(bundle, manifest):
    repo = os.environ.get("RELEASE_DIAGNOSTICS_REPOSITORY", "")
    token = os.environ.get("RELEASE_DIAGNOSTICS_TOKEN", "")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo) or repo == os.environ.get("GITHUB_REPOSITORY") or not token:
        raise ValueError("Configure a separate private diagnostics repository and scoped credential")
    opener = urllib.request.build_opener(NoRedirect())

    def request(path, data=None, content_type="application/json", uploads=False):
        host = "https://uploads.github.com" if uploads else "https://api.github.com"
        body = json.dumps(data).encode() if isinstance(data, dict) else data
        req = urllib.request.Request(host + "/repos/" + repo + path, data=body, headers={
            "Authorization": "Bearer " + token, "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28", "Content-Type": content_type})
        try:
            with opener.open(req, timeout=120) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            # Response bodies/URLs are deliberately excluded from public runner output.
            if error.code == 404:
                return None
            raise RuntimeError("Private diagnostics API returned HTTP " + str(error.code)) from None

    metadata = request("")
    if not metadata or metadata.get("private") is not True:
        raise ValueError("Refusing to upload diagnostics to a non-private repository")
    run_id, attempt = os.environ.get("GITHUB_RUN_ID", ""), os.environ.get("GITHUB_RUN_ATTEMPT", "")
    if not run_id.isdigit() or not attempt.isdigit():
        raise ValueError("Missing release workflow identity")
    tag = "diagnostics-" + manifest["build"] + "-" + manifest["source"][:12] + "-" + run_id + "-" + attempt
    release = request("/releases/tags/" + tag)
    if release is None:
        release = request("/releases", {"tag_name": tag, "name": tag, "body": "Private diagnostic retention. Not a software distribution.", "draft": False, "prerelease": True})
    if not release or not isinstance(release.get("id"), int):
        raise ValueError("Private diagnostics release not created")
    digest = "sha256:" + hashlib.sha256(bundle.read_bytes()).hexdigest()
    assets = request("/releases/" + str(release["id"]) + "/assets?per_page=100")
    if not isinstance(assets, list):
        raise ValueError("Cannot inspect retained assets")
    existing = next((a for a in assets if a.get("name") == bundle.name), None)
    if existing:
        if existing.get("digest") != digest:
            raise ValueError("Refusing to overwrite different retained symbols")
    else:
        existing = request("/releases/" + str(release["id"]) + "/assets?name=" + urllib.parse.quote(bundle.name), bundle.read_bytes(), "application/gzip", uploads=True)
    if not existing or existing.get("digest") != digest or existing.get("size") != bundle.stat().st_size:
        raise ValueError("Private artifact checksum/size not confirmed")
    return {"stage": manifest["stage"], "build": manifest["build"], "source": manifest["source"], "sha256": digest[7:], "retained": True,
            "syntheticSymbolicationVerified": manifest.get("syntheticSymbolicationVerified", False)}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--archive", type=Path, required=True)
    parser.add_argument("--exported-app", type=Path)
    parser.add_argument("--qualification", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    bundle, manifest = package(args.archive, args.exported_app, args.qualification, args.output)
    receipt = private_upload(bundle, manifest)
    (args.output / (manifest["stage"] + "-receipt.json")).write_text(json.dumps(receipt) + "\n")
    print("Private release diagnostics retained; exact binary/dSYM UUIDs verified (" + manifest["stage"] + ").")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError):
        raise SystemExit("Release diagnostics retention failed; no upload is authorized by this check. See the private operator procedure.")
