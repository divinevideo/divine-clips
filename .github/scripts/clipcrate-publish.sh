#!/usr/bin/env bash
# Publishes the tested clipcrate image to Artifact Registry under its
# 7-character commit SHA, for .github/workflows/clipcrate-image.yml.
#
# Two rules hold across reruns, manual runs, and half-finished runs:
#
#   1. A tag is written once and never replaced. Every configured registry is
#      looked up before anything is pushed. A lookup that fails for any reason
#      other than "not found" stops the run instead of risking an overwrite.
#   2. Staging and production hold the same image for a commit. The image is
#      uploaded from the build at most once. Every other registry is filled
#      by a registry-to-registry copy of that exact digest.
#
# Every image is checked against the commit it claims to be, using the
# org.opencontainers.image.revision label the build sets.
#
# Environment:
#   IMAGE_ARCHIVE         `docker save` archive of the tested image
#   SHORT_SHA             tag to publish
#   TARGET_SHA            full commit the image must have been built from
#   STAGING_IMAGE         registry path without a tag; empty to skip staging
#   STAGING_AUTHFILE      skopeo auth file for the staging registry
#   PRODUCTION_IMAGE      registry path without a tag; empty to skip production
#   PRODUCTION_AUTHFILE   skopeo auth file for the production registry
set -euo pipefail

: "${IMAGE_ARCHIVE:?}" "${SHORT_SHA:?}" "${TARGET_SHA:?}"

REVISION_LABEL=org.opencontainers.image.revision
DIGEST_PATTERN='^sha256:[0-9a-f]{64}$'

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "::error::$*" >&2
  exit 1
}

declare -A image authfile state digest action
environments=()

add_environment() {
  local name="$1" registry_image="$2" auth="$3"
  if [[ -z "$registry_image" ]]; then
    return
  fi
  if [[ ! -f "$auth" ]]; then
    fail "No registry login for ${name}"
  fi
  environments+=("$name")
  image[$name]="$registry_image"
  authfile[$name]="$auth"
}

# Sets state[name] to present or absent, and digest[name] when present.
# Called directly, never in a command substitution, so a failure stops the run.
look_up() {
  local name="$1" ref result revision
  ref="${image[$name]}:${SHORT_SHA}"

  if result="$(skopeo inspect --authfile "${authfile[$name]}" \
    --format "{{.Digest}} {{index .Labels \"${REVISION_LABEL}\"}}" \
    "docker://${ref}" 2>"${work}/error")"; then
    digest[$name]="${result%% *}"
    revision="${result#* }"
    if [[ ! "${digest[$name]}" =~ $DIGEST_PATTERN ]]; then
      fail "Could not read the digest of ${ref}"
    fi
    if [[ "$revision" != "$TARGET_SHA" ]]; then
      fail "${ref} holds an image built from '${revision:-an unknown commit}', not ${TARGET_SHA}. Refusing to reuse or replace it."
    fi
    state[$name]=present
  elif grep -qiE 'denied|unauthorized|forbidden' "${work}/error"; then
    fail "Not allowed to read ${ref}: $(<"${work}/error")"
  elif grep -qiE 'manifest unknown|name unknown|not found' "${work}/error"; then
    state[$name]=absent
  else
    fail "Could not tell whether ${ref} is published: $(<"${work}/error")"
  fi
}

# After a write, the registry must report exactly the digest that was sent.
confirm() {
  local name="$1" expected="$2"
  look_up "$name"
  if [[ "${state[$name]}" != "present" || "${digest[$name]}" != "$expected" ]]; then
    fail "${image[$name]}:${SHORT_SHA} is ${digest[$name]:-missing} after publishing, expected ${expected}"
  fi
}

add_environment staging "${STAGING_IMAGE:-}" "${STAGING_AUTHFILE:-}"
add_environment production "${PRODUCTION_IMAGE:-}" "${PRODUCTION_AUTHFILE:-}"

if (( ${#environments[@]} == 0 )); then
  echo "No registry is configured. Nothing to publish."
else
  archive_revision="$(skopeo inspect --format "{{index .Labels \"${REVISION_LABEL}\"}}" "docker-archive:${IMAGE_ARCHIVE}")"
  if [[ "$archive_revision" != "$TARGET_SHA" ]]; then
    fail "The built image is labelled '${archive_revision:-with no commit}', not ${TARGET_SHA}. Refusing to publish it."
  fi

  # Look everything up before writing anything.
  source=""
  for name in "${environments[@]}"; do
    look_up "$name"
    if [[ "${state[$name]}" == "present" ]]; then
      action[$name]="already published, left unchanged"
      if [[ -z "$source" ]]; then
        source="$name"
      elif [[ "${digest[$name]}" != "${digest[$source]}" ]]; then
        fail "${source} and ${name} already hold different images for ${SHORT_SHA}: ${digest[$source]} and ${digest[$name]}"
      fi
    fi
  done

  # Nothing published anywhere yet: upload the tested image once.
  if [[ -z "$source" ]]; then
    source="${environments[0]}"
    skopeo copy --dest-authfile "${authfile[$source]}" --digestfile "${work}/digest" \
      "docker-archive:${IMAGE_ARCHIVE}" "docker://${image[$source]}:${SHORT_SHA}"
    confirm "$source" "$(<"${work}/digest")"
    action[$source]="published"
  fi

  # Fill every other registry with that exact image.
  for name in "${environments[@]}"; do
    if [[ "${state[$name]}" == "absent" ]]; then
      skopeo copy --preserve-digests \
        --src-authfile "${authfile[$source]}" --dest-authfile "${authfile[$name]}" \
        "docker://${image[$source]}@${digest[$source]}" "docker://${image[$name]}:${SHORT_SHA}"
      confirm "$name" "${digest[$source]}"
      action[$name]="published"
    fi
  done
fi

{
  printf -- '### clipcrate image for %s\n\n' "$TARGET_SHA"
  for name in staging production; do
    if [[ -n "${image[$name]:-}" ]]; then
      # shellcheck disable=SC2016
      printf -- '- **%s:** `%s:%s`, digest `%s` (%s)\n' \
        "$name" "${image[$name]}" "$SHORT_SHA" "${digest[$name]}" "${action[$name]}"
    else
      printf -- '- **%s:** not pushed, repository variables are not set\n' "$name"
    fi
  done
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
