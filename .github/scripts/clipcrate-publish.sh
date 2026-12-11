#!/usr/bin/env bash
# Publishes the clipcrate image to one Artifact Registry repository at a time,
# for .github/workflows/clipcrate-image.yml.
#
# A short-SHA tag is written once and never replaced, and staging and
# production are meant to hold the same image for a commit. The workflow runs
# this in three stages so that holds across reruns and half-finished runs:
#
#   lookup <registry-image>   Is the tag already there? Present, absent, or an
#                             error. A lookup that fails for any other reason
#                             stops the run rather than risk an overwrite.
#   choose                    Pick the one image every missing registry gets:
#                             an image that is already published if there is
#                             one, otherwise the image this run built.
#   push <registry-image>     Push the chosen image and record its digest.
#
# Every image is checked against the commit it claims to be, using the
# org.opencontainers.image.revision label the build sets.
set -euo pipefail

: "${IMAGE:?}" "${SHORT_SHA:?}" "${TARGET_SHA:?}" "${GITHUB_OUTPUT:?}"

REVISION_LABEL=org.opencontainers.image.revision

fail() {
  echo "::error::$*"
  exit 1
}

# Prints the digest the given registry knows a local image by.
registry_digest() {
  local image="$1" registry_image="$2" digest
  digest="$(docker image inspect "$image" --format '{{range .RepoDigests}}{{println .}}{{end}}' \
    | grep -F "${registry_image}@" | head -n 1 | cut -d@ -f2 || true)"
  if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    fail "Could not read the registry digest of ${image} in ${registry_image}"
  fi
  echo "$digest"
}

require_revision() {
  local image="$1" revision
  revision="$(docker image inspect "$image" --format "{{index .Config.Labels \"${REVISION_LABEL}\"}}")"
  if [[ "$revision" != "$TARGET_SHA" ]]; then
    fail "${image} was built from '${revision:-an unknown commit}', not ${TARGET_SHA}. Refusing to publish or reuse it."
  fi
}

lookup() {
  local registry_image="$1"
  local ref="${registry_image}:${SHORT_SHA}" error

  if error="$(docker pull --quiet "$ref" 2>&1 >/dev/null)"; then
    require_revision "$ref"
    {
      echo "state=present"
      echo "ref=${ref}"
      echo "digest=$(registry_digest "$ref" "$registry_image")"
    } >> "$GITHUB_OUTPUT"
    echo "::notice::${ref} is already published and will be left unchanged."
  elif grep -qiE 'denied|unauthorized|forbidden' <<<"$error"; then
    fail "Not allowed to read ${ref}: ${error}"
  elif grep -qiE 'manifest unknown|name unknown|not found' <<<"$error"; then
    {
      echo "state=absent"
      echo "ref=${ref}"
    } >> "$GITHUB_OUTPUT"
    echo "${ref} is not published yet."
  else
    fail "Could not tell whether ${ref} is published: ${error}"
  fi
}

choose() {
  local source="${IMAGE}:local"
  require_revision "$source"

  if [[ "${STAGING_STATE:-}" == "present" && "${PRODUCTION_STATE:-}" == "present" \
    && "$STAGING_DIGEST" != "$PRODUCTION_DIGEST" ]]; then
    fail "Staging and production already hold different images for ${SHORT_SHA}: ${STAGING_DIGEST} and ${PRODUCTION_DIGEST}"
  fi

  if [[ "${STAGING_STATE:-}" == "present" ]]; then
    source="$STAGING_REF"
  elif [[ "${PRODUCTION_STATE:-}" == "present" ]]; then
    source="$PRODUCTION_REF"
  fi

  echo "source=${source}" >> "$GITHUB_OUTPUT"
  echo "Image to publish where missing: ${source}"
}

push() {
  local registry_image="$1"
  local ref="${registry_image}:${SHORT_SHA}"
  : "${SOURCE_IMAGE:?}"

  require_revision "$SOURCE_IMAGE"
  docker tag "$SOURCE_IMAGE" "$ref"
  docker push "$ref"
  {
    echo "ref=${ref}"
    echo "digest=$(registry_digest "$ref" "$registry_image")"
  } >> "$GITHUB_OUTPUT"
}

command="${1:?usage: clipcrate-publish.sh lookup|choose|push [registry-image]}"
shift
case "$command" in
  lookup) lookup "${1:?registry image required}" ;;
  choose) choose ;;
  push) push "${1:?registry image required}" ;;
  *) fail "Unknown command: ${command}" ;;
esac
