#!/bin/bash
set -euo pipefail
umask 077

exec > >(tee -a /var/log/deploy-incident.log) 2>&1

DEPLOY_DIR="/opt/incident-lifecycle-manager-deploy"

log() {
  printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

cleanup_images() {
  local manifest key reference image image_id containers
  local count failed=0
  local -A keep_refs=()
  local -A keep_ids=()

  # Read both manifests before deleting anything.
  for manifest in \
    "$DEPLOY_DIR/release/current.env" \
    "$DEPLOY_DIR/release/previous.env"; do

    if [[ ! -r "$manifest" || ! -s "$manifest" ]]; then
      log "Skipping cleanup: missing or empty manifest: $manifest"
      return 1
    fi

    count=0

    while IFS= read -r reference || [[ -n "$reference" ]]; do
      # Allow blank lines and comments.
      [[ "$reference" =~ ^[[:space:]]*$ ]] && continue
      [[ "$reference" =~ ^[[:space:]]*# ]] && continue

      if [[ "$reference" != *=* ]]; then
        log "Skipping cleanup: invalid entry in $manifest"
        return 1
      fi

      key="${reference%%=*}"
      reference="${reference#*=}"

      if [[ ! "$key" =~ ^[A-Z][A-Z0-9_]*_IMAGE$ ||
        -z "$reference" ||
        "$reference" =~ [[:space:]] ||
        "$reference" != */* ]]; then
        log "Skipping cleanup: invalid entry in $manifest"
        return 1
      fi

      keep_refs["$reference"]=1
      count=$((count + 1))

      # Protect other tags pointing to retained images.
      # Profile-only services may not have local images.
      if image_id=$(docker image inspect \
        --format '{{.Id}}' "$reference" 2>/dev/null); then
        keep_ids["$image_id"]=1
      fi
    done <"$manifest"

    if ((count == 0)); then
      log "Skipping cleanup: no image references in $manifest"
      return 1
    fi
  done

  images=$(docker image ls \
    --filter 'reference=381904000835.dkr.ecr.eu-north-1.amazonaws.com/incident-*:*' \
    --format '{{.Repository}}:{{.Tag}}') || return 1

  while IFS= read -r image; do
    [[ -n "$image" ]] || continue

    # Preserve references listed in either manifest.
    if [[ -n "${keep_refs[$image]:-}" ]]; then
      continue
    fi

    if ! image_id=$(docker image inspect \
      --format '{{.Id}}' "$image"); then
      log "Could not inspect: $image"
      failed=1
      continue
    fi

    # Preserve aliases of retained images.
    if [[ -n "${keep_ids[$image_id]:-}" ]]; then
      continue
    fi

    # Protect images used by running or stopped containers.
    if ! containers=$(docker ps -aq \
      --filter "ancestor=$image_id"); then
      log "Could not check container usage: $image"
      return 1
    fi

    if [[ -n "$containers" ]]; then
      log "KEEP: $image is referenced by a container."
      continue
    fi

    log "DELETE: $image"

    # Never force removal.
    if ! docker image rm "$image"; then
      log "Could not remove: $image"
      failed=1
    fi
  done <<<"$images"

  return "$failed"
}

compose_for() {
  local manifest="$1"
  shift

  docker compose \
    --env-file "$DEPLOY_DIR/.env" \
    --env-file "$manifest" \
    "$@"
}

smoke_test() {
  local attempt

  for attempt in 1 2 3; do
    if SMOKE_INSECURE=1 python3 "$DEPLOY_DIR/scripts/smoke_test.py" \
      "https://13.49.95.2"; then
      log "Smoke tests passed."
      return 0
    fi

    log "Smoke test attempt $attempt failed." >&2

    if ((attempt < 3)); then
      sleep 5
    fi
  done

  return 1
}

if [[ $# -ne 1 ]]; then
  echo "Usage: deploy.sh <path-to-updates.env|--cleanup-only>" >&2
  exit 2
fi

# Resolve the updates path before changing directories.
# Cleanup-only mode does not need an updates file.
if [[ "$1" != "--cleanup-only" ]]; then
  updates_file=$(realpath -- "$1")

  if [[ ! -f "$updates_file" || ! -r "$updates_file" ]]; then
    echo "Updates manifest is missing or unreadable." >&2
    exit 1
  fi
fi

cd "$DEPLOY_DIR"

# Serialize both deployments and standalone cleanup.
exec 9>.deploy.lock
flock -n 9 || {
  log "A deployment or cleanup is already running." >&2
  exit 1
}

if [[ "$1" == "--cleanup-only" ]]; then
  log "Starting standalone image cleanup."

  if cleanup_images; then
    log "Image cleanup finished."
    exit 0
  else
    log "Image cleanup was incomplete or skipped." >&2
    exit 1
  fi
fi

[[ -f .env && -f release/current.env ]] || {
  log ".env and release/current.env must exist." >&2
  exit 1
}

# Shell variables override Compose env files.
unset IMAGE_TAG PREVIOUS_IMAGE_TAG
unset POSTGRES_IMAGE POSTGRES_BACKUP_IMAGE VAULT_IMAGE
unset PROMETHEUS_IMAGE BACKEND_IMAGE FRONTEND_IMAGE GRAFANA_IMAGE
unset WAF_IMAGE POSTGRES_EXPORTER_IMAGE NODE_EXPORTER_IMAGE MIGRATE_IMAGE

work_dir=$(mktemp -d "$DEPLOY_DIR/.deploy.XXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT

# Snapshot inputs while holding the deployment lock.
cp -- release/current.env "$work_dir/current.env"
cp -- "$updates_file" "$work_dir/updates.env"

incoming="$work_dir/incoming.env"
baseline="$work_dir/current.env"

python3 "$DEPLOY_DIR/scripts/merge_images.py" \
  "$baseline" "$work_dir/updates.env" >"$incoming"

log "Validating candidate release."
compose_for "$incoming" config --quiet

# Check smoke-test syntax before making container changes.
python3 -c \
  'import ast, pathlib; ast.parse(pathlib.Path("scripts/smoke_test.py").read_text())'

log "Logging in to Amazon ECR."
aws ecr get-login-password --region eu-north-1 |
  docker login --username AWS --password-stdin 381904000835.dkr.ecr.eu-north-1.amazonaws.com

log "Pulling candidate images."
compose_for "$incoming" pull

if compose_for "$incoming" up \
  -d --no-build --wait --wait-timeout 300 &&
  smoke_test; then

  # Preserve rollback history when redeploying identical references.
  if ! cmp -s "$incoming" release/current.env; then
    cp -- "$baseline" "$work_dir/previous.env"
    mv -- "$work_dir/previous.env" release/previous.env
    mv -- "$incoming" release/current.env
  fi

  log "Deployment succeeded; successful image references recorded."
else
  log "Deployment failed. Restoring the last successful image list." >&2

  if compose_for "$baseline" up \
    -d --no-build --wait --wait-timeout 300 &&
    smoke_test; then
    log "Rollback passed health and smoke checks."
  else
    log "Rollback failed checks. Inspect service logs." >&2
  fi

  exit 1
fi

# Cleanup failure must not roll back a healthy deployment.
log "Cleaning up old deployment images."

if ! cleanup_images; then
  log "Deployment succeeded, but image cleanup was incomplete or skipped." >&2
fi

log "Deployment script finished."
