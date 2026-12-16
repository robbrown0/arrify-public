#!/bin/bash
# Release tooling for an independently pinned, fully qualified app checkout.
# Keep signing/retention guards aligned with ios/tools/testflight.sh.
set -euo pipefail
umask 077
: "${ASC_KEY_ID:?Missing ASC_KEY_ID}"
: "${ASC_ISSUER_ID:?Missing ASC_ISSUER_ID}"
: "${ASC_PRIVATE_KEY:?Missing ASC_PRIVATE_KEY}"
: "${RUNNER_TEMP:?This script runs on the disposable Apple CI runner}"
: "${BUILD_NUMBER:?Missing BUILD_NUMBER}"
: "${APP_VERSION:?Missing APP_VERSION}"
[[ "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid app version" >&2; exit 1; }
: "${RELEASE_DIAGNOSTICS_REPOSITORY:?Missing private diagnostics destination}"
: "${RELEASE_DIAGNOSTICS_TOKEN:?Missing scoped private diagnostics credential}"
[[ "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid build number" >&2; exit 1; }
python3 "$(dirname -- "${BASH_SOURCE[0]}")/song_link_capability.py"
SIGNING_DIR=$(mktemp -d "$RUNNER_TEMP/arrify-signing.XXXXXX")
KEYCHAIN_PATH="$SIGNING_DIR/signing.keychain-db"
KEYCHAIN_PASSWORD=$(openssl rand -hex 32)
cleanup() {
  security delete-keychain "$KEYCHAIN_PATH" >/dev/null 2>&1 || true
  rm -rf "$SIGNING_DIR"
}
trap cleanup EXIT
export SIGNING_DIR
python3 - <<'PY'
import os, pathlib, plistlib
root = pathlib.Path(os.environ['SIGNING_DIR'])
(root/'AuthKey.p8').write_text(os.environ['ASC_PRIVATE_KEY'])
with (root/'ExportOptions.plist').open('wb') as f:
    plistlib.dump({'method':'app-store-connect','destination':'export',
                  'teamID':'VW3VH2HPTV','signingStyle':'automatic',
                  'manageAppVersionAndBuildNumber':False,'uploadSymbols':True,
                  'testFlightInternalTestingOnly':os.environ.get('INTERNAL_ONLY', 'true') == 'true'},f)
PY
openssl pkey -in "$SIGNING_DIR/AuthKey.p8" -check -noout >/dev/null
unset ASC_PRIVATE_KEY
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security set-keychain-settings -lut 3600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
security list-keychains -d user -s "$KEYCHAIN_PATH"
# Export applies distribution signing using Apple's cloud-managed identity.
xcodebuild -project ios/Arrify.xcodeproj -scheme Arrify -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/Arrify.xcarchive \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" MARKETING_VERSION="$APP_VERSION" CODE_SIGNING_ALLOWED=NO archive
# Check the actual archive before export or upload, including both extensions.
python3 - <<'PYARCHIVEVERSION'
import os, pathlib, plistlib
app = pathlib.Path('build/Arrify.xcarchive/Products/Applications/Arrify.app')
bundles = [app] + sorted(app.rglob('*.appex'))
assert len(bundles) == 3, 'Expected app and two extensions'
for bundle in bundles:
    info = plistlib.loads((bundle / 'Info.plist').read_bytes())
    assert info['CFBundleShortVersionString'] == os.environ['APP_VERSION'], 'Wrong archived marketing version'
    assert str(info['CFBundleVersion']) == os.environ['BUILD_NUMBER'], 'Wrong archived build number'
print('Verified requested version and build in all three archived bundles.')
PYARCHIVEVERSION
# Preserve symbols immediately: a later export, signing audit, or Apple upload
# failure must not strand the only exact symbols on an ephemeral runner.
python3 ios/tools/release_diagnostics.py --archive build/Arrify.xcarchive \
  --qualification build/qualified-source.json --output build/private-release-diagnostics
bash ios/tools/prepare_entitlements.sh build/Arrify.xcarchive/Products/Applications/Arrify.app ios/App/Arrify.entitlements
python3 ios/tools/verify_siri_metadata.py build/Arrify.xcarchive/Products/Applications/Arrify.app
xcodebuild -exportArchive -archivePath build/Arrify.xcarchive \
  -exportPath build/TestFlight -exportOptionsPlist "$SIGNING_DIR/ExportOptions.plist" \
  -allowProvisioningUpdates -authenticationKeyPath "$SIGNING_DIR/AuthKey.p8" \
  -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID"

# Inspect the exact distribution-signed payload before uploading it.
IPA_PATH=$(find build/TestFlight -maxdepth 1 -name '*.ipa' -print -quit)
[ -n "$IPA_PATH" ] || { echo "Missing exported IPA" >&2; exit 1; }
python3 ios/tools/report_bundle_size.py "$IPA_PATH" | tee build/bundle-size.txt
VERIFY_DIR="$SIGNING_DIR/verify"
mkdir "$VERIFY_DIR"
unzip -q "$IPA_PATH" -d "$VERIFY_DIR"
codesign --verify --deep --strict "$VERIFY_DIR/Payload/Arrify.app"
python3 ios/tools/verify_siri_metadata.py "$VERIFY_DIR/Payload/Arrify.app"
# The optional prefix must be attached; a separate argument is a code path.
codesign --display --extract-certificates="$SIGNING_DIR/distribution-cert-" "$VERIFY_DIR/Payload/Arrify.app"
codesign --display --entitlements - --xml "$VERIFY_DIR/Payload/Arrify.app" 2>/dev/null > "$SIGNING_DIR/app-entitlements.plist"
security cms -D -i "$VERIFY_DIR/Payload/Arrify.app/embedded.mobileprovision" > "$SIGNING_DIR/profile.plist"
python3 - <<'PYVERIFY'
import datetime, os, pathlib, plistlib
root=pathlib.Path(os.environ['SIGNING_DIR'])
app=plistlib.loads((root/'app-entitlements.plist').read_bytes())
profile_doc=plistlib.loads((root/'profile.plist').read_bytes())
profile=profile_doc['Entitlements']
info=plistlib.loads((root/'verify/Payload/Arrify.app/Info.plist').read_bytes())
team='VW3VH2HPTV'
identifier=team+'.com.robnets.arrify'
assert info.get('CFBundleIdentifier') == 'com.robnets.arrify', 'Unexpected exported bundle ID'
assert str(info.get('CFBundleVersion')) == os.environ['BUILD_NUMBER'], 'Unexpected exported build number'
assert info.get('CFBundleShortVersionString') == os.environ['APP_VERSION'], 'Unexpected exported marketing version'
for extension in (root/'verify/Payload/Arrify.app').rglob('*.appex'):
    ext = plistlib.loads((extension/'Info.plist').read_bytes())
    assert ext.get('CFBundleShortVersionString') == os.environ['APP_VERSION'], 'Unexpected extension marketing version'
    assert str(ext.get('CFBundleVersion')) == os.environ['BUILD_NUMBER'], 'Unexpected extension build number'
assert profile.get('application-identifier') == app.get('application-identifier') == identifier, 'App/profile application identifiers differ'
assert app.get('com.apple.developer.team-identifier') == profile.get('com.apple.developer.team-identifier') == team, 'Unexpected app/profile signing team'
assert team in profile_doc.get('TeamIdentifier', []), 'Unexpected provisioning profile team'
assert profile_doc['ExpirationDate'].replace(tzinfo=datetime.timezone.utc) > datetime.datetime.now(datetime.timezone.utc), 'Expired distribution profile'
assert app.get('get-task-allow') is not True and profile.get('get-task-allow') is not True, 'Development debugging entitlement in distribution build'
assert 'ProvisionedDevices' not in profile_doc and profile_doc.get('ProvisionsAllDevices') is not True, 'Expected App Store distribution profile'
assert (root/'distribution-cert-0').read_bytes() in profile_doc.get('DeveloperCertificates', []), 'Signing certificate is not authorized by the embedded profile'
assert app.get('aps-environment') == 'production', 'Distribution app is missing production push entitlement'
assert profile.get('aps-environment') == 'production', 'Provisioning profile is missing production push entitlement'
assert app.get('application-identifier') == 'VW3VH2HPTV.com.robnets.arrify', 'Unexpected signed app identifier'
assert app.get('com.apple.developer.carplay-audio') is True, 'Signed app is missing approved CarPlay Audio entitlement'
assert profile.get('com.apple.developer.carplay-audio') is True, 'Distribution profile is missing approved CarPlay Audio entitlement'
for key in ('com.apple.developer.siri', 'com.apple.developer.networking.multipath', 'com.apple.developer.wireless-insights.service-predictions'):
    assert app.get(key) is True, 'Signed app is missing required capability: ' + key
    assert profile.get(key) is True, 'Distribution profile is missing required capability: ' + key
print('Verified production push entitlement in the signed app and provisioning profile.')
print('Verified CarPlay Audio entitlement in the signed app and distribution profile.')
print('Verified Multipath and Wireless Insights entitlements in the signed app and distribution profile.')
domain='applinks:arrify.robnets.com'
assert app.get('com.apple.developer.associated-domains') == [domain], 'Unexpected signed song-link domains'
assert any(value in ('*',domain) for value in profile.get('com.apple.developer.associated-domains',[])), 'Distribution profile does not authorize Arrify song links'
print('Verified Arrify song-link domain in signed app and distribution profile.')
PYVERIFY
codesign --display --entitlements - --xml "$VERIFY_DIR/Payload/Arrify.app/Extensions/ArrifyRemoteMedia.appex" 2>/dev/null > "$SIGNING_DIR/remote-entitlements.plist"
security cms -D -i "$VERIFY_DIR/Payload/Arrify.app/Extensions/ArrifyRemoteMedia.appex/embedded.mobileprovision" > "$SIGNING_DIR/remote-profile.plist"
python3 - <<'PYREMOTE'
import os,pathlib,plistlib
root=pathlib.Path(os.environ['SIGNING_DIR'])
group='VW3VH2HPTV.com.robnets.arrify.remote-controls'
private='VW3VH2HPTV.com.robnets.arrify'
for name in ('app-entitlements','remote-entitlements'):
    signed=plistlib.loads((root/(name+'.plist')).read_bytes())
    assert group in signed.get('keychain-access-groups',[]), 'Missing shared control grant capability'
remote=plistlib.loads((root/'remote-entitlements.plist').read_bytes())
app=plistlib.loads((root/'app-entitlements.plist').read_bytes())
assert app.get('keychain-access-groups',[None])[0]==private, 'Preserve the existing private account Keychain as the app default'
assert private not in remote.get('keychain-access-groups',[]), 'The remote extension must not access account credentials'
assert remote.get('application-identifier')=='VW3VH2HPTV.com.robnets.arrify.remotemedia'
profile=plistlib.loads((root/'remote-profile.plist').read_bytes())['Entitlements']
assert profile.get('application-identifier')==remote['application-identifier']
assert group in profile.get('keychain-access-groups',[]) or 'VW3VH2HPTV.*' in profile.get('keychain-access-groups',[])
print('Verified signed remote extension and shared scoped-grant capability.')
PYREMOTE
# The export checkpoint must also resolve a synthetic known-main offset through
# the exact archived dSYM and retain its sanitized proof privately before altool.
python3 ios/tools/release_diagnostics.py --archive build/Arrify.xcarchive \
  --exported-app "$VERIFY_DIR/Payload/Arrify.app" \
  --qualification build/qualified-source.json --output build/private-release-diagnostics
cp "$SIGNING_DIR/AuthKey.p8" "$SIGNING_DIR/AuthKey_${ASC_KEY_ID}.p8"
export API_PRIVATE_KEYS_DIR="$SIGNING_DIR"
xcrun altool --upload-app --type ios --file "$IPA_PATH" --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
