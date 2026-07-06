#!/usr/bin/env bash

set -Eeuo pipefail

readonly DEPLOY_ROOT="${1:-$HOME/delivery-deploy}"
readonly BACKEND_DIR="$DEPLOY_ROOT/delivery_backend"
readonly FRONTEND_DIR="$DEPLOY_ROOT/delivery_frontend"
readonly COMPOSE_FILE="$BACKEND_DIR/docker-compose.aws.yml"
readonly ENV_FILE="$BACKEND_DIR/.env"
readonly STATE_DIR="$DEPLOY_ROOT/.cicd"
readonly LOCK_FILE="$STATE_DIR/deploy.lock"

log() {
  printf '[%s] %s\n' "$(date --iso-8601=seconds)" "$*"
}

fail() {
  log "ERROR: $*"
  exit 1
}

for command in git flock curl; do
  command -v "$command" >/dev/null 2>&1 || fail "Required command not found: $command"
done

if docker info >/dev/null 2>&1; then
  DOCKER=(docker)
elif sudo -n docker info >/dev/null 2>&1; then
  DOCKER=(sudo -n docker)
else
  fail "Docker is unavailable for the SSH user (including passwordless sudo)"
fi

dc() {
  "${DOCKER[@]}" compose \
    -f "$COMPOSE_FILE" \
    --env-file "$ENV_FILE" \
    "$@"
}

docker_inspect() {
  "${DOCKER[@]}" inspect "$@"
}

diagnostics() {
  local exit_code=$?
  trap - ERR
  log "Deployment failed with exit code $exit_code"
  dc ps || true
  dc logs --tail=120 backend frontend nginx db certbot || true
  exit "$exit_code"
}

trap diagnostics ERR

mkdir -p "$STATE_DIR"
exec 9>"$LOCK_FILE"
flock -w 600 9 || fail "Another deployment still holds $LOCK_FILE"

test -d "$BACKEND_DIR/.git" || fail "Backend repository not found at $BACKEND_DIR"
test -d "$FRONTEND_DIR/.git" || fail "Frontend repository not found at $FRONTEND_DIR"
test -f "$ENV_FILE" || fail "Production environment file not found at $ENV_FILE"

validate_checkout() {
  local repo="$1"
  local allow_nginx_override="${2:-false}"
  local branch
  local status_line
  local path

  branch="$(git -C "$repo" branch --show-current)"
  [[ "$branch" == "main" ]] || fail "$repo must be on main (found: $branch)"

  while IFS= read -r status_line; do
    [[ -z "$status_line" ]] && continue
    path="${status_line:3}"
    if [[ "$allow_nginx_override" == "true" &&
          "$path" == "deploy/nginx/default.conf" &&
          "${status_line:0:2}" == " M" ]]; then
      log "Keeping the EC2-specific Nginx domain override"
      continue
    fi
    fail "Unexpected local change in $repo: $status_line"
  done < <(git -C "$repo" status --porcelain --untracked-files=all)
}

validate_checkout "$BACKEND_DIR" true
validate_checkout "$FRONTEND_DIR"

backend_before_update="$(git -C "$BACKEND_DIR" rev-parse HEAD)"
frontend_before_update="$(git -C "$FRONTEND_DIR" rev-parse HEAD)"
previous_backend="$(cat "$STATE_DIR/backend.sha" 2>/dev/null || printf '%s' "$backend_before_update")"
previous_frontend="$(cat "$STATE_DIR/frontend.sha" 2>/dev/null || printf '%s' "$frontend_before_update")"

update_repository() {
  local repo="$1"
  log "Updating $(basename "$repo") with a fast-forward merge"
  git -C "$repo" fetch --prune origin main
  git -C "$repo" merge --ff-only origin/main
}

update_repository "$BACKEND_DIR"
update_repository "$FRONTEND_DIR"

current_backend="$(git -C "$BACKEND_DIR" rev-parse HEAD)"
current_frontend="$(git -C "$FRONTEND_DIR" rev-parse HEAD)"

