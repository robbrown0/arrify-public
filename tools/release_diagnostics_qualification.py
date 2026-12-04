#!/usr/bin/env python3
"""Record completed same-run qualification for the full TestFlight workflow.

The qualified-source workflow uses its existing stricter tree-equivalence receipt.
This does not authorize upload or change either workflow's qualification gate.
"""
import json
import os
from pathlib import Path
import subprocess


def main():
    repo = os.environ["GITHUB_REPOSITORY"]
    run = os.environ["GITHUB_RUN_ID"]
    source = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    if source != os.environ["GITHUB_SHA"]:
        raise SystemExit("Qualification checkout mismatch")
    pages = subprocess.check_output(["gh", "api", "--paginate", "--slurp", f"repos/{repo}/actions/runs/{run}/jobs?filter=latest&per_page=100"], text=True)
    jobs = [j for page in json.loads(pages) for j in page["jobs"] if j["name"].startswith("qualify (")]
    expected = {f"qualify ({device}, {suite}, {shard})" for device in ("iPhone", "iPad") for suite, shard in (("ui", "0"), ("ui", "1"), ("app", "all"))}
    if {j["name"] for j in jobs} != expected or any(j["conclusion"] != "success" for j in jobs):
        raise SystemExit("Incomplete qualification results")
    value = {"source": source, "tree": subprocess.check_output(["git", "rev-parse", "HEAD^{tree}"], text=True).strip(),
             "native_run": int(run), "jobs": [{"job": j["id"], "name": j["name"], "checkout": source, "conclusion": "success"} for j in jobs]}
    Path("build").mkdir(exist_ok=True)
    Path("build/qualified-source.json").write_text(json.dumps(value, indent=2) + "\n")


if __name__ == "__main__": main()
