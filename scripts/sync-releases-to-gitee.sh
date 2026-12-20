#!/usr/bin/env bash
# Sync GitHub Releases and repository metadata to a Gitee organization.
# Requires: curl, jq, gh (recommended), and a Gitee personal access token
# (unless RELEASE_SYNC_DRY_RUN=true, where only public GETs are used).
set -euo pipefail

GH_ORG="${GH_ORG:-HyperSynapseNetwork}"
GITEE_ORG="${GITEE_ORG:-HyperSynapse-Network}"
GITEE_TOKEN="${GITEE_TOKEN:-}"
GITEE_API="${GITEE_API:-https://gitee.com/api/v5}"
EXTRA_REPOS="${EXTRA_REPOS-FireflyF09/HSNPhira-v2-PMP-plugin}"
RELEASE_SYNC_DRY_RUN="${RELEASE_SYNC_DRY_RUN:-false}"
# Number of most-recent releases whose assets are mirrored; use "all" for every release.
RELEASE_ASSET_RELEASES="${RELEASE_ASSET_RELEASES:-3}"

case "${RELEASE_SYNC_DRY_RUN}" in
  true|1|yes|on) DRY_RUN=1 ;;
  *) DRY_RUN=0 ;;
esac

if [[ -z "${GITEE_TOKEN}" && "${DRY_RUN}" -eq 0 ]]; then
  echo "::notice::GITEE_TOKEN is empty; skipping Gitee release sync."
  exit 0
fi

TMPDIR_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_ROOT}"' EXIT

auth=()
if [[ -n "${GITEE_TOKEN}" ]]; then
  auth=(-H "Authorization: Bearer ${GITEE_TOKEN}")
fi
json=(-H "Content-Type: application/json")
GH_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

log() { printf '[gitee-release-sync] %s\n' "$*" >&2; }
warn() { printf '::warning::%s\n' "$*" >&2; }

github_get() {
  local path="$1"
  if command -v gh >/dev/null 2>&1 && gh api "${path}" 2>/dev/null; then
    return 0
  fi
  curl -fsSL ${GH_TOKEN:+-H "Authorization: Bearer ${GH_TOKEN}"} \
    "https://api.github.com/${path}"
}

list_github_repos() {
  if command -v gh >/dev/null 2>&1 && gh api "orgs/${GH_ORG}/repos?per_page=100&type=public" --paginate \
      --jq '.[] | select((.size // 0) > 0) | .name' 2>/dev/null; then
    return 0
  fi
  curl -fsSL "https://api.github.com/orgs/${GH_ORG}/repos?per_page=100&type=public" \
    | jq -r '.[] | select((.size // 0) > 0) | .name'
}