changed_files() {
  local repo="$1"
  local from="$2"
  local to="$3"

  if [[ "$from" == "$to" ]]; then
    return 0
  fi

  if git -C "$repo" cat-file -e "${from}^{commit}" 2>/dev/null; then
    git -C "$repo" diff --name-only "$from" "$to"
  else
    git -C "$repo" ls-tree -r --name-only "$to"
  fi
}

backend_changes="$(changed_files "$BACKEND_DIR" "$previous_backend" "$current_backend")"
frontend_changes="$(changed_files "$FRONTEND_DIR" "$previous_frontend" "$current_frontend")"

log "Backend target commit: $current_backend"
log "Frontend target commit: $current_frontend"
printf '%s\n' "$backend_changes" | sed '/^$/d; s/^/[backend] /'
printf '%s\n' "$frontend_changes" | sed '/^$/d; s/^/[frontend] /'

backend_build=false
frontend_build=false
compose_changed=false
nginx_changed=false

if grep -Eq '^(\.dockerignore$|Dockerfile$|pom\.xml$|mvnw$|\.mvn/|src/)' <<<"$backend_changes"; then
  backend_build=true
fi

if grep -Eq '^(\.dockerignore$|Dockerfile$|docker-entrypoint\.sh$|nginx\.conf\.template$|package(-lock)?\.json$|tsconfig.*\.json$|vite\.config\.|index\.html$|src/)' <<<"$frontend_changes"; then
  frontend_build=true
fi

if grep -qx 'docker-compose.aws.yml' <<<"$backend_changes"; then
  compose_changed=true
  backend_build=true
  frontend_build=true
fi

if grep -qx 'deploy/nginx/default.conf' <<<"$backend_changes"; then
  nginx_changed=true
fi

log "Validating the rendered production Compose configuration"
dc config --quiet

if [[ "$compose_changed" == "true" ]]; then
  log "Pulling external images referenced by the updated Compose file"
  dc pull db nginx certbot
fi

build_services=()
[[ "$backend_build" == "true" ]] && build_services+=(backend)
[[ "$frontend_build" == "true" ]] && build_services+=(frontend)

if ((${#build_services[@]} > 0)); then
  log "Building changed services: ${build_services[*]}"
  dc build "${build_services[@]}"
else
  log "No application image rebuild is required"
fi

log "Ensuring PostgreSQL is running"
dc up -d --no-build --wait --wait-timeout 120 db

if ((${#build_services[@]} > 0)); then
  log "Replacing only rebuilt services: ${build_services[*]}"
  dc up -d --no-deps --no-build "${build_services[@]}"
fi

if [[ "$compose_changed" == "true" ]]; then
  log "Applying Compose changes (unchanged containers are preserved)"
  dc up -d --no-build --remove-orphans
else
  log "Ensuring all declared services are running"
  dc up -d --no-build
fi

if [[ "$backend_build" == "true" ||
      "$frontend_build" == "true" ||
      "$nginx_changed" == "true" ]]; then
  log "Validating and reloading Nginx"
  dc exec -T nginx nginx -t
  dc exec -T nginx nginx -s reload
fi

wait_for_container() {
  local service="$1"
  local require_health="${2:-false}"
  local container_id
  local running
  local health

  for _ in {1..36}; do
    container_id="$(dc ps -q "$service")"
    if [[ -n "$container_id" ]]; then
      running="$(docker_inspect --format '{{.State.Running}}' "$container_id")"
      health="$(docker_inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$container_id")"
      if [[ "$running" == "true" &&
            ("$require_health" == "false" || "$health" == "healthy") ]]; then
        log "$service is running${health:+ ($health)}"
        return 0
      fi
    fi
    sleep 5
  done

  fail "$service did not become ready within 180 seconds"
}

wait_for_container db true
wait_for_container backend true
wait_for_container frontend
wait_for_container nginx
wait_for_container certbot

log "Checking the application through the local HTTPS entry point"
curl --fail --silent --show-error --insecure \
  --retry 10 --retry-all-errors --retry-delay 3 \
  --connect-timeout 5 \
  https://127.0.0.1/v3/api-docs >/dev/null

printf '%s\n' "$current_backend" > "$STATE_DIR/backend.sha"
printf '%s\n' "$current_frontend" > "$STATE_DIR/frontend.sha"

dc ps
log "Deployment completed successfully"
