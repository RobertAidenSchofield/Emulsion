#!/bin/zsh
# Calls the App Store Connect API with the API key that upload.sh uses (ASC_KEY_ID,
# ASC_ISSUER_ID, ASC_KEY_PATH). The key file only goes to openssl, to sign a 10-minute token.
#   tools/testflight/asc.sh GET  /v1/bundleIds?filter[identifier]=dev.emulsion.Emulsion
#   tools/testflight/asc.sh POST /v1/bundleIds '{"data":{...}}'
#   tools/testflight/asc.sh register-ids   # registers the app's and the extension's bundle IDs
set -euo pipefail
: "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}"
key="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
token() {
  local now=$(date +%s)
  local header=$(printf '{"alg":"ES256","kid":"%s","typ":"JWT"}' "$ASC_KEY_ID" | b64url)
  local claims=$(printf '{"iss":"%s","iat":%d,"exp":%d,"aud":"appstoreconnect-v1"}' "$ASC_ISSUER_ID" $now $((now + 600)) | b64url)
  # openssl signs in DER; a JWT wants the raw 64-byte r‖s.
  local sig=$(printf '%s.%s' "$header" "$claims" | openssl dgst -sha256 -sign "$key" -binary |
    python3 -I -c '
import sys
d = sys.stdin.buffer.read(); i = 2 if d[1] < 0x80 else 3
def part(i):
    n = d[i + 1]; return d[i + 2:i + 2 + n], i + 2 + n
r, i = part(i); s, _ = part(i)
sys.stdout.buffer.write(r[-32:].rjust(32, b"\0") + s[-32:].rjust(32, b"\0"))' | b64url)
  print -r -- "$header.$claims.$sig"
}

call() {
  local body=(); [[ -n "${3:-}" ]] && body=(--data-raw "$3")
  curl -sS -X "$1" "https://api.appstoreconnect.apple.com$2" -H "Authorization: Bearer $(token)" \
    -H 'Content-Type: application/json' "${body[@]}"
}

register() { # identifier name
  local found=$(call GET "/v1/bundleIds?filter%5Bidentifier%5D=$1" |
    python3 -I -c 'import json,sys; print(sum(b["attributes"]["identifier"] == sys.argv[1] for b in json.load(sys.stdin)["data"]))' "$1")
  if [[ $found -gt 0 ]]; then echo "$1: already registered"; return; fi
  call POST /v1/bundleIds "{\"data\":{\"type\":\"bundleIds\",\"attributes\":{\"identifier\":\"$1\",\"name\":\"$2\",\"platform\":\"IOS\"}}}" |
    python3 -I -c 'import json,sys; r=json.load(sys.stdin); print(sys.argv[1] + ": " + ("registered" if "data" in r else json.dumps(r.get("errors"))))' "$1"
}

case "$1" in
  register-ids)
    register dev.emulsion.Emulsion Emulsion
    register dev.emulsion.Emulsion.Editing "Emulsion Editing" ;;
  *) call "$@"; echo ;;
esac
