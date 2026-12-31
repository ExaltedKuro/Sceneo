#!/bin/bash
# Only source on a disposable GitHub-hosted simulator runner.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${SCENEO_HOSTED:-}" == github-hosted ]]
fixtures=$(mktemp -d "$RUNNER_TEMP/sceneo.XXXXXX")
ssl="$(brew --prefix openssl@3)/bin/openssl"
SCENEO_FIXTURE_PASSWORD=$("$ssl" rand -hex 18)
export SCENEO_FIXTURE_PASSWORD
echo "::add-mask::$SCENEO_FIXTURE_PASSWORD"
umask 077
"$ssl" req -x509 -newkey rsa:2048 -nodes -keyout "$fixtures/ca.key" -out "$fixtures/ca.crt" -days 2 \
  -subj '/CN=Sceneo Ephemeral Test CA' -addext 'basicConstraints=critical,CA:TRUE' 2>/dev/null
"$ssl" req -newkey rsa:2048 -nodes -keyout "$fixtures/server.key" -out "$fixtures/server.csr" -subj '/CN=localhost' 2>/dev/null
printf 'subjectAltName=IP:127.0.0.1,DNS:localhost\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' > "$fixtures/ext"
"$ssl" x509 -req -in "$fixtures/server.csr" -CA "$fixtures/ca.crt" -CAkey "$fixtures/ca.key" -CAcreateserial \
  -out "$fixtures/server.crt" -days 1 -sha256 -extfile "$fixtures/ext"
mkdir "$fixtures/videos"
cp TestMedia/playback.mp4 "$fixtures/videos/movie.mp4"
mkdir "$fixtures/videos/Season 1"
cp TestMedia/playback.mp4 "$fixtures/videos/Season 1/movie.mp4"
touch "$fixtures/videos/notes.txt"
node Scripts/network-fixture.mjs "$fixtures" &
webpid=$!
SMBSERVER_PASSWORD="$SCENEO_FIXTURE_PASSWORD" "$RUNNER_TEMP/sceneo-tools/smbserver" \
  -listen 127.0.0.1:18783 -user viewer -share "videos=$fixtures/videos,ro,noacl,encrypt" > "$fixtures/smb.log" 2>&1 &
smbpid=$!
trap 'kill "$webpid" "$smbpid" 2>/dev/null || true' EXIT
for i in {1..30}; do
  if curl -fsS --cacert "$fixtures/ca.crt" https://127.0.0.1:18782/health >/dev/null 2>&1 && nc -z 127.0.0.1 18783; then break; fi
  sleep 1
done
kill -0 "$webpid" "$smbpid"
curl -fsS --cacert "$fixtures/ca.crt" https://127.0.0.1:18782/health
xcrun simctl keychain "$device" add-root-cert "$fixtures/ca.crt"
export SIMCTL_CHILD_SCENEO_FIXTURE_PASSWORD="$SCENEO_FIXTURE_PASSWORD"
