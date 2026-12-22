#!/bin/bash
#
# update-all-docker.sh
#
# Finds every Docker Compose project under BASE_DIR, pulls the latest
# images, and recreates only the services whose images actually changed.
# Designed to run unattended from cron.
#
# Safety properties:
#   - a failing project (registry down, bad compose file) never aborts the
#     run for the remaining projects
#   - intentionally stopped projects are left alone
#   - build-only projects (no external images) are skipped
#   - copies of a project in other directories never touch its containers
#   - only dangling images are pruned, so images of stopped or manually
#     managed projects survive
#
set -euo pipefail

# --- Configuration (override via environment) ---
BASE_DIR="${BASE_DIR:-$HOME}"
LOGDIR="${LOGDIR:-$HOME/cron-tasks}"
LOGFILE="${LOGFILE:-$LOGDIR/update-all-docker.log}"
LOCKFILE="${LOCKFILE:-$LOGDIR/update-all-docker.lock}"
DOCKER_BIN="${DOCKER_BIN:-/usr/bin/docker}"
PULL_ATTEMPTS="${PULL_ATTEMPTS:-5}"
PULL_RETRY_DELAY="${PULL_RETRY_DELAY:-20}"

# --- Sanity check ---
if ! command -v "$DOCKER_BIN" >/dev/null 2>&1; then
    echo "Docker not found at $DOCKER_BIN"
    exit 1
fi

# --- Logging ---
mkdir -p "$LOGDIR"
exec >> "$LOGFILE" 2>&1

# --- Prevent overlapping runs (e.g. cron firing while a run is still going) ---
exec 9>"$LOCKFILE"
if ! flock -n 9; then
    echo "=== $(date '+%Y-%m-%d %H:%M:%S') : another run is in progress, exiting ==="
    exit 0
fi

echo "=== $(date '+%Y-%m-%d %H:%M:%S') : start ==="

# Registries sometimes refuse a single request (e.g. ghcr.io 'toomanyrequests'
# with a retry-after of about a millisecond), so one failure is not final.
pull_images() {
    local attempt=1
    until $DOCKER_BIN compose pull --ignore-buildable; do
        if [ "$attempt" -ge "$PULL_ATTEMPTS" ]; then
            return 1
        fi
        echo "Pull attempt $attempt of $PULL_ATTEMPTS failed, retrying in ${PULL_RETRY_DELAY}s..."
        sleep "$PULL_RETRY_DELAY"
        attempt=$((attempt + 1))
    done
}

# --- Find unique compose project directories (-print0/-0: space-safe) ---
find "$BASE_DIR" -maxdepth 5 -type f \( -name "docker-compose.yml" -o -name "docker-compose.yaml" \) -print0 2>/dev/null |
    xargs -0 -r -n1 dirname | sort -u |
while IFS= read -r DIR; do
    echo "--- Checking directory: $DIR"

    if ! cd "$DIR"; then
        echo "Failed to enter $DIR, skipping."
        continue
    fi

    # Skip build-only projects (no external images to update)
    IMAGES=$($DOCKER_BIN compose config 2>/dev/null | grep 'image:' | awk '{print $2}' || true)
    if [ -z "$IMAGES" ]; then
        echo "No external images found (build-only project), skipping."
        continue
    fi

    # Skip stopped projects: don't wake them up or pull images they won't use
    CONTAINERS=$($DOCKER_BIN compose ps -q 2>/dev/null || true)
    if [ -z "$CONTAINERS" ]; then
        echo "Project is not running, skipping."
        continue
    fi

    # Only manage a project from the directory its containers were created from.
    # A copy of a project (backup, source checkout) can have the same compose
    # project name, so 'compose ps' above also lists the live containers, and
    # 'compose up' from the copy would recreate them with the copy's config -
    # e.g. without its .env. Real paths are compared, so a symlink or a trailing
    # slash in BASE_DIR does not make a project look foreign.
    HERE=$(pwd -P)
    FOREIGN=0
    for CID in $CONTAINERS; do
        WD=$($DOCKER_BIN inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$CID" 2>/dev/null || true)
        WD=$(readlink -f -- "$WD" 2>/dev/null || true)
        if [ "$WD" != "$HERE" ]; then
            FOREIGN=1
        fi
    done
    if [ "$FOREIGN" -eq 1 ]; then
        echo "Running containers of this project belong to another directory, skipping."
        continue
    fi

    echo "Pulling latest images..."
    # A failed pull (registry outage, rate limit) must not kill the whole run.
    # --ignore-buildable: don't try to pull locally built images (compose >= 2.20)
    if ! pull_images; then
        echo "Pull failed in $DIR, skipping."
        continue
    fi

    # Compare the image ID each running container uses against the image ID
    # its tag currently points to. Unlike comparing tag digests before/after
    # the pull, this also catches the case where another project sharing the
    # same image already pulled the newer version.
    NEED_RESTART=0
    for CID in $CONTAINERS; do
        RUNNING_ID=$($DOCKER_BIN inspect --format '{{.Image}}' "$CID" 2>/dev/null || echo "unknown")
        IMG_NAME=$($DOCKER_BIN inspect --format '{{.Config.Image}}' "$CID" 2>/dev/null || true)
        [ -z "$IMG_NAME" ] && continue
        CURRENT_ID=$($DOCKER_BIN image inspect --format '{{.Id}}' "$IMG_NAME" 2>/dev/null || echo "unknown")
        if [ "$RUNNING_ID" != "$CURRENT_ID" ]; then
            echo "Image updated: $IMG_NAME"
            NEED_RESTART=1
        fi
    done

    if [ "$NEED_RESTART" -eq 1 ]; then
        echo "Updates detected. Recreating services in $DIR..."
        # 'up -d' recreates only the services whose image changed;
        # no full 'down', so downtime is minimal and networks stay intact
        if ! $DOCKER_BIN compose up -d; then
            echo "Failed to recreate services in $DIR!"
            continue
        fi
        echo "Recreate complete."
    else
        echo "No updates found."
    fi
done

# Remove only dangling images (old layers left behind by updates).
# Deliberately NOT 'prune -a': that would delete images of every stopped
# or manually managed project on the host.
echo "Removing dangling images..."
$DOCKER_BIN image prune -f || true

echo "Image cleanup complete."
echo "=== $(date '+%Y-%m-%d %H:%M:%S') : end ==="
