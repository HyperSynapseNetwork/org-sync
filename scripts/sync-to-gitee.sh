#!/usr/bin/env bash
# Mirror public GitHub repositories to a Gitee organization.
# Requires: git, curl, jq, gh (optional but recommended), and a Gitee personal access token.
set -euo pipefail

GH_ORG="${GH_ORG:-HyperSynapseNetwork}"
GITEE_ORG="${GITEE_ORG:-HyperSynapse-Network}"
GITEE_USER="${GITEE_USER:-firefly_hsn}"
GITEE_TOKEN="${GITEE_TOKEN:-}"
GITEE_API="${GITEE_API:-https://gitee.com/api/v5}"
# Extra repositories outside the GitHub org, as owner/repo (comma-separated).
EXTRA_REPOS="${EXTRA_REPOS-FireflyF09/HSNPhira-v2-PMP-plugin}"

if [[ -z "${GITEE_TOKEN}" ]]; then
  echo "::notice::GITEE_TOKEN is empty; skipping Gitee mirror."
  exit 0
fi

TMPDIR_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

auth=(-H "Authorization: Bearer ${GITEE_TOKEN}")
json=(-H "Content-Type: application/json")

log() { printf '[gitee-sync] %s\n' "$*" >&2; }

# Print public, non-empty GitHub org repos as owner/repo. Prefer gh, fall back to curl.
list_github_repos() {
  if command -v gh >/dev/null 2>&1 && gh api "orgs/${GH_ORG}/repos?per_page=100&type=public" --paginate \
      --jq '.[] | select((.size // 0) > 0) | .name' 2>/dev/null; then
    return 0
  fi
  curl -fsSL "https://api.github.com/orgs/${GH_ORG}/repos?per_page=100&type=public" \
    | jq -r '.[] | select((.size // 0) > 0) | .name'
}

# Gitee API requests from GitHub runners intermittently fail with resets or
# timeouts; retry transient errors before giving up.
gitee_get_to_file() {
  local url="$1" out="$2" attempt
  for attempt in 1 2 3 4; do
    if curl -fsS --connect-timeout 10 -m 30 "${auth[@]}" "${url}" > "${out}" 2>/dev/null; then
      return 0
    fi
    sleep $((attempt * 2))
  done
  return 1
}

# Print existing Gitee org repos: JSON lines {name,path}.
list_gitee_repos() {
  local page=1 count pagejson
  while :; do
    pagejson="${TMPDIR_ROOT}/gitee-page-${page}.json"
    gitee_get_to_file "${GITEE_API}/orgs/${GITEE_ORG}/repos?per_page=100&page=${page}" "${pagejson}" || {
      log "ERROR: cannot list Gitee org repositories (page ${page})"
      return 1
    }
    jq -c '.[] | {name: .name, path: .path}' "${pagejson}"
    count=$(jq 'length' "${pagejson}")
    [[ "${count}" -lt 100 ]] && break
    page=$((page + 1))
  done
}

# Ensure a Gitee repo exists and print its path. $1 = short repo name, $2 = owner/repo for description.
ensure_gitee_repo() {
  local repo="$1" full="$2" key
  key="$(printf '%s' "${repo}" | tr '[:upper:]' '[:lower:]')"

  local existing
  existing="$(jq -r --arg key "${key}" 'select((.path | ascii_downcase) == $key or (.name | ascii_downcase) == $key) | .path' "${TMPDIR_ROOT}/gitee-repos.jsonl" | head -n1)"
  if [[ -n "${existing}" ]]; then
    printf '%s' "${existing}"
    return 0
  fi

  log "create Gitee repo ${GITEE_ORG}/${repo} (from ${full})"
  local payload body code
  payload="$(jq -n --arg name "${repo}" --arg path "${repo}" \
    --arg desc "Mirror of github.com/${full}" \
    '{name:$name,path:$path,private:false,description:$desc}')"
  body="${TMPDIR_ROOT}/create-${repo}.json"
  local attempt
  for attempt in 1 2 3; do
    code="$(curl -sS --connect-timeout 10 -m 30 -o "${body}" -w '%{http_code}' -X POST "${auth[@]}" "${json[@]}" -d "${payload}" \
      "${GITEE_API}/orgs/${GITEE_ORG}/repos" 2>/dev/null || true)"
    [[ "${code}" == "200" || "${code}" == "201" ]] && break
    [[ -n "${code}" && "${code}" != "000" ]] && break
    sleep $((attempt * 2))
  done
  if [[ "${code}" == "200" || "${code}" == "201" ]]; then
    jq -r '.path // .name' "${body}"
    return 0
  fi

  # Gitee may report an existing repo under a different case/path.
  for attempt in 1 2 3; do
    code="$(curl -sS --connect-timeout 10 -m 30 -o "${body}" -w '%{http_code}' "${auth[@]}" "${GITEE_API}/repos/${GITEE_ORG}/${repo}" 2>/dev/null || true)"
    [[ "${code}" == "200" ]] && break
    sleep $((attempt * 2))
  done
  if [[ "${code}" == "200" ]]; then
    jq -r '.path // .name' "${body}"
    return 0
  fi

  log "ERROR: cannot create ${repo}: HTTP ${code:-000} $(head -c 300 "${body}" 2>/dev/null)"
  return 1
}

