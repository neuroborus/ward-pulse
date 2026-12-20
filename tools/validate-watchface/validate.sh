#!/usr/bin/env bash
set -euo pipefail

readonly VALIDATOR_VERSION="1.7.1"
readonly VALIDATOR_URL="https://github.com/google/watchface/releases/download/release/wff-validator.jar"
readonly VALIDATOR_SHA256="f5b3d8f762eda9b16afad9154893af0db97671938a7245c72aa18db754edbf00"

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
cache_root="${XDG_CACHE_HOME:-${HOME}/.cache}"
validator_dir="${cache_root}/wardpulse/wff-validator/${VALIDATOR_VERSION}"
validator_jar="${validator_dir}/wff-validator.jar"

validator_is_valid() {
  [[ -f "${validator_jar}" ]] &&
    printf '%s  %s\n' "${VALIDATOR_SHA256}" "${validator_jar}" |
      sha256sum --check --status
}

if ! validator_is_valid; then
  mkdir -p "${validator_dir}"
  temporary_jar="$(mktemp "${validator_jar}.tmp.XXXXXX")"
  trap 'rm -f -- "${temporary_jar}"' EXIT

  curl -fsSL "${VALIDATOR_URL}" -o "${temporary_jar}"
  printf '%s  %s\n' "${VALIDATOR_SHA256}" "${temporary_jar}" | sha256sum --check
  mv -- "${temporary_jar}" "${validator_jar}"
  trap - EXIT
fi

java -jar "${validator_jar}" \
  2 \
  --stop-on-fail \
  "${repo_root}/apps/watchface_wff/src/main/res/raw/watchface.xml"
