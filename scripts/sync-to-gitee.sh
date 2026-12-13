#!/usr/bin/env bash
# Mirror public GitHub org repositories to a Gitee organization.
# Requires: git, curl, jq, gh (optional but recommended), and a Gitee personal access token.
set -euo pipefail

GH_ORG="${GH_ORG:-HyperSynapseNetwork}"
GITEE_ORG="${GITEE_ORG:-HyperSynapse-Network}"
GITEE_USER="${GITEE_USER:-firefly_hsn}"
GITEE_TOKEN="${GITEE_TOKEN:-}"
GITEE_API="${GITEE_API:-https://gitee.com/api/v5}"

if [[ -z "${GITEE_TOKEN}" ]]; then
  echo "::notice::GITEE_TOKEN is empty; skipping Gitee mirror."
  exit 0
fi

TMPDIR_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

auth=(-H "Authorization: Bearer ${GITEE_TOKEN}")
json=(-H "Content-Type: application/json")

log() { printf '[gitee-sync] %s\n' "$*" >&2; }

# Print public, non-empty GitHub org repos (one per line). Prefer gh, fall back to curl.
list_github_repos() {
  if command -v gh >/dev/null 2>&1 && gh api "orgs/${GH_ORG}/repos?per_page=100&type=public" --paginate \
      --jq '.[] | select((.size // 0) > 0) | .name' 2>/dev/null; then
    return 0
  fi
  curl -fsSL "https://api.github.com/orgs/${GH_ORG}/repos?per_page=100&type=public" \
    | jq -r '.[] | select((.size // 0) > 0) | .name'
}

# Print existing Gitee org repos: JSON lines {name,path}.
list_gitee_repos() {
  local page=1 count pagejson
  while :; do
    pagejson="${TMPDIR_ROOT}/gitee-page-${page}.json"
    curl -fsS "${auth[@]}" \
      "${GITEE_API}/orgs/${GITEE_ORG}/repos?per_page=100&page=${page}" > "${pagejson}"
    jq -c '.[] | {name: .name, path: .path}' "${pagejson}"
    count=$(jq 'length' "${pagejson}")
    [[ "${count}" -lt 100 ]] && break
    page=$((page + 1))
  done
}

# Ensure a Gitee repo exists and print its path. $1 = GitHub repo name.
ensure_gitee_repo() {
  local repo="$1" key
  key="$(printf '%s' "${repo}" | tr '[:upper:]' '[:lower:]')"

  local existing
  existing="$(jq -r --arg key "${key}" 'select((.path | ascii_downcase) == $key or (.name | ascii_downcase) == $key) | .path' "${TMPDIR_ROOT}/gitee-repos.jsonl" | head -n1)"
  if [[ -n "${existing}" ]]; then
    printf '%s' "${existing}"
    return 0
  fi

  log "create Gitee repo ${GITEE_ORG}/${repo}"
  local payload body code
  payload="$(jq -n --arg name "${repo}" --arg path "${repo}" \
    --arg desc "Mirror of github.com/${GH_ORG}/${repo}" \
    '{name:$name,path:$path,private:false,description:$desc}')"
  body="${TMPDIR_ROOT}/create-${repo}.json"
  code="$(curl -sS -o "${body}" -w '%{http_code}' -X POST "${auth[@]}" "${json[@]}" -d "${payload}" \
    "${GITEE_API}/orgs/${GITEE_ORG}/repos")"
  if [[ "${code}" == "200" || "${code}" == "201" ]]; then
    jq -r '.path // .name' "${body}"
    return 0
  fi

  # Gitee may report an existing repo under a different case/path.
  code="$(curl -sS -o "${body}" -w '%{http_code}' "${auth[@]}" "${GITEE_API}/repos/${GITEE_ORG}/${repo}")"
  if [[ "${code}" == "200" ]]; then
    jq -r '.path // .name' "${body}"
    return 0
  fi

  log "ERROR: cannot create ${repo}: HTTP ${code} $(head -c 300 "${body}")"
  return 1
}

clone_mirror() {
  local repo="$1" dest="$2" attempt
  for attempt in 1 2 3; do
    if git clone --mirror "https://github.com/${GH_ORG}/${repo}.git" "${dest}"; then
      return 0
    fi
    log "clone ${repo} failed (attempt ${attempt}); retrying"
    rm -rf "${dest}"
    sleep 5
  done
  return 1
}

mirror_one() {
  local repo="$1" target_path mirror default_branch
  if ! target_path="$(ensure_gitee_repo "${repo}")"; then
    return 1
  fi

  mirror="${TMPDIR_ROOT}/${repo}.git"
  rm -rf "${mirror}"
  if ! clone_mirror "${repo}" "${mirror}"; then
    log "ERROR: clone ${repo} failed"
    return 1
  fi

  log "push ${repo} -> ${GITEE_ORG}/${target_path}"
  if ! git -C "${mirror}" push --mirror \
      "https://${GITEE_USER}:${GITEE_TOKEN}@gitee.com/${GITEE_ORG}/${target_path}.git"; then
    log "ERROR: push ${repo} failed"
    return 1
  fi

  default_branch="$(git -C "${mirror}" symbolic-ref --short HEAD 2>/dev/null || echo main)"
  curl -sS -o /dev/null -X PATCH "${auth[@]}" "${json[@]}" \
    -d "$(jq -n --arg b "${default_branch}" '{default_branch:$b}')" \
    "${GITEE_API}/repos/${GITEE_ORG}/${target_path}" || true
  return 0
}

mapfile -t REPOS_LIST < <(
  if [[ -n "${REPOS:-}" ]]; then
    printf '%s\n' "${REPOS}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '/^$/d'
  else
    list_github_repos
  fi
)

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