# Remove Gitee protected-branch settings for existing repos so mirror push can update them.
unprotect_gitee_branches() {
  local target="$1" page=1 pagejson count name protected
  while :; do
    pagejson="${TMPDIR_ROOT}/branches-${target//\//_}-${page}.json"
    if ! curl -fsS -m 30 "${auth[@]}" \
        "${GITEE_API}/repos/${GITEE_ORG}/${target}/branches?per_page=100&page=${page}" > "${pagejson}"; then
      return 0
    fi
    count=$(jq 'length' "${pagejson}")
    while IFS=$'\t' read -r name protected; do
      [[ -n "${name}" ]] || continue
      if [[ "${protected}" == "true" ]]; then
        log "unprotect ${GITEE_ORG}/${target}:${name}"
        curl -sS -m 30 -o /dev/null -X DELETE "${auth[@]}" \
          "${GITEE_API}/repos/${GITEE_ORG}/${target}/branches/${name}/protection" || true
      fi
    done < <(jq -r '.[] | [.name, (.protected // false)] | @tsv' "${pagejson}")
    [[ "${count}" -lt 100 ]] && break
    page=$((page + 1))
  done
}

clone_mirror() {
  local full="$1" dest="$2" attempt
  for attempt in 1 2 3; do
    if git clone --mirror "https://github.com/${full}.git" "${dest}"; then
      return 0
    fi
    log "clone ${full} failed (attempt ${attempt}); retrying"
    rm -rf "${dest}"
    sleep 5
  done
  return 1
}

mirror_one() {
  local full="$1" owner repo target_path mirror default_branch
  owner="${full%%/*}"
  repo="${full#*/}"
  if [[ -z "${owner}" || -z "${repo}" || "${owner}" == "${full}" ]]; then
    log "ERROR: invalid repository '${full}' (expected owner/repo)"
    return 1
  fi

  if ! target_path="$(ensure_gitee_repo "${repo}" "${full}")"; then
    return 1
  fi

  unprotect_gitee_branches "${target_path}"

  mirror="${TMPDIR_ROOT}/${owner}__${repo}.git"
  rm -rf "${mirror}"
  if ! clone_mirror "${full}" "${mirror}"; then
    log "ERROR: clone ${full} failed"
    return 1
  fi

  # GitHub's mirror clone includes refs/pull/*; Gitee rejects those hidden refs.
  # Remove them before mirror-pushing branches/tags.
  while IFS= read -r ref; do
    [[ -n "${ref}" ]] && git -C "${mirror}" update-ref -d "${ref}" || true
  done < <(git -C "${mirror}" for-each-ref --format='%(refname)' refs/pull refs/merge-requests 2>/dev/null || true)

  log "push ${full} -> ${GITEE_ORG}/${target_path}"
  local push_attempt push_ok=0
  for push_attempt in 1 2 3; do
    if git -C "${mirror}" push --mirror \
        "https://${GITEE_USER}:${GITEE_TOKEN}@gitee.com/${GITEE_ORG}/${target_path}.git"; then
      push_ok=1
      break
    fi
    log "push ${full} failed (attempt ${push_attempt}); retrying"
    sleep 5
  done
  if [[ "${push_ok}" -ne 1 ]]; then
    log "ERROR: push ${full} failed"
    return 1
  fi

  # Prefer the GitHub API's default branch; the mirror HEAD can be a stale branch.
  default_branch="$(gh api "repos/${full}" --jq '.default_branch' 2>/dev/null || true)"
  [[ -n "${default_branch}" ]] || default_branch="$(git -C "${mirror}" symbolic-ref --short HEAD 2>/dev/null || echo main)"
  curl -sS -o /dev/null -X PATCH "${auth[@]}" "${json[@]}" \
    -d "$(jq -n --arg n "${target_path}" --arg b "${default_branch}" '{name:$n,default_branch:$b}')" \
    "${GITEE_API}/repos/${GITEE_ORG}/${target_path}" || true
  return 0
}

# Build the work list: explicit REPOS, or all org repos plus EXTRA_REPOS.
REPOS_LIST=()
if [[ -n "${REPOS:-}" ]]; then
  while IFS= read -r item; do
    [[ -z "${item}" ]] && continue
    if [[ "${item}" == */* ]]; then
      REPOS_LIST+=("${item}")
    else
      REPOS_LIST+=("${GH_ORG}/${item}")
    fi
  done < <(printf '%s\n' "${REPOS}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '/^$/d')
else
  while IFS= read -r name; do
    [[ -n "${name}" ]] && REPOS_LIST+=("${GH_ORG}/${name}")
  done < <(list_github_repos)
fi

while IFS= read -r item; do
  [[ -z "${item}" ]] || REPOS_LIST+=("${item}")
done < <(printf '%s\n' "${EXTRA_REPOS}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '/^$/d')

# Deduplicate while preserving order.
declare -A seen=()
UNIQUE_REPOS=()
for item in "${REPOS_LIST[@]}"; do
  [[ -n "${seen[${item}]:-}" ]] && continue
  seen["${item}"]=1
  UNIQUE_REPOS+=("${item}")
done
REPOS_LIST=("${UNIQUE_REPOS[@]}")

if [[ "${#REPOS_LIST[@]}" -eq 0 ]]; then
  echo "::error::No repositories selected."
  exit 1
fi

log "selected ${#REPOS_LIST[@]} repositories: ${REPOS_LIST[*]}"
list_gitee_repos > "${TMPDIR_ROOT}/gitee-repos.jsonl"

fail=0
for repo in "${REPOS_LIST[@]}"; do
  if ! mirror_one "${repo}"; then
    fail=$((fail + 1))
  fi
done

if [[ "${fail}" -ne 0 ]]; then
  echo "::error::${fail} repository/repositories failed to mirror."
  exit 1
fi

log "all ${#REPOS_LIST[@]} repositories mirrored."