# Print selected owner/repo list (same selection rules as sync-to-gitee.sh).
selected_repos() {
  local item
  if [[ -n "${REPOS:-}" ]]; then
    while IFS= read -r item; do
      [[ -z "${item}" ]] && continue
      if [[ "${item}" == */* ]]; then
        printf '%s\n' "${item}"
      else
        printf '%s\n' "${GH_ORG}/${item}"
      fi
    done < <(printf '%s\n' "${REPOS}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '/^$/d')
  else
    while IFS= read -r item; do
      [[ -n "${item}" ]] && printf '%s\n' "${GH_ORG}/${item}"
    done < <(list_github_repos)
  fi
  while IFS= read -r item; do
    [[ -n "${item}" ]] && printf '%s\n' "${item}"
  done < <(printf '%s\n' "${EXTRA_REPOS}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '/^$/d')
}

list_gitee_releases() {
  local target_path="$1" page=1 pagejson count
  while :; do
    pagejson="${TMPDIR_ROOT}/gitee-releases-${target_path//\//_}-${page}.json"
    curl -fsS -m 30 "${auth[@]}" \
      "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases?per_page=100&page=${page}" > "${pagejson}"
    jq -c '.[]' "${pagejson}"
    count=$(jq 'length' "${pagejson}")
    [[ "${count}" -lt 100 ]] && break
    page=$((page + 1))
  done
}

sync_metadata() {
  local full="$1" target_path="$2" meta desc homepage current cur_desc cur_home payload
  meta="$(github_get "repos/${full}" 2>/dev/null || true)"
  [[ -n "${meta}" ]] || { warn "cannot read GitHub metadata for ${full}"; return 0; }
  desc="$(jq -r '.description // ""' <<<"${meta}")"
  homepage="$(jq -r '.homepage // ""' <<<"${meta}")"

  current="$(curl -fsS -m 30 "${auth[@]}" "${GITEE_API}/repos/${GITEE_ORG}/${target_path}" 2>/dev/null || true)"
  cur_desc="$(jq -r '.description // ""' <<<"${current}" 2>/dev/null || true)"
  cur_home="$(jq -r '.homepage // ""' <<<"${current}" 2>/dev/null || true)"

  payload="$(jq -n --arg desc "${desc}" --arg homepage "${homepage}" \
    '(if ($desc | length) > 0 then {description:$desc} else {} end) + (if ($homepage | length) > 0 then {homepage:$homepage} else {} end)')"
  if [[ "${payload}" == "{}" ]]; then
    return 0
  fi
  if [[ ( -z "${desc}" || "${desc}" == "${cur_desc}" ) && ( -z "${homepage}" || "${homepage}" == "${cur_home}" ) ]]; then
    return 0
  fi
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "dry-run: would update ${GITEE_ORG}/${target_path} metadata: $(jq -c . <<<"${payload}")"
    return 0
  fi
  log "update ${GITEE_ORG}/${target_path} metadata"
  if ! curl -fsS -m 30 -X PATCH "${auth[@]}" "${json[@]}" -d "${payload}" \
      "${GITEE_API}/repos/${GITEE_ORG}/${target_path}" > /dev/null; then
    warn "failed to update metadata for ${GITEE_ORG}/${target_path}"
  fi
}

sync_releases() {
  local full="$1" target_path="$2"
  local gh_releases gitee_releases release tag name body prerelease target_commitish
  local gid existing_name existing_body asset_name asset_url asset_count recent_count
  local release_index=0 asset_failures=0

  gh_releases="$(github_get "repos/${full}/releases?per_page=100" 2>/dev/null || true)"
  if [[ -z "${gh_releases}" || "$(jq 'length' <<<"${gh_releases}" 2>/dev/null || echo 0)" -eq 0 ]]; then
    return 0
  fi
  gitee_releases="$(list_gitee_releases "${target_path}" 2>/dev/null || true)"

  while IFS= read -r release; do
    [[ -n "${release}" ]] || continue
    tag="$(jq -r '.tag_name // empty' <<<"${release}")"
    [[ -n "${tag}" ]] || continue
    name="$(jq -r '.name // .tag_name // ""' <<<"${release}")"
    body="$(jq -r '.body // ""' <<<"${release}")"
    prerelease="$(jq -r '.prerelease // false' <<<"${release}")"
    target_commitish="$(jq -r '.target_commitish // ""' <<<"${release}")"

    existing="$(jq -c --arg tag "${tag}" 'select(.tag_name == $tag)' <<<"${gitee_releases}" 2>/dev/null | head -n1 || true)"
    if [[ -z "${existing}" ]]; then
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "dry-run: would create Gitee release ${GITEE_ORG}/${target_path} tag=${tag} name=${name}"
        gid=""
      else
        local payload code
        payload="$(jq -n --arg tag "${tag}" --arg name "${name}" --arg body "${body}" \
          --arg target "${target_commitish}" --argjson pre "${prerelease}" \
          '{tag_name:$tag, name:$name, body:$body, prerelease:$pre, target_commitish:$target}')"
        code="$(curl -sS -m 60 -o "${TMPDIR_ROOT}/release-create.json" -w '%{http_code}' \
          -X POST "${auth[@]}" "${json[@]}" -d "${payload}" \
          "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases")"
        if [[ "${code}" != "200" && "${code}" != "201" ]]; then
          warn "failed to create Gitee release ${GITEE_ORG}/${target_path} ${tag}: HTTP ${code}"
          release_index=$((release_index + 1))
          continue
        fi
        gid="$(jq -r '.id // empty' "${TMPDIR_ROOT}/release-create.json")"
        log "created Gitee release ${GITEE_ORG}/${target_path} ${tag}"
      fi
    else
      gid="$(jq -r '.id // empty' <<<"${existing}")"
      existing_name="$(jq -r '.name // ""' <<<"${existing}")"
      existing_body="$(jq -r '.body // ""' <<<"${existing}")"
      if [[ "${existing_name}" != "${name}" || "${existing_body}" != "${body}" ]]; then
        if [[ "${DRY_RUN}" -eq 1 ]]; then
          log "dry-run: would update Gitee release ${GITEE_ORG}/${target_path} tag=${tag} (id=${gid})"
        elif [[ -n "${gid}" ]]; then
          local payload
          payload="$(jq -n --arg name "${name}" --arg body "${body}" --argjson pre "${prerelease}" \
            '{name:$name, body:$body, prerelease:$pre}')"
          if ! curl -fsS -m 60 -X PATCH "${auth[@]}" "${json[@]}" -d "${payload}" \
              "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases/${gid}" > /dev/null; then
            warn "failed to update Gitee release ${GITEE_ORG}/${target_path} ${tag}"
          fi
        fi
      fi
    fi

    # Asset mirroring: only the newest RELEASE_ASSET_RELEASES releases (or all).
    local mirror_assets=0
    if [[ "${RELEASE_ASSET_RELEASES}" == "all" || "${release_index}" -lt "${RELEASE_ASSET_RELEASES}" ]]; then
      mirror_assets=1
    fi
    if [[ "${mirror_assets}" -eq 1 ]]; then
      asset_count="$(jq '(.assets // []) | length' <<<"${release}")"
      if [[ "${asset_count}" -gt 0 && -n "${gid:-}" || "${DRY_RUN}" -eq 1 ]]; then
        while IFS=$'\t' read -r asset_name asset_url; do
          [[ -n "${asset_name}" ]] || continue
          if [[ -n "${existing:-}" ]] && jq -e --arg n "${asset_name}" \
              '(.assets // []) | map(.name) | index($n) != null' <<<"${existing}" >/dev/null 2>&1; then
            continue
          fi
          if [[ "${DRY_RUN}" -eq 1 ]]; then
            log "dry-run: would upload asset ${target_path} tag=${tag} asset=${asset_name}"
            continue
          fi
          if [[ -z "${asset_url}" ]]; then
            warn "missing download URL for asset ${asset_name} in ${full} ${tag}"
            asset_failures=$((asset_failures + 1))
            continue
          fi
          local tmpfile
          tmpfile="${TMPDIR_ROOT}/${asset_name//\//_}"
          if ! curl -fsSL -m 600 -o "${tmpfile}" "${asset_url}"; then
            warn "failed to download GitHub asset ${asset_name} (${full} ${tag})"
            asset_failures=$((asset_failures + 1))
            continue
          fi
          if ! curl -fsS -m 600 -X POST "${auth[@]}" \
              -F "access_token=${GITEE_TOKEN}" -F "file=@${tmpfile}" \
              "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases/${gid}/attach_files" > /dev/null; then
            warn "failed to upload asset ${asset_name} to Gitee (${target_path} ${tag})"
            asset_failures=$((asset_failures + 1))
          else
            log "uploaded asset ${asset_name} to ${GITEE_ORG}/${target_path} ${tag}"
          fi
          rm -f "${tmpfile}"
        done < <(jq -r '(.assets // [])[] | [.name, .browser_download_url] | @tsv' <<<"${release}")
      fi
    fi
    release_index=$((release_index + 1))
  done < <(jq -c '.[] | select(.draft != true)' <<<"${gh_releases}")

  if [[ "${asset_failures}" -gt 0 ]]; then
    warn "${asset_failures} asset(s) failed for ${GITEE_ORG}/${target_path}; see warnings above"
  fi
}

declare -A seen=()
while IFS= read -r full; do
  [[ -n "${full}" ]] || continue
  [[ -n "${seen[${full}]:-}" ]] && continue
  seen["${full}"]=1
  repo="${full#*/}"
  target_path="${repo}"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "dry-run: syncing metadata/releases for ${full} -> ${GITEE_ORG}/${target_path}"
  fi
  sync_metadata "${full}" "${target_path}"
  sync_releases "${full}" "${target_path}"
done < <(selected_repos)

log "release/metadata sync complete."
