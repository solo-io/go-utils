#!/usr/bin/env bash
# renovate-changelog.sh — writes the changelog file for a Renovate bump PR.
#
# Renovate runs `make renovate-post-upgrade` after it bumps a dependency
# (renovate.json5; solo-io/solo-tools docs/renovate.md) and commits what this
# writes. Keep it fast: Renovate stops the target at 10 minutes.
#
# Input: the file named by RENOVATE_POST_UPGRADE_COMMAND_DATA_FILE, which Renovate
# fills from `dataFileTemplate` in renovate.json5:
#   {"branch": "renovate/go-dependencies",
#    "bumps": [{"name": "golang.org/x/net", "to": "v0.64.0"}, ...]}
#
# Output: changelog/<version>/renovate-<branch>.yaml with one DEPENDENCY_BUMP
# entry per dependency, the format changelog-bot validates.
#
# Needs bash, git, jq and sort -V.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

data="${RENOVATE_POST_UPGRADE_COMMAND_DATA_FILE:-}"
if [[ -z "${data}" || ! -s "${data}" ]]; then
  echo "renovate-changelog: RENOVATE_POST_UPGRADE_COMMAND_DATA_FILE is unset or empty; this only runs from Renovate" >&2
  exit 1
fi
branch="$(jq -er '.branch' "${data}")"
bumps="$(jq -c '[.bumps[] | select(.name != "" and .to != "")] | unique_by(.name)' "${data}")"
if [[ "$(jq 'length' <<<"${bumps}")" -eq 0 ]]; then
  echo "renovate-changelog: no bumps in ${data}" >&2
  exit 1
fi

# --- which version folder ----------------------------------------------------
# changelog-bot allows exactly one folder newer than the latest release, and it
# must be the next version. Start from the highest folder on this branch and step
# past every version already tagged.
latest="$(find changelog -maxdepth 1 -type d -name 'v*' | sed 's#^changelog/##' | sort -V | tail -1)"
if [[ ! "${latest}" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  echo "renovate-changelog: highest changelog folder is '${latest}', expected vX.Y.Z" >&2
  exit 1
fi
major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}"

# A network or auth failure must stop the run, so a wrong folder is never committed.
remote="${RENOVATE_CHANGELOG_REMOTE:-origin}"
tags="$(git ls-remote --tags --refs "${remote}" 'refs/tags/v*' | sed 's#.*refs/tags/##')" || tags=""
if [[ -z "${tags}" ]]; then
  echo "renovate-changelog: could not list tags on '${remote}'" >&2
  exit 1
fi
while grep -qxF "v${major}.${minor}.${patch}" <<<"${tags}"; do
  patch=$((patch + 1))
done
version="v${major}.${minor}.${patch}"

# --- which file ----------------------------------------------------------------
# One file per PR. Renovate reuses a group's branch name, so a file from an
# earlier, merged PR may already be in this folder: never overwrite a file that
# is on the base branch.
slug="$(sed -E 's#^renovate/##; s#[^A-Za-z0-9]+#-#g; s#^-+|-+$##g' <<<"${branch}")"
file="changelog/${version}/renovate-${slug}.yaml"
n=2
while git cat-file -e "HEAD:${file}" 2>/dev/null; do
  file="changelog/${version}/renovate-${slug}-${n}.yaml"
  n=$((n + 1))
done

# --- owner and repo --------------------------------------------------------------
# changelog-bot requires both and only prints them as "owner/repo", so a sensible
# split is enough.
owner_repo() {
  local name="$1"
  name="$(sed -E 's#/v[0-9]+$##' <<<"${name}")"
  case "${name}" in
    go) echo "golang go" ;; # the go.mod toolchain line
    github.com/*/*) name="${name#github.com/}"; local rest="${name#*/}"; echo "${name%%/*} ${rest%%/*}" ;;
    golang.org/x/*) echo "golang x/${name#golang.org/x/}" ;;
    */*) echo "${name%%/*} ${name#*/}" ;;
    *) echo "${name} ${name}" ;;
  esac
}

# Renovate handles all its branches in one checkout. Drop files left by an earlier
# branch: changelog-bot rejects a PR that adds more than one.
git clean -fdq -- changelog

mkdir -p "changelog/${version}"
{
  echo "changelog:"
  while IFS=$'\t' read -r name to; do
    if [[ "${name}" == go ]]; then
      to="v${to#v}" # as in earlier Go bump entries
    else
      # go.mod is already tidied: another module may have pulled this one higher.
      actual="$(awk -v m="${name}" '$1 == m && $2 ~ /^v/ { print $2; exit }' go.mod)"
      to="${actual:-${to}}"
    fi
    read -r owner repo <<<"$(owner_repo "${name}")"
    # JSON strings are valid YAML, so jq does the quoting.
    echo "  - type: DEPENDENCY_BUMP"
    echo "    dependencyOwner: $(jq -Rn --arg v "${owner}" '$v')"
    echo "    dependencyRepo: $(jq -Rn --arg v "${repo}" '$v')"
    echo "    dependencyTag: $(jq -Rn --arg v "${to}" '$v')"
    echo "    description: $(jq -Rn --arg v "Bump ${name} to ${to}" '$v')"
  done < <(jq -r '.[] | [.name, .to] | @tsv' <<<"${bumps}")
} > "${file}"

echo "renovate-changelog: wrote ${file} ($(jq 'length' <<<"${bumps}") bumps)"
