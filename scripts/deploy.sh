#!/usr/bin/env bash
# =============================================================================
# scripts/deploy.sh - roll one stack out to Docker Swarm, then prove it serves the new build.
# Called by the Jenkinsfile inside sshagent(swarm-deploy-ssh) and withCredentials(ghcr-pull).
# Exit 0 = new version healthy and serving; exit 1 = rollout failed (Swarm or this script rolled back).
# =============================================================================
set -euo pipefail

for v in STACK STACK_FILE IMAGE_REPO IMAGE_TAG PUBLISHED_PORT REPLICAS ASPNETCORE_ENVIRONMENT \
         API_KEY_SECRET SWARM_MANAGER SWARM_USER REGISTRY PULL_USER PULL_TOKEN; do
  [[ -n "${!v:-}" ]] || { echo "deploy.sh: $v is not set" >&2; exit 2; }
done

SERVICE="${STACK}_webapp"
BASE_URL="http://${SWARM_MANAGER}:${PUBLISHED_PORT}"
VERSION_PATH="${VERSION_PATH-/version}"         # set VERSION_PATH="" if the app has no /version endpoint

export DOCKER_HOST="ssh://${SWARM_USER}@${SWARM_MANAGER}"   # every docker command below runs on the leader
DOCKER_CONFIG="$(mktemp -d)"                               # holds only the read-only pull token
export DOCKER_CONFIG
trap 'docker logout "$REGISTRY" >/dev/null 2>&1 || true; rm -rf "$DOCKER_CONFIG"' EXIT

echo "==> ${STACK}: deploying ${IMAGE_REPO}:${IMAGE_TAG} (${REPLICAS} replica(s), port ${PUBLISHED_PORT})"
printf '%s' "$PULL_TOKEN" | docker login "$REGISTRY" -u "$PULL_USER" --password-stdin >/dev/null

# --with-registry-auth forwards the pull token to the nodes; --detach=false waits for the rolling update.
deploy_rc=0
docker stack deploy --with-registry-auth --detach=false -c "$STACK_FILE" "$STACK" || deploy_rc=$?

state="$(docker service inspect "$SERVICE" --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' 2>/dev/null || true)"
image="$(docker service inspect "$SERVICE" --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' 2>/dev/null || true)"
echo "==> update state: ${state:-created}; service image: ${image:-none}"

expected="${IMAGE_REPO}:${IMAGE_TAG}"
running_new=false
[[ "$image" == "$expected" || "$image" == "$expected@"* ]] && running_new=true   # Swarm appends @sha256:<digest>

if [[ $deploy_rc -ne 0 || "$state" == rollback_* || "$state" == paused || "$running_new" != true ]]; then
  echo "Rollout failed: Swarm rolled back or paused the update. Recent task errors:" >&2
  docker service ps --no-trunc --filter desired-state=shutdown "$SERVICE" 2>/dev/null | head -n 6 >&2 || true
  exit 1
fi

echo "==> smoke test ${BASE_URL}"
smoke_ok=true
curl -fsS --retry 10 --retry-delay 3 --retry-all-errors --max-time 5 "${BASE_URL}/healthz" >/dev/null || smoke_ok=false
if [[ "$smoke_ok" == true && -n "$VERSION_PATH" ]]; then
  body="$(curl -fsS --max-time 5 "${BASE_URL}${VERSION_PATH}" || true)"
  [[ "$body" == *"\"${IMAGE_TAG}\""* ]] || smoke_ok=false            # the new build must be the one answering
fi

if [[ "$smoke_ok" != true ]]; then
  echo "Smoke test failed: rolling ${SERVICE} back to its previous image" >&2
  docker service rollback "$SERVICE" >/dev/null 2>&1 || true
  exit 1
fi

echo "==> ${STACK} is healthy and serving ${IMAGE_TAG}"
docker service ls --filter "name=${SERVICE}"
