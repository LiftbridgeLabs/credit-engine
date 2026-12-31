#!/usr/bin/env bash
# Starts a built image with an empty database and checks that it really works:
# the page, the version stamp, the worker, every scheduled job and the scheduler.
# The page can load while the background jobs are crashing, so it isn't enough
# to check the page.
#
#   tools/start-check.sh <image> <expected version>
#
# Uses its own network and containers, and removes them at the end.
set -euo pipefail

image="${1:?which image?}"
version="${2:?which version should it report?}"
name="start-check-$$"

cleanup() {
  docker rm -f -v "$name-app" "$name-postgres" "$name-redis" >/dev/null 2>&1 || true
  docker network rm "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
  echo "FAILED: $1"
  echo "--- the app's log (last 150 lines) ---"
  docker logs --tail 150 "$name-app" 2>&1 || true
  exit 1
}

# Tries a command once a second until it works or the seconds run out.
wait_for() {
  local seconds="$1"; shift
  for _ in $(seq "$seconds"); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  return 1
}

# The whole log is read first: a pipe into grep -q can stop early and count as a failure.
log_has() {
  local log; log="$(docker logs "$name-app" 2>&1)"
  grep -Eq "$1" <<<"$log"
}

in_app() { docker exec "$name-app" python -c "$1"; }

docker network create "$name" >/dev/null
# The same versions as docker-compose.yml.
docker run -d --name "$name-postgres" --network "$name" --network-alias postgres \
  -e POSTGRES_USER=creditengine -e POSTGRES_PASSWORD=creditengine -e POSTGRES_DB=creditengine \
  postgres:16-alpine >/dev/null
docker run -d --name "$name-redis" --network "$name" --network-alias redis redis:7-alpine >/dev/null
wait_for 60 docker exec "$name-postgres" pg_isready -h localhost || fail "the database didn't start"
wait_for 30 docker exec "$name-redis" redis-cli ping || fail "redis didn't start"

docker run -d --name "$name-app" --network "$name" \
  -e DATABASE_URL=postgresql+psycopg2://creditengine:creditengine@postgres:5432/creditengine \
  -e REDIS_URL=redis://redis:6379/0 \
  -e SECRET_KEY=only-for-this-check-0123456789abcdef \
  -e PLEX_CLIENT_IDENTIFIER=start-check \
  "$image" >/dev/null

wait_for 60 in_app "import httpx; httpx.get('http://127.0.0.1:5173/health').raise_for_status()" \
  || fail "the web server didn't start"
in_app "
import httpx
page = httpx.get('http://127.0.0.1:5173/')
page.raise_for_status()
assert '<div id=\"root\"' in page.text, 'the page is missing'
found = httpx.get('http://127.0.0.1:5173/api/settings/version').json()['version']
assert found == '$version', f'it says version {found}, not $version'
" || fail "the page or the version is wrong"
echo "ok: the page loads and says version $version"

wait_for 60 docker exec "$name-app" celery -A app.celery_app inspect ping --timeout 5 \
  || fail "the background worker didn't start"
echo "ok: the background worker answers"

in_app "
from app.celery_app import celery_app
jobs = sorted({entry['task'] for entry in celery_app.conf.beat_schedule.values()})
assert jobs, 'no scheduled jobs found'
for job in jobs:
    celery_app.send_task(job).get(timeout=60)
    print('ok: ran', job)
" || fail "a scheduled job didn't finish"

# The most frequent jobs are due every minute.
wait_for 100 log_has 'Scheduler: Sending due task' || fail "the scheduler didn't send a job"
echo "ok: the scheduler sends jobs on its own"

if log_has 'exited: (web|worker|beat)|gave up:|Traceback \(most recent call last\)'; then
  fail "something crashed or restarted along the way"
fi
echo "ok: nothing crashed or restarted"
