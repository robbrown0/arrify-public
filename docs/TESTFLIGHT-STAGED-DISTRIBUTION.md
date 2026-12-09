# Internal testing before external beta

To test one binary internally and later give that exact binary to beta users:

1. Complete the source qualification normally. Dispatch `testflight-qualified.yml`
   with the pinned qualified source/runs and `internal_only=false`. This exports
   a normal, promotable TestFlight archive. The upload workflow does not assign
   external groups or submit beta review.
2. Once uploaded, dispatch `testflight-internal.yml` for that exact version/build,
   selecting `build_audience=APP_STORE_ELIGIBLE`. It verifies no external group,
   individual tester or beta review is attached before and after assigning only
   internal groups. Keep external distribution held during physical testing.
3. After the user accepts the internal build, dispatch `testflight-beta-review.yml`
   for that same version/build. That existing workflow assigns Friends & Family
   and submits beta review if needed. It does not archive, upload or rerun source
   qualification. Apple can require review before external access begins.

The delay is a testing checkpoint, not an automatic timed release. A changed
binary still requires a new qualified build. No beta review is submitted or
external access granted during the internal stage.

For builds that must never leave the team, retain `internal_only=true` and the
default `build_audience=INTERNAL_ONLY`. Apple permanently restricts those
archives; an already uploaded Internal Only build cannot be promoted.

Apple documents the restriction and the separate external distribution steps in
[Invite external testers](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/).
