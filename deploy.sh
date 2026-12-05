#!/usr/bin/env bash

set -Eeuo pipefail

APP_DIR="/var/www/node-project/node-mysql-project"
BRANCH="main"
CONTAINER_NAME="node-mysql-project-docker"
IMAGE_NAME="node-mysql-project-node-app:latest"
APP_URL="http://127.0.0.1:3001/"
HEALTH_RETRIES=15
HEALTH_INTERVAL=2

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

fail() {
    log "ERROR: $*"
    exit 1
}

cd "$APP_DIR" || fail "Project directory not found."

[[ $EUID -ne 0 ]] || fail "Do not run with sudo. Run as project owner."

command -v git >/dev/null || fail "Git not installed."
command -v docker >/dev/null || fail "Docker not installed."
command -v curl >/dev/null || fail "curl not installed."
command -v flock >/dev/null || fail "flock not installed."

docker compose version >/dev/null 2>&1 || fail "Docker Compose unavailable."

exec 9>/tmp/node-mysql-project-deploy.lock
flock -n 9 || fail "Another deployment is already running."

log "Starting Docker deployment..."

git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || fail "Not a Git repository."

CURRENT_BRANCH="$(git branch --show-current)"
[[ "$CURRENT_BRANCH" == "$BRANCH" ]] \
    || fail "Expected branch $BRANCH, found $CURRENT_BRANCH."

if ! git diff --quiet || ! git diff --cached --quiet; then
    fail "Tracked local changes found. Commit or safely back them up first."
fi

log "Fetching latest code..."
git fetch origin "$BRANCH" || fail "Git fetch failed."

git merge-base --is-ancestor HEAD "origin/$BRANCH" \
    || fail "Branch has diverged or local commits are ahead of GitHub."

if ! git diff --quiet HEAD "origin/$BRANCH" --; then
    git merge --ff-only "origin/$BRANCH" \
        || fail "Git fast-forward update failed."
fi

[[ -f Dockerfile ]] || fail "Dockerfile missing."
[[ -f compose.yaml ]] || fail "compose.yaml missing."
[[ -f .env ]] || fail ".env file missing."
[[ -f package.json ]] || fail "package.json missing."

log "Validating Docker Compose configuration..."
docker compose config -q || fail "Compose configuration invalid."

OLD_IMAGE_ID=""
if docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    OLD_IMAGE_ID="$(docker inspect "$CONTAINER_NAME" --format '{{.Image}}')"
    log "Previous image: $OLD_IMAGE_ID"
else
    log "No previous container found."
fi

log "Building new Docker image..."
docker compose build node-app || fail "Docker image build failed."

NEW_IMAGE_ID="$(docker image inspect "$IMAGE_NAME" --format '{{.Id}}')" \
    || fail "New image not found."

log "New image: $NEW_IMAGE_ID"

rollback() {
    local reason="$1"

    log "Deployment failed: $reason"

    if [[ -n "$OLD_IMAGE_ID" ]]; then
        log "Restoring previous Docker image..."

        docker tag "$OLD_IMAGE_ID" "$IMAGE_NAME" || return 1

        docker compose up -d --no-build --force-recreate node-app \
            || return 1

        log "Rollback command completed."
    else
        log "No previous image available for rollback."
    fi

    return 0
}

log "Starting updated container..."

if ! docker compose up -d --no-build --force-recreate node-app; then
    rollback "Container recreation failed." || true
    fail "Deployment failed."
fi

log "Checking application health..."

HEALTHY=0

for ((i=1; i<=HEALTH_RETRIES; i++)); do
    if curl -fsS --max-time 3 "$APP_URL" >/dev/null; then
        HEALTHY=1
        break
    fi

    log "Health check attempt $i/$HEALTH_RETRIES failed."
    sleep "$HEALTH_INTERVAL"
done

if [[ "$HEALTHY" -ne 1 ]]; then
    rollback "Application health check failed." || true
    fail "Application is not healthy after deployment."
fi

log "Deployment successful."
log "Current commit: $(git rev-parse --short HEAD)"
log "Running image: $(docker inspect "$CONTAINER_NAME" --format '{{.Image}}')"
log "Application HTTP health check: PASS"
