#!/usr/bin/env bash
set -Eeuo pipefail

: "${AWS_REGION:?AWS_REGION is required}"
: "${IMAGE_URI:?IMAGE_URI is required}"
APP_HOST_PORT="${APP_HOST_PORT:-8080}"

if [[ ! "$APP_HOST_PORT" =~ ^[1-9][0-9]{0,4}$ ]] || ((APP_HOST_PORT > 65535)); then
  echo "APP_HOST_PORT must be an integer from 1 to 65535." >&2
  exit 1
fi

container_name="devops-care-guide"
old_image=""
rollback_enabled=0

wait_for_health() {
  local attempt
  for ((attempt = 1; attempt <= 45; attempt++)); do
    if docker exec "$container_name" python -c \
      "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2)" \
      >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

on_exit() {
  local exit_status="$1"
  trap - EXIT
  if ((exit_status != 0 && rollback_enabled == 1)); then
    set +e
    echo "Deployment failed; restoring the previous container image."
    docker rm --force "$container_name" >/dev/null 2>&1
    if [[ -n "$old_image" ]]; then
      if docker run --detach \
        --name "$container_name" \
        --restart unless-stopped \
        --publish "${APP_HOST_PORT}:8000" \
        "$old_image"; then
        if wait_for_health; then
          echo "Previous image restored and healthy: $old_image"
        else
          echo "Previous image was restarted but did not pass its health check." >&2
          docker logs --tail 80 "$container_name" >&2
        fi
      else
        echo "Failed to restart the previous image: $old_image" >&2
      fi
    else
      echo "No previous container image was available to restore." >&2
    fi
    set -e
  fi
  exit "$exit_status"
}

registry="${IMAGE_URI%%/*}"
aws ecr get-login-password --region "$AWS_REGION" |
  docker login --username AWS --password-stdin "$registry"

old_image="$(docker inspect --format='{{.Config.Image}}' "$container_name" 2>/dev/null || true)"
docker pull "$IMAGE_URI"
rollback_enabled=1
trap 'on_exit $?' EXIT
docker rm --force "$container_name" >/dev/null 2>&1 || true

docker run --detach \
  --name "$container_name" \
  --restart unless-stopped \
  --publish "${APP_HOST_PORT}:8000" \
  "$IMAGE_URI"

if ! wait_for_health; then
  echo "New container failed its /health smoke test." >&2
  docker logs --tail 80 "$container_name" >&2
  exit 1
fi

rollback_enabled=0
echo "Deployment healthy: $IMAGE_URI"
