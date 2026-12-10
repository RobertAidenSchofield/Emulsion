#!/bin/zsh
# Archives Emulsion and uploads it to App Store Connect for TestFlight.
# Needs: the app record (bundle ID dev.emulsion.Emulsion) in App Store Connect.
# Signs in with an App Store Connect API key when ASC_KEY_ID and ASC_ISSUER_ID are set (the key
# file at ASC_KEY_PATH, default ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8; keep it
# out of the repo). Otherwise uses the Apple ID signed in under Xcode › Settings › Accounts.
# The key, or the account, registers the App IDs and makes the distribution profiles.
# Each upload needs a new build number: this uses the time (yyyyMMddHHmm), so it always increases.
set -euo pipefail
cd "${0:A:h}/../.."
build=$(date +%Y%m%d%H%M)
out="build/testflight/$build"

auth=(-allowProvisioningUpdates)
if [[ -n "${ASC_KEY_ID:-}" ]]; then
  : "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID too (App Store Connect › Users and Access › Integrations)}"
  key="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"
  [[ -r "$key" ]] || { echo "No API key file at $key" >&2; exit 1; }
  auth+=(-authenticationKeyPath "$key" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi

xcodegen generate --quiet
xcodebuild -project Emulsion.xcodeproj -scheme Emulsion -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$out/Emulsion.xcarchive" \
  "${auth[@]}" CURRENT_PROJECT_VERSION="$build" archive
xcodebuild -exportArchive -archivePath "$out/Emulsion.xcarchive" \
  -exportOptionsPlist tools/testflight/ExportOptions.plist -exportPath "$out" "${auth[@]}"
echo "Uploaded build $build. It appears in App Store Connect › TestFlight after processing (~5–15 min)."
