# Private release diagnostics and symbolication

Configure the private destination and protected credential before starting a
release workflow. The workflow proves actual private access and symbolication
using its exact archive before Apple upload. Configuration presence alone is not
that proof. This does not certify build 62 symbols have been recovered.
See [investigation and validation status](../docs/PLAYBACK-STABILITY-20261204.md).

## Storage and access

In the existing protected `testflight` GitHub environment configure:

- Variable `RELEASE_DIAGNOSTICS_REPOSITORY`: a separate **private** `owner/repository`.
- Secret `RELEASE_DIAGNOSTICS_TOKEN`: a credential restricted to that destination,
  with Contents read/write. Do not put it in a file committed to this repository.

Use the organization's established secret-management procedure or `gh secret set`
through stdin from its private secret store. Never paste it into a PR or diagnostic
report. The public repository's `GITHUB_TOKEN` cannot write a different private
repository. Environment approval/protection rules remain in effect.

The uploader queries repository visibility before sending data, rejects the
source/public repository and redirects, and verifies the uploaded asset's SHA-256
and byte length. It never overwrites differing symbols. Private releases are named
`diagnostics-BUILD-SOURCEPREFIX-RUN-ATTEMPT`; they are storage records, not application
releases. Release assets do not use the short Actions artifact retention period.
Keep them for the lifetime of distributed builds, restrict repository visibility
changes, and include the destination in the existing private backup process.
Access control is essential: dSYMs contain implementation details and source paths.

## Every archive and upload

Both existing TestFlight workflows call `ios/tools/testflight.sh`. The script now
requires the private destination and credential, and retains two checkpoints:

1. After a successful archive, **before export**: exact dSYMs and a sanitized
   manifest, including source SHA, app version/build, Xcode/SDK versions, archive
   binary UUIDs, dSYM UUIDs, qualification results and file hashes.
2. After export and existing signing/profile/entitlement checks, **before upload**:
   verify each exported app/extension/framework binary UUID against both the archive
   and its exact dSYM. For each exported main-app architecture, resolve a generated
   known-function offset through the exact archived dSYM. Retain the export manifest,
   dSYMs and sanitized synthetic validation proof privately, verifying the asset's
   SHA-256 and size before `altool` can run.

The synthetic check uses `nm -arch ARCH -n` to locate the dSYM's unique `_main`
text symbol and `otool -arch ARCH -l` to read the archived binary's `__TEXT` base.
Their difference becomes an image offset. The existing symbolicator rechecks the
dSYM's file hash and UUID, then uses `atos -offset OFFSET`; the result must identify
`main` in the expected app. Missing/ambiguous symbols, invalid offsets, mismatched
UUIDs or failed resolution stop the release. The private proof identifies its
purpose as `synthetic-release-symbolication-validation`, with `realCrash: false`.
It contains hashes, architecture, UUID, offset and the expected function name;
it does not retain `atos` source-path output. It is not a collected crash or
evidence about an older build. No application code runs during this check.

The command choices follow Apple's [symbolication procedure](https://developer.apple.com/documentation/xcode/adding-identifiable-symbol-names-to-a-crash-report)
and its explicit binary-offset support introduced in [Xcode 13.3](https://developer.apple.com/documentation/xcode-release-notes/xcode-13_3-release-notes),
plus the [nm](https://github.com/apple-oss-distributions/cctools/blob/main/man/nm.1)
and [otool](https://github.com/apple-oss-distributions/cctools/blob/main/man/otool-classic.1)
manuals (checked December 4, 2026). The hosted macOS qualification job also exercises these commands on a
disposable compiled fixture before a release build is allocated.

No IPA, provisioning profile, signing keychain, credentials, environment dump, raw
log or crash report is packaged. A failed export/upload cannot remove an already
retained archive checkpoint. If private retention itself fails, the release stops;
runner-local files are not a long-term backup. Operators must resolve storage access
before retrying. This is an additional gate, not a bypass of qualification/signing.

The qualified-source workflow reuses its existing reviewed-source/tree-equivalence
receipt. The full workflow records successful same-run qualification jobs against
its exact checkout. Upload success, processing, beta review and tester availability
remain separate; the symbol manifest explicitly does not establish availability.
Any future App Store build path must call this same script/retention checkpoints;
there is no separate App Store publishing workflow currently in this repository.

## Symbolicate without a physical Mac

1. Obtain the app's sanitized diagnostic export. Extract its MetricKit JSON array
   into `sanitized-metrickit.json` locally; check it for accidental personal data.
   Keep the original collection and receipt timestamps. Do not edit UUIDs/offsets.
2. Upload that file to a private diagnostic-case release in the configured private
   repository. Do not attach it to a public issue, PR or Actions artifact.
3. Dispatch **Symbolicate private Arrify diagnostics** on `main`, supplying:
   `symbols_tag` for the exact distributed build's retained symbols and `report_tag`
   for the private case release. It uses an ephemeral GitHub-hosted macOS runner.
4. The workflow downloads the private files, validates hashes and `dwarfdump` UUIDs,
   runs `atos` for matching binary offsets, and saves results as a private release
   asset. It removes runner-local diagnostic files on completion. Unmatched UUIDs
   remain unresolved; system frames need the corresponding OS symbols.

Equivalent commands on an authorized macOS runner, after privately downloading and
extracting the bundle:

```sh
python3 ios/tools/symbolicate_diagnostics.py \
  --symbols build/private-symbolication/symbols \
  --report build/private-symbolication/sanitized-metrickit.json \
  --output build/private-symbolication/symbolicated.json
```

The helper accepts Arrify's sanitized MetricKit JSON, not arbitrary `.ips` files.
Apple's `xcrun crashlog`/Organizer procedures apply to original `.ips`/`.crash` files;
keep those private and match their UUIDs. Never substitute a rebuild's symbols.

For older builds, the existing read-only `testflight-crashes.yml` can query Apple
crash-feedback submissions using the established ASC environment credentials.
Apple-uploaded symbols may allow an already-symbolicated report, but feedback
submissions and MetricKit deliveries are different sources. No separate CarPlay
key, signing changes, certificate revocation or physical Mac is required here.

## Validation and rollback

`python3 -m unittest discover -s ios/tools -p test_release_diagnostics.py -v`
covers exact matching, rejected mismatches, sanitized bundle contents, symlink/path
escape rejection, public-destination refusal, known-frame rejection cases and
checkpoint ordering. On macOS it additionally compiles a small disposable Mach-O
fixture and resolves its known main function using real tools; Linux skips only
that native check. Neither fixture proves a release archive was retained. The
release's own archive/export checkpoints must establish actual private upload,
matching hashes and the known-frame proof before Apple upload. Inspect those
private receipts and destination permissions; never fill an exercised-proof
receipt from secret metadata or configuration presence.

To back out unreleased changes, revert the retention/workflow commits together and
restore the previous reviewed workflow. Never delete private assets as part of
rollback. Removing the new gate is not authorization to release without the
required diagnostic retention; resolve the operator configuration first.
