#!/usr/bin/env bash
# Exercises clipcrate-publish.sh against two throwaway local registries that
# stand in for staging and production. Runs on pull requests, because the real
# publish job only ever runs on main.
#
# Usage: clipcrate-publish-test.sh <local-image>
# Any local image works as the base. The test stamps its own commit labels.
set -euo pipefail

base_image="${1:?usage: clipcrate-publish-test.sh <local-image>}"
script="$(cd "$(dirname "$0")" && pwd)/clipcrate-publish.sh"

SHA_A=aaaaaaa111111111111111111111111111111111
SHA_B=aaaaaaa222222222222222222222222222222222
SHORT=aaaaaaa
STAGING=localhost:5057/project/containers-staging/clipcrate
PRODUCTION=localhost:5058/project/containers-production/clipcrate

work="$(mktemp -d)"
cleanup() {
  docker rm -f clipcrate-test-staging clipcrate-test-production >/dev/null 2>&1 || true
  docker rmi clipcrate-publish-test:one clipcrate-publish-test:two clipcrate-publish-test:other >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

echo '{}' > "${work}/auth.json"
cat > "${work}/registries.conf" <<'CONF'
[[registry]]
location = "localhost:5057"
insecure = true

[[registry]]
location = "localhost:5058"
insecure = true
CONF
export CONTAINERS_REGISTRIES_CONF="${work}/registries.conf"

# Two different images that claim commit A, and one that claims commit B.
make_archive() {
  local name="$1" revision="$2" container
  container="$(docker create "$base_image")"
  docker commit --change "LABEL org.opencontainers.image.revision=${revision}" \
    --change "ENV PUBLISH_TEST_FIXTURE=${name}" "$container" "clipcrate-publish-test:${name}" >/dev/null
  docker rm "$container" >/dev/null
  docker save "clipcrate-publish-test:${name}" | gzip > "${work}/${name}.tar.gz"
}
make_archive one "$SHA_A"
make_archive two "$SHA_A"
make_archive other "$SHA_B"

start_registry() {
  local name="$1" port="$2"
  docker rm -f "clipcrate-test-${name}" >/dev/null 2>&1 || true
  docker run -d --name "clipcrate-test-${name}" -p "127.0.0.1:${port}:5000" registry:2 >/dev/null
  for _ in $(seq 1 30); do
    if curl -fsS "http://localhost:${port}/v2/" >/dev/null 2>&1; then
      return
    fi
    sleep 1
  done
  echo "registry ${name} did not start" >&2
  exit 1
}
reset_registries() {
  start_registry staging 5057
  start_registry production 5058
}

# publish <archive> <target-sha> <staging: yes|no> <production: yes|no>
publish() {
  local staging_image="" production_image=""
  if [[ "$3" == "yes" ]]; then staging_image="$STAGING"; fi
  if [[ "$4" == "yes" ]]; then production_image="$PRODUCTION"; fi
  IMAGE_ARCHIVE="${work}/$1.tar.gz" SHORT_SHA="$SHORT" TARGET_SHA="$2" \
    STAGING_IMAGE="$staging_image" STAGING_AUTHFILE="${work}/auth.json" \
    PRODUCTION_IMAGE="$production_image" PRODUCTION_AUTHFILE="${work}/auth.json" \
    bash "$script" >"${work}/output" 2>&1
}

# Prints the digest behind the tag, or "absent".
tag_digest() {
  skopeo inspect --authfile "${work}/auth.json" --format '{{.Digest}}' "docker://$1:${SHORT}" 2>/dev/null || echo absent
}

failures=0
check() {
  local description="$1" actual="$2" expected="$3"
  if [[ "$actual" == "$expected" ]]; then
    echo "  ok: ${description}"
  else
    echo "  FAILED: ${description}: got '${actual}', expected '${expected}'"
    sed 's/^/    | /' "${work}/output"
    failures=$((failures + 1))
  fi
}
must_pass() {
  if "$@"; then check "run succeeds" ok ok; else check "run succeeds" failed ok; fi
}
must_stop() {
  if "$@"; then check "run stops" passed stopped; else check "run stops" stopped stopped; fi
}

echo "1. First publish puts one image in both registries"
reset_registries
must_pass publish one "$SHA_A" yes yes
first="$(tag_digest "$STAGING")"
check "staging has a digest" "$([[ "$first" == sha256:* ]] && echo yes)" yes
check "production matches staging" "$(tag_digest "$PRODUCTION")" "$first"

echo "2. A rerun with a different build of the same commit changes nothing"
must_pass publish two "$SHA_A" yes yes
check "staging unchanged" "$(tag_digest "$STAGING")" "$first"
check "production unchanged" "$(tag_digest "$PRODUCTION")" "$first"

echo "3. Production missing: it is filled from staging, not from the new build"
start_registry production 5058
must_pass publish two "$SHA_A" yes yes
check "production matches staging" "$(tag_digest "$PRODUCTION")" "$first"

echo "4. Staging missing: it is filled from production"
start_registry staging 5057
must_pass publish two "$SHA_A" yes yes
check "staging matches production" "$(tag_digest "$STAGING")" "$first"

echo "5. Only production configured, then staging added later"
reset_registries
must_pass publish one "$SHA_A" no yes
only="$(tag_digest "$PRODUCTION")"
check "staging untouched" "$(tag_digest "$STAGING")" absent
must_pass publish two "$SHA_A" yes yes
check "staging matches production" "$(tag_digest "$STAGING")" "$only"
check "production unchanged" "$(tag_digest "$PRODUCTION")" "$only"

echo "6. Registries already disagree: stop without writing"
reset_registries
must_pass publish one "$SHA_A" yes no
must_pass publish two "$SHA_A" no yes
staging_before="$(tag_digest "$STAGING")"
production_before="$(tag_digest "$PRODUCTION")"
check "fixtures differ" "$([[ "$staging_before" != "$production_before" ]] && echo yes)" yes
must_stop publish one "$SHA_A" yes yes
check "staging unchanged" "$(tag_digest "$STAGING")" "$staging_before"
check "production unchanged" "$(tag_digest "$PRODUCTION")" "$production_before"

echo "7. Tag holds another commit with the same short SHA: stop without writing"
reset_registries
must_pass publish other "$SHA_B" no yes
production_before="$(tag_digest "$PRODUCTION")"
must_stop publish one "$SHA_A" yes yes
check "staging untouched" "$(tag_digest "$STAGING")" absent
check "production unchanged" "$(tag_digest "$PRODUCTION")" "$production_before"

echo "8. A registry that cannot be reached is not treated as empty"
reset_registries
docker rm -f clipcrate-test-production >/dev/null
must_stop publish one "$SHA_A" yes yes
check "staging untouched" "$(tag_digest "$STAGING")" absent

echo "9. A build labelled with the wrong commit is not published"
reset_registries
must_stop publish other "$SHA_A" yes yes
check "staging untouched" "$(tag_digest "$STAGING")" absent
check "production untouched" "$(tag_digest "$PRODUCTION")" absent

if (( failures > 0 )); then
  echo "${failures} check(s) failed"
  exit 1
fi
echo "All publish checks passed."
