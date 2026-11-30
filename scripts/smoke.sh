#!/usr/bin/env bash
#
# The end-to-end smoke test: a real server against a real library.
#
# The script builds a small sample library with ffmpeg (through the same
# make-sample-library.sh the developer uses), boots the API server against
# it on a free port, and then walks every endpoint the player depends on:
# the scan, the list, the detail, the poster, a range request over the
# progressive stream, the HLS pipeline, the subtitles and the playback
# progress.
#
# It passes on a clean checkout — when node_modules is missing it runs
# npm ci first — and it stops at the first endpoint that answers wrong,
# with a loud FAIL and the answer that was actually received. Everything
# it builds lives in a temporary directory that is removed again at the
# end; when a check fails, the directory is kept (its path is printed)
# so the log of the server can be read.

set -euo pipefail

# --- the layout ---------------------------------------------------------------

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVER="$ROOT/apps/server/src/index.ts"
LIB_BUILDER="$ROOT/scripts/make-sample-library.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/mobile-cinema-smoke.XXXXXX")"
LIB="$TMP/library"
DB_PATH="$TMP/catalog/catalog.db"
CACHE_DIR="$TMP/cache"
SERVER_LOG="$TMP/server.log"
BODY="$TMP/body"
HEADERS="$TMP/headers"

SERVER_PID=""
FAILED=""
PASS_COUNT=0

