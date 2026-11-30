#!/usr/bin/env bash
#
# One command for a first look at the app: it builds the sample library
# when it is missing, starts the API and the web app together, and says
# where to open the library and how to scan it.
#
#   npm run dev
#
# The library can be another one: put it in LIB. The catalog and the
# cache live next to it, outside the library — the server watches the
# movie root, and the files it writes into the cache must not start
# another scan:
#
#   LIB=/mnt/nas/movies scripts/dev.sh
#
# When a .env exists in the root of the repository, the server reads its
# configuration from it instead (see .env.example); the variables of the
# shell still win over the file.

set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: scripts/dev.sh

Starts the API and the web app of the workspace together and prints
where to open the library.

  LIB=<directory>   The library to serve. The default is ./sample-library
                    in the root of the repository, built with
                    scripts/make-sample-library.sh when it is not there
                    yet. The catalog and the cache live beside it
                    ($LIB-catalog and $LIB-cache), outside the library.

A .env in the root of the repository (see .env.example) configures the
server instead of the sample library; a variable set in the shell in
front of the command wins over the file.
USAGE
}

case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
  "")
    ;;
  *)
    echo "Unknown argument: $1" >&2
    usage >&2
    exit 2
    ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# The address the API takes comes from the environment and the .env file,
# in that order — the same order the server itself reads them in. The web
# app is told the same address, so its proxy follows a changed port.
API_PORT="${PORT:-$(sed -n 's/^PORT=//p' .env 2> /dev/null | head -1 | tr -d '[:space:]' || true)}"
API_PORT="${API_PORT:-3002}"
API_HOST="${HOST:-$(sed -n 's/^HOST=//p' .env 2> /dev/null | head -1 | tr -d '[:space:]' || true)}"
API_HOST="${API_HOST:-127.0.0.1}"

if [ -f .env ]; then
  # The server reads .env itself. The script builds nothing here: the
  # file may name a real library, and a sample must never be written
  # into it. A missing library only asks for a hint.
  ENV_ROOT="$(sed -n 's/^MOVIE_ROOT=//p' .env | head -1 | tr -d '[:space:]')"
  if [ -n "$ENV_ROOT" ] && [ ! -d "$ENV_ROOT" ]; then
    echo "The .env of this repository names the library $ENV_ROOT, which is not there yet."
    echo "A sample library can be built in it with:"
    echo "  scripts/make-sample-library.sh \"$ENV_ROOT\""
    echo "The server starts anyway; the library stays empty until then."
    echo
  fi
else
  LIB="${LIB:-$ROOT/sample-library}"
  if [ ! -d "$LIB" ]; then
    echo "Building the sample library in $LIB (needs ffmpeg on the PATH) ..."
    "$ROOT/scripts/make-sample-library.sh" "$LIB"
  fi
  mkdir -p "$LIB-catalog" "$LIB-cache"
  export MOVIE_ROOT="$LIB" DB_PATH="$LIB-catalog/catalog.db" CACHE_DIR="$LIB-cache"
fi

LOGS="$(mktemp -d)"
SERVER_PID=""
WEB_PID=""

# npm does not pass a signal on to the script it runs: killing the npm
# process would orphan the server and the web app, and they would keep
# their ports. Each child therefore leads a process group of its own
# (setsid), and the trap kills the whole group, not just the wrapper.
cleanup() {
  [ -n "$SERVER_PID" ] && kill -- -"$SERVER_PID" 2> /dev/null || true
  [ -n "$WEB_PID" ] && kill -- -"$WEB_PID" 2> /dev/null || true
  rm -rf "$LOGS"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

echo "Starting the API and the web app ..."
setsid npm run dev --workspace @mobile-cinema/server > "$LOGS/server.log" 2>&1 &
SERVER_PID=$!
API_TARGET="http://$API_HOST:$API_PORT" setsid npm run dev --workspace @mobile-cinema/web > "$LOGS/web.log" 2>&1 &
WEB_PID=$!

# The API is up when health answers; the web app announces the port it
# took in its output. Neither should hold the script hostage: after
# half a minute the script prints what it knows.
for _ in $(seq 1 60); do
  curl -sf "http://$API_HOST:$API_PORT/api/health" > /dev/null 2>&1 && break
  sleep 0.5
done

WEB_URL=""
for _ in $(seq 1 60); do
  WEB_URL="$(grep -oE 'http://localhost:[0-9]+' "$LOGS/web.log" 2> /dev/null | head -1)"
  [ -n "$WEB_URL" ] && break
  sleep 0.5
done

echo
if [ -n "$WEB_URL" ]; then
  echo "The library is open at $WEB_URL"
else
  echo "The web app did not say its address within 30 seconds; its output is in $LOGS/web.log."
fi
echo "The API answers at http://$API_HOST:$API_PORT/api"
echo "Scan the library with:"
echo "  curl -X POST http://$API_HOST:$API_PORT/api/scan"
echo
echo "Stop everything with Ctrl-C."

# When one of the two wrappers exits, the other has nothing to serve;
# stop it too. A crash does not exit the server wrapper on its own:
# node --watch keeps watching for changes — stop the script by hand.
wait -n "$SERVER_PID" "$WEB_PID" || true
cleanup
