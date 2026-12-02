#!/usr/bin/env bash
# Deploys a CI-built backend image to the production host.
#
# Run by the root-owned entry point that USSTM/infra installs on EC2
# (aws/cv-backend-release.sh), from a clean archive of the release commit.
# Required environment: CV_BACKEND_IMAGE (pinned by digest), RELEASE_SHA,
# RELEASE_RUN_NUMBER. RELEASE_GIT_DIR, when set, lets the script detect
# whether migrations changed since the running release.
set -euo pipefail
umask 077

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app_dir="${APP_DIR:-/opt/cv-backend}"
state_dir="${DEPLOY_STATE_DIR:-/opt/cv-backend-release}"
# Shared with Portal and infra releases so only one deployment runs at a time.
lock_dir="${DEPLOY_LOCK_DIR:-/opt/usstm-portal-release}"
health_url="${CV_BACKEND_HEALTH_URL:-https://api.inventory.usstm.ca/ready}"
backup_bucket="${CV_BACKEND_BACKUP_BUCKET:-cv-backend-prod-bucket}"

for field in CV_BACKEND_IMAGE RELEASE_SHA RELEASE_RUN_NUMBER; do
  [[ -n "${!field:-}" ]] || { echo "$field is required" >&2; exit 1; }
done
[[ "$CV_BACKEND_IMAGE" =~ ^ghcr\.io/usstm/cv-backend@sha256:[a-f0-9]{64}$ ]] || { echo 'Invalid backend image' >&2; exit 1; }
[[ "$RELEASE_SHA" =~ ^[a-f0-9]{40}$ ]] || { echo 'Invalid release commit' >&2; exit 1; }
[[ "$RELEASE_RUN_NUMBER" =~ ^[1-9][0-9]{0,9}$ ]] || { echo 'Invalid run number' >&2; exit 1; }
[[ -f "$app_dir/.env" ]] || { echo "$app_dir/.env is missing" >&2; exit 1; }

mkdir -p "$state_dir" "$lock_dir"
exec 9>"$lock_dir/deploy.lock"
flock -x 9

# Never let an older run replace a newer one.
if [[ -f "$state_dir/highest-run" ]]; then
  highest_run="$(cat "$state_dir/highest-run")"
  [[ "$highest_run" =~ ^[1-9][0-9]{0,9}$ ]] || { echo 'Invalid release ordering state' >&2; exit 1; }
  if (( 10#$RELEASE_RUN_NUMBER < 10#$highest_run )); then
    echo 'Release superseded by a newer attempted run.'
    exit 0
  fi
fi

# The image runs goose migrations on start. Rolling back to the previous image
# is only safe when the migrations are identical; otherwise take a backup first.
rollback_compatible=false
if [[ -f "$state_dir/current.env" ]]; then
  current_run="$(sed -n 's/^RELEASE_RUN_NUMBER=//p' "$state_dir/current.env")"
  [[ "$current_run" =~ ^[1-9][0-9]{0,9}$ ]] || { echo 'Invalid previous release state' >&2; exit 1; }
  if (( 10#$RELEASE_RUN_NUMBER <= 10#$current_run )); then
    echo 'Release superseded by an already deployed run.'
    exit 0
  fi
  current_sha="$(sed -n 's/^RELEASE_SHA=//p' "$state_dir/current.env")"
  if [[ -n "${RELEASE_GIT_DIR:-}" && "$current_sha" =~ ^[a-f0-9]{40}$ ]] &&
    git --git-dir="$RELEASE_GIT_DIR" diff --quiet --no-renames "$current_sha" "$RELEASE_SHA" -- db/migrations; then
    rollback_compatible=true
  fi
fi
printf '%s\n' "$RELEASE_RUN_NUMBER" > "$state_dir/highest-run.tmp"
mv -f "$state_dir/highest-run.tmp" "$state_dir/highest-run"

backup=
candidate="$(mktemp "$state_dir/.candidate.XXXXXX")"
trap 'rm -f "$candidate" ${backup:+"$state_dir/$backup"}' EXIT
printf 'CV_BACKEND_IMAGE=%s\nRELEASE_SHA=%s\nRELEASE_RUN_NUMBER=%s\n' \
  "$CV_BACKEND_IMAGE" "$RELEASE_SHA" "$RELEASE_RUN_NUMBER" > "$candidate"
image="$CV_BACKEND_IMAGE"
# Compose prefers the shell environment over env files; read the image from the file.
unset CV_BACKEND_IMAGE

# The compose file comes from the release archive, but paths (./logs) and the
# host-only .env resolve against the live app directory.
compose() {
  docker compose --project-directory "$app_dir" --env-file "$app_dir/.env" --env-file "$1" \
    -f "$root/docker-compose.prod.yml" "${@:2}"
}
healthy() {
  compose "$1" up -d --no-deps --no-build --pull never --wait --wait-timeout 300 app &&
    curl --fail --silent --show-error --retry 5 --retry-delay 3 --retry-all-errors "$health_url" >/dev/null
}

compose "$candidate" config --quiet
docker pull "$image"
compose "$candidate" up -d --no-recreate --wait db redis

if [[ "$rollback_compatible" != true ]]; then
  backup="release-$(date -u +%Y%m%dT%H%M%SZ)-${RELEASE_SHA:0:7}.sql.gz"
  echo "Migrations may change; backing up the database to s3://$backup_bucket/db-backups/$backup"
  compose "$candidate" exec -T db pg_dump -U postgres campus_vault | gzip > "$state_dir/$backup"
  aws s3 cp --only-show-errors "$state_dir/$backup" "s3://$backup_bucket/db-backups/$backup"
  rm -f "$state_dir/$backup"
fi

if ! healthy "$candidate"; then
  echo 'Release health checks failed.' >&2
  if [[ "$rollback_compatible" == true ]]; then
    echo 'Restoring the previous backend image.' >&2
    healthy "$state_dir/current.env" || echo 'Rollback failed; manual intervention is required.' >&2
  else
    echo 'Automatic rollback is unavailable because migrations changed or no previous release is recorded; manual intervention is required.' >&2
  fi
  exit 1
fi
mv -f "$candidate" "$state_dir/current.env"
echo "Deployed $image (${RELEASE_SHA:0:7}, run $RELEASE_RUN_NUMBER)."
