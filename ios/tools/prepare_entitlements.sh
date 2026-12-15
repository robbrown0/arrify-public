#!/bin/bash
# Preserve requested capabilities in an unsigned archive before cloud distribution signing.
set -euo pipefail
APP_PATH=${1:?App bundle path required}
ENTITLEMENTS_PATH=${2:?Entitlements path required}
CAPABILITY_DIR=$(mktemp -d)
trap 'rm -rf "$CAPABILITY_DIR"' EXIT
python3 - "$ENTITLEMENTS_PATH" "$CAPABILITY_DIR" <<'PYENT'
import pathlib,plistlib,sys
root=pathlib.Path(sys.argv[2])
for source,name in [(pathlib.Path(sys.argv[1]),'app'),(pathlib.Path(sys.argv[1]).parent.parent/'RemoteMedia/ArrifyRemoteMedia.entitlements','remote')]:
    value=source.read_text().replace('$(AppIdentifierPrefix)','VW3VH2HPTV.')
    plistlib.dump(plistlib.loads(value.encode()),(root/(name+'.plist')).open('wb'))
PYENT
# Sign nested code first. There are no third-party dynamic frameworks in Arrify.
if [ -d "$APP_PATH/Frameworks" ]; then
  while IFS= read -r -d '' library; do codesign --force --sign - "$library"; done < <(find "$APP_PATH/Frameworks" -type f -name '*.dylib' -print0)
fi
codesign --force --sign - --generate-entitlement-der "$APP_PATH/PlugIns/ArrifyLiveActivity.appex"
codesign --force --sign - --generate-entitlement-der --entitlements "$CAPABILITY_DIR/remote.plist" "$APP_PATH/Extensions/ArrifyRemoteMedia.appex"
codesign --force --sign - --generate-entitlement-der --entitlements "$CAPABILITY_DIR/app.plist" "$APP_PATH"
codesign --display --entitlements - --xml "$APP_PATH" 2>/dev/null | python3 -c '
import plistlib,sys
value=plistlib.loads(sys.stdin.buffer.read())
assert value.get("aps-environment") == "development", "Archive lost requested push entitlement"
for key in ("com.apple.developer.carplay-audio", "com.apple.developer.siri", "com.apple.developer.networking.multipath", "com.apple.developer.wireless-insights.service-predictions"):
    assert value.get(key) is True, "Archive lost requested capability: " + key
'
