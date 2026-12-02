#!/usr/bin/env bash
# Exercises deployment/release.sh against fake docker, aws, git and curl.
set -euo pipefail
cd "$(dirname "$0")/.."
directory="$(mktemp -d)"
trap 'rm -rf "$directory"' EXIT
mkdir -p "$directory/bin" "$directory/app" "$directory/state" "$directory/lock"
: > "$directory/app/.env"

cat > "$directory/bin/docker" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TEST_DIR/calls"
case "$*" in
  *'pg_dump'*) echo 'dump' ;;
  *'--wait-timeout'*' app')
    if [[ -n "${TEST_FAIL_IMAGE:-}" && "$*" != *current.env* ]]; then exit 1; fi ;;
esac
exit 0
FAKE
cat > "$directory/bin/aws" <<'FAKE'
#!/bin/sh
printf 'aws %s\n' "$*" >> "$TEST_DIR/calls"
FAKE
cat > "$directory/bin/git" <<'FAKE'
#!/bin/sh
exit "${TEST_MIGRATIONS_CHANGED:-0}"
FAKE
for command in curl flock; do printf '#!/bin/sh\nexit 0\n' > "$directory/bin/$command"; done
chmod +x "$directory/bin/"*

release() {
  env PATH="$directory/bin:$PATH" TEST_DIR="$directory" \
    APP_DIR="$directory/app" DEPLOY_STATE_DIR="$directory/state" DEPLOY_LOCK_DIR="$directory/lock" \
    RELEASE_GIT_DIR="$directory/repo.git" \
    CV_BACKEND_IMAGE="ghcr.io/usstm/cv-backend@sha256:$(printf '%064d' "$1")" \
    RELEASE_SHA="$(printf '%040d' "$1")" RELEASE_RUN_NUMBER="$1" "${@:2}" \
    bash deployment/release.sh
}
fail() { echo "FAIL: $*" >&2; exit 1; }

# First release: no previous state, so the database is backed up first.
release 10 >/dev/null
grep -q 'aws s3 cp' "$directory/calls" || fail 'first release did not back up'
grep -q 'RELEASE_RUN_NUMBER=10' "$directory/state/current.env" || fail 'first release not recorded'
[[ -z "$(find "$directory/state" -name '*.sql.gz')" ]] || fail 'backup file left behind'

# Unchanged migrations: no backup.
: > "$directory/calls"
release 11 >/dev/null
! grep -q 'aws s3 cp' "$directory/calls" || fail 'backed up without migration changes'
grep -q 'RELEASE_RUN_NUMBER=11' "$directory/state/current.env" || fail 'second release not recorded'

# Changed migrations: back up again.
: > "$directory/calls"
release 12 TEST_MIGRATIONS_CHANGED=1 >/dev/null
grep -q 'aws s3 cp' "$directory/calls" || fail 'migration change did not back up'

# Failed health with unchanged migrations: roll back and keep the old state.
: > "$directory/calls"
if release 13 TEST_FAIL_IMAGE=1 >/dev/null 2>&1; then fail 'failed release reported success'; fi
grep -q 'current.env.*--wait-timeout.*app' "$directory/calls" || fail 'did not roll back'
grep -q 'RELEASE_RUN_NUMBER=12' "$directory/state/current.env" || fail 'failed release replaced state'

# An older run never replaces a newer one.
: > "$directory/calls"
release 9 | grep -q 'superseded' || fail 'older run was not skipped'
[[ ! -s "$directory/calls" ]] || fail 'older run touched docker'

# Images outside the backend repository are refused.
if env CV_BACKEND_IMAGE="ghcr.io/other/app@sha256:$(printf '%064d' 1)" \
  RELEASE_SHA="$(printf '%040d' 1)" RELEASE_RUN_NUMBER=20 APP_DIR="$directory/app" \
  bash deployment/release.sh 2>/dev/null; then
  fail 'foreign image accepted'
fi
echo 'release tests passed'