cleanup() {
  if [ -n "$SERVER_PID" ]; then
    # The transcode runs ffmpeg as a child of the server; it is asked to
    # stop first, then the server, and nothing is left behind.
    pkill -TERM -P "$SERVER_PID" 2>/dev/null || true
    kill -TERM "$SERVER_PID" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      kill -0 "$SERVER_PID" 2>/dev/null || break
      sleep 0.2
    done
    kill -KILL "$SERVER_PID" 2>/dev/null || true
  fi
  if [ -n "$FAILED" ]; then
    echo "The smoke workspace is kept in $TMP (the log of the server: $SERVER_LOG)." >&2
  else
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

fail() {
  FAILED=1
  echo "FAIL: $*" >&2
  exit 1
}

expect() {
  # expect <what was checked> <what was expected> <what came back>
  if [ "$2" = "$3" ]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "  ok: $1"
  else
    fail "$1 — expected '$2', got '$3'"
  fi
}

# The value at the end of a JSON path: jsonq '.items[0].total' < body.json
jsonq() {
  node -p "JSON.parse(require('fs').readFileSync(0))$1"
}

# The status code of a request, its body into a file: code <file> <curl args…>
code() {
  local file="$1"
  shift
  curl -sS -o "$file" -w '%{http_code}' "$@"
}

# --- the preflight ------------------------------------------------------------

command -v node >/dev/null || fail "node is not on the PATH"
command -v ffmpeg >/dev/null || fail "ffmpeg is not on the PATH (the sample library needs it)"
command -v ffprobe >/dev/null || fail "ffprobe is not on the PATH (the scan needs it)"

[ -f "$SERVER" ] || fail "the server entry point is missing at $SERVER"
[ -f "$LIB_BUILDER" ] || fail "the sample library builder is missing at $LIB_BUILDER"

if [ ! -d "$ROOT/node_modules" ]; then
  echo "A clean checkout: installing the dependencies first (npm ci)…"
  (cd "$ROOT" && npm ci --no-audit --no-fund) || fail "npm ci failed"
fi

# --- a free port ---------------------------------------------------------------

PORT="$(node -e 'const net=require("net");const s=net.createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')" ||
  fail "no free port could be found"
BASE="http://127.0.0.1:$PORT"

# --- the sample library ---------------------------------------------------------

echo "Building the sample library in $LIB…"
"$LIB_BUILDER" "$LIB" >/dev/null || fail "the sample library could not be built"
mkdir -p "$(dirname "$DB_PATH")" "$CACHE_DIR"

# --- boot -----------------------------------------------------------------------

echo "Starting the server on $BASE…"
MOVIE_ROOT="$LIB" DB_PATH="$DB_PATH" CACHE_DIR="$CACHE_DIR" PORT="$PORT" HOST=127.0.0.1 \
  node "$SERVER" >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!

HEALTHY=""
for _ in $(seq 1 60); do
  if curl -fsS "$BASE/api/health" -o "$BODY" 2>/dev/null; then
    HEALTHY=1
    break
  fi
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    tail -20 "$SERVER_LOG" >&2 || true
    fail "the server died before it answered (its log is above)"
  fi
  sleep 0.5
done
[ -n "$HEALTHY" ] || {
  tail -20 "$SERVER_LOG" >&2 || true
  fail "the server did not answer /api/health within 30 s (its log is above)"
}
expect "health answers ok" ok "$(jsonq '.status' <"$BODY")"
expect "health names the library" "$LIB" "$(jsonq '.movieRoot' <"$BODY")"

# --- the scan --------------------------------------------------------------------

echo "Scanning the library…"
STATUS="$(code "$BODY" -X POST "$BASE/api/scan")"
if [ "$STATUS" = 202 ] || [ "$STATUS" = 200 ]; then
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "  ok: the scan is accepted ($STATUS)"
else
  fail "POST /api/scan — expected 202, got $STATUS with: $(cat "$BODY")"
fi

SCAN_DONE=""
for _ in $(seq 1 120); do
  code "$BODY" "$BASE/api/scan/status" >/dev/null
  if [ "$(jsonq '.state' <"$BODY")" = idle ]; then
    SCAN_DONE=1
    break
  fi
  sleep 0.5
done
[ -n "$SCAN_DONE" ] || fail "the scan did not finish within 60 s"
expect "the scan counted the three movies" 3 "$(jsonq '.run.counts.videos' <"$BODY")"

# --- the list and the detail -------------------------------------------------------

STATUS="$(code "$BODY" "$BASE/api/movies")"
expect "the list answers 200" 200 "$STATUS"
expect "the list holds the three movies" 3 "$(jsonq '.total' <"$BODY")"

MP4_ID="$(jsonq '.items.find(m => m.title === "Night Bus to Vienna").id' <"$BODY")"
MKV_ID="$(jsonq '.items.find(m => m.title === "The Quiet Harbour").id' <"$BODY")"
[ "$MP4_ID" != undefined ] || fail "the mp4 movie is not in the list"
[ "$MKV_ID" != undefined ] || fail "the mkv movie is not in the list"

STATUS="$(code "$BODY" -G --data-urlencode "q=Night Bus" "$BASE/api/movies")"
expect "the search narrows the list to one" 200 "$STATUS"
expect "the search finds the mp4 movie only" 1 "$(jsonq '.total' <"$BODY")"

STATUS="$(code "$BODY" "$BASE/api/movies?limit=0")"
expect "a broken query is refused" 400 "$STATUS"
expect "a broken query is named" VALIDATION_ERROR "$(jsonq '.error.code' <"$BODY")"

STATUS="$(code "$BODY" "$BASE/api/movies/$MP4_ID")"
expect "the detail answers 200" 200 "$STATUS"
expect "the detail advertises the progressive stream" \
  true "$(jsonq '.movie.playbackModes.includes("progressive")' <"$BODY")"
expect "the detail names the stream url" "/api/stream/$MP4_ID" "$(jsonq '.movie.streamUrl' <"$BODY")"
expect "the detail has no hls url before a transcode" null "$(jsonq '.movie.hlsUrl' <"$BODY")"

SUBTITLE_URL="$(jsonq '.movie.subtitles[0].vttUrl' <"$BODY")"
[ "$SUBTITLE_URL" != null ] || fail "the mp4 movie has no subtitle track"

STATUS="$(code "$BODY" "$BASE/api/movies/99999")"
expect "an unknown movie is not found" 404 "$STATUS"
expect "the unknown movie is named" MOVIE_NOT_FOUND "$(jsonq '.error.code' <"$BODY")"

# --- the poster ----------------------------------------------------------------------

STATUS="$(code "$BODY" "$BASE/api/posters/$MP4_ID")"
expect "the poster answers 200" 200 "$STATUS"
SIZE="$(wc -c <"$BODY")"
[ "$SIZE" -gt 1000 ] || fail "the poster is $SIZE bytes — no real image came back"
PASS_COUNT=$((PASS_COUNT + 1))
echo "  ok: the poster is a real image ($SIZE bytes)"

# --- the progressive stream -------------------------------------------------------------

curl -sI "$BASE/api/stream/$MP4_ID" >"$HEADERS"
grep -qi '^accept-ranges: bytes' "$HEADERS" ||
  fail "the stream does not accept ranges — seek is impossible"
grep -qi '^content-length:' "$HEADERS" ||
  fail "the HEAD of the stream carries no content-length"
PASS_COUNT=$((PASS_COUNT + 1))
echo "  ok: the stream head accepts ranges"

RESULT="$(curl -sS -r 0-1023 -D "$HEADERS" -o "$BODY" -w '%{http_code}' "$BASE/api/stream/$MP4_ID")"
expect "a range request answers 206" 206 "$RESULT"
grep -qi '^content-range: bytes 0-1023/' "$HEADERS" ||
  fail "the range answer carries no 'bytes 0-1023/<size>' content-range"
SIZE="$(wc -c <"$BODY")"
expect "the range answer holds exactly the asked bytes" 1024 "$SIZE"

STATUS="$(code "$BODY" "$BASE/api/stream/$MKV_ID")"
expect "an mkv is refused for progressive playback" 415 "$STATUS"
expect "the refusal names the format" UNSUPPORTED_FORMAT "$(jsonq '.error.code' <"$BODY")"

STATUS="$(code "$BODY" "$BASE/api/stream/abc")"
expect "a stream of a broken id is refused" 400 "$STATUS"

# --- the hls pipeline ---------------------------------------------------------------------

echo "Transcoding an mkv into HLS (this is the slow part)…"
STATUS="$(code "$BODY" "$BASE/api/hls/$MKV_ID/master.m3u8")"
if [ "$STATUS" = 202 ] || [ "$STATUS" = 200 ]; then
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "  ok: the first playlist request answers $STATUS"
else
  fail "GET master.m3u8 — expected 202 (transcoding) or 200 (ready), got $STATUS with: $(cat "$BODY")"
fi

HLS_READY=""
for _ in $(seq 1 240); do
  STATUS="$(code "$BODY" "$BASE/api/hls/$MKV_ID/master.m3u8")"
  if [ "$STATUS" = 200 ]; then
    HLS_READY=1
    break
  fi
  sleep 0.5
done
[ -n "$HLS_READY" ] || fail "the master playlist did not become ready within 120 s"
EXPECT="$(curl -sS -o /dev/null -w '%{content_type}' "$BASE/api/hls/$MKV_ID/master.m3u8")"
expect "the master playlist is served as a playlist" application/vnd.apple.mpegurl "$EXPECT"

RENDITION="$(awk 'NF && $0 !~ /^#/ {print; exit}' "$BODY")"
[ -n "$RENDITION" ] || fail "the master playlist names no rendition"

STATUS="$(code "$BODY" "$BASE/api/hls/$MKV_ID/$RENDITION")"
expect "the rendition playlist answers 200" 200 "$STATUS"
EXPECT="$(curl -sS -o /dev/null -w '%{content_type}' "$BASE/api/hls/$MKV_ID/$RENDITION")"
expect "the rendition playlist is served as a playlist" application/vnd.apple.mpegurl "$EXPECT"

SEGMENT="$(awk 'NF && $0 !~ /^#/ {print; exit}' "$BODY")"
[ -n "$SEGMENT" ] || fail "the rendition playlist names no segment"

# A segment is named relative to the playlist it is listed in, not
# relative to the master: what the player resolves, the smoke resolves.
case "$SEGMENT" in
  http://* | https://*) SEGMENT_URL="$SEGMENT" ;;
  /*) SEGMENT_URL="$BASE$SEGMENT" ;;
  *) SEGMENT_URL="$BASE/api/hls/$MKV_ID/${RENDITION%/*}/$SEGMENT" ;;
esac

RESULT="$(curl -sS -o "$BODY" -w '%{http_code} %{content_type} %{size_download}' "$SEGMENT_URL")"
read -r STATUS CONTENT_TYPE SEGMENT_SIZE <<<"$RESULT"
expect "a segment answers 200" 200 "$STATUS"
expect "a segment is served as a transport stream" video/mp2t "$CONTENT_TYPE"
[ "$SEGMENT_SIZE" -gt 0 ] || fail "the segment is empty"
PASS_COUNT=$((PASS_COUNT + 1))
echo "  ok: a segment carries $SEGMENT_SIZE bytes of video"

STATUS="$(code "$BODY" "$BASE/api/movies/$MKV_ID")"
expect "the detail now advertises hls" true "$(jsonq '.movie.playbackModes.includes("hls")' <"$BODY")"
expect "the detail names the hls url" "/api/hls/$MKV_ID/master.m3u8" "$(jsonq '.movie.hlsUrl' <"$BODY")"

# --- the subtitles ---------------------------------------------------------------------------

STATUS="$(code "$BODY" "$BASE$SUBTITLE_URL")"
expect "the subtitle answers 200" 200 "$STATUS"
head -1 "$BODY" | grep -q '^WEBVTT' || fail "the subtitle is not WebVTT: $(head -1 "$BODY")"
PASS_COUNT=$((PASS_COUNT + 1))
echo "  ok: the subtitle is WebVTT"

STATUS="$(code "$BODY" "$BASE/api/movies/$MP4_ID/script?lang=en")"
expect "the script answers 200" 200 "$STATUS"
expect "the script uses the asked language" false "$(jsonq '.fallback' <"$BODY")"
[ "$(jsonq '.text.length' <"$BODY")" -gt 0 ] || fail "the script of the movie is empty"
PASS_COUNT=$((PASS_COUNT + 1))
echo "  ok: the script carries the text of the subtitle"

STATUS="$(code "$BODY" "$BASE/api/movies/$MP4_ID/script?lang=fr")"
expect "a missing language falls back" 200 "$STATUS"
expect "the fallback is said" true "$(jsonq '.fallback' <"$BODY")"

# --- the playback progress ---------------------------------------------------------------------

STATUS="$(code "$BODY" -H 'content-type: application/json' \
  -d "{\"mediaItemId\":$MP4_ID,\"positionMs\":4200}" "$BASE/api/progress")"
expect "a position is accepted" 201 "$STATUS"
expect "the position is answered back" 4200 "$(jsonq '.progress.positionMs' <"$BODY")"

STATUS="$(code "$BODY" "$BASE/api/progress/$MP4_ID")"
expect "the position is read back" 200 "$STATUS"
expect "the position is where it was left" 4200 "$(jsonq '.progress.positionMs' <"$BODY")"

# A second post for the same movie moves the row, it does not add one.
STATUS="$(code "$BODY" -H 'content-type: application/json' \
  -d "{\"mediaItemId\":$MP4_ID,\"positionMs\":4500}" "$BASE/api/progress")"
expect "a second position is accepted" 201 "$STATUS"
STATUS="$(code "$BODY" -G --data-urlencode "limit=12" "$BASE/api/progress")"
expect "the list of watched movies answers 200" 200 "$STATUS"
expect "the position moved" 4500 "$(jsonq '.items[0].positionMs' <"$BODY")"
expect "the movie is in the list once" 1 "$(jsonq '.items.length' <"$BODY")"

STATUS="$(code "$BODY" -H 'content-type: application/json' \
  -d '{"mediaItemId":99999,"positionMs":1}' "$BASE/api/progress")"
expect "a position of an unknown movie is refused" 404 "$STATUS"
expect "the unknown movie is named" MOVIE_NOT_FOUND "$(jsonq '.error.code' <"$BODY")"

# --- the end --------------------------------------------------------------------------------------

echo
echo "All $PASS_COUNT checks passed: scan, list, search, detail, poster,"
echo "progressive stream with ranges, HLS, subtitles and progress."
