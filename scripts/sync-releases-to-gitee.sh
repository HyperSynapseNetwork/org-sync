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
# Cross-border uploads from GitHub runners to Gitee run at roughly 10-20 KB/s, so
# the default mirrors the latest release's assets only; raise it for backfills.
RELEASE_ASSET_RELEASES="${RELEASE_ASSET_RELEASES:-1}"
# Assets larger than this many MB are skipped: cross-border uploads from
# GitHub-hosted runners to Gitee are slow and large files can take a long time.
# Default matches Gitee's 100 MB per-attachment limit; set e.g. 10 for a quick
# metadata/small-asset run, or 0 to attempt everything.
RELEASE_MAX_ASSET_MB="${RELEASE_MAX_ASSET_MB:-100}"
case "${RELEASE_MAX_ASSET_MB}" in
  ''|*[!0-9]*) RELEASE_MAX_ASSET_MB=100 ;;
esac
# Number of release assets uploaded concurrently for one release. Two streams
# balance latency against the shared cross-border upload bandwidth.
RELEASE_UPLOAD_PARALLEL="${RELEASE_UPLOAD_PARALLEL:-2}"
case "${RELEASE_UPLOAD_PARALLEL}" in
  ''|*[!0-9]*) RELEASE_UPLOAD_PARALLEL=1 ;;
esac
[[ "${RELEASE_UPLOAD_PARALLEL}" -ge 1 ]] || RELEASE_UPLOAD_PARALLEL=1
# Gitee lists releases and picks "latest" by creation time (newest-created
# first on the page, /releases/latest). This script processes releases in
# ascending upstream time order so freshly created releases are ordered
# oldest -> newest; set this to true to delete and recreate existing Gitee
# releases when their creation order is wrong. Destructive: manual dispatch only.
RELEASE_REBUILD_RELEASES="${RELEASE_REBUILD_RELEASES:-false}"
case "${RELEASE_REBUILD_RELEASES}" in
  true|1|yes|on) REBUILD_RELEASES=1 ;;
  *) REBUILD_RELEASES=0 ;;
esac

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
  local target_path="$1" page=1 pagejson count attempt ok
  while :; do
    pagejson="${TMPDIR_ROOT}/gitee-releases-${target_path//\//_}-${page}.json"
    ok=0
    for attempt in 1 2 3 4; do
      if curl -fsS --connect-timeout 10 -m 30 "${auth[@]}" \
          "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases?per_page=100&page=${page}" > "${pagejson}" 2>/dev/null; then
        ok=1
        break
      fi
      sleep $((attempt * 2))
    done
    [[ "${ok}" -eq 1 ]] || return 1
    jq -c '.[]' "${pagejson}"
    count=$(jq 'length' "${pagejson}")
    [[ "${count}" -lt 100 ]] && break
    page=$((page + 1))
  done
}

sync_metadata() {
  local full="$1" target_path="$2" meta desc homepage current cur_desc cur_home payload
  local code response_file
  meta="$(github_get "repos/${full}" 2>/dev/null || true)"
  [[ -n "${meta}" ]] || { warn "cannot read GitHub metadata for ${full}"; return 0; }
  desc="$(jq -r '.description // ""' <<<"${meta}")"
  homepage="$(jq -r '.homepage // ""' <<<"${meta}")"

  current="$(curl -fsS -m 30 "${auth[@]}" "${GITEE_API}/repos/${GITEE_ORG}/${target_path}" 2>/dev/null || true)"
  cur_desc="$(jq -r '.description // ""' <<<"${current}" 2>/dev/null || true)"
  cur_home="$(jq -r '.homepage // ""' <<<"${current}" 2>/dev/null || true)"

  # Gitee requires `name` on PATCH /repos/{owner}/{repo}; a description-only
  # body is rejected even when the name is unchanged.
  payload="$(jq -n --arg name "${target_path}" --arg desc "${desc}" --arg homepage "${homepage}" \
    '{name:$name} + (if ($desc | length) > 0 then {description:$desc} else {} end) + (if ($homepage | length) > 0 then {homepage:$homepage} else {} end)')"
  if [[ ( -z "${desc}" || "${desc}" == "${cur_desc}" ) && ( -z "${homepage}" || "${homepage}" == "${cur_home}" ) ]]; then
    return 0
  fi
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "dry-run: would update ${GITEE_ORG}/${target_path} metadata: $(jq -c . <<<"${payload}")"
    return 0
  fi
  log "update ${GITEE_ORG}/${target_path} metadata"
  response_file="${TMPDIR_ROOT}/metadata-patch-${target_path//\//_}.json"
  local attempt
  for attempt in 1 2 3; do
    code="$(curl -sS --connect-timeout 10 -m 30 -o "${response_file}" -w '%{http_code}' \
      -X PATCH "${auth[@]}" "${json[@]}" -d "${payload}" \
      "${GITEE_API}/repos/${GITEE_ORG}/${target_path}" 2>/dev/null || true)"
    [[ "${code}" == "200" || "${code}" == "201" ]] && break
    [[ -n "${code}" && "${code}" != "000" ]] && break
    sleep $((attempt * 2))
  done
  if [[ "${code}" != "200" && "${code}" != "201" ]]; then
    local detail=""
    [[ -s "${response_file}" ]] && detail=" $(head -c 300 "${response_file}" | tr '\n' ' ')"
    warn "failed to update metadata for ${GITEE_ORG}/${target_path}: HTTP ${code:-000}${detail}"
  else
    log "updated metadata for ${GITEE_ORG}/${target_path}"
  fi
}

# Remove attachments left under the internal temporary name by an earlier
# upload implementation (`asset-<release-id>-<asset-name>`), so Gitee only
# keeps canonical asset names.
cleanup_legacy_attachments() {
  local target_path="$1" gid="$2" listing id name
  listing="$(curl -fsS -m 30 "${auth[@]}" \
    "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases/${gid}/attach_files?per_page=100" 2>/dev/null || true)"
  [[ -n "${listing}" ]] || return 0
  while IFS=$'\t' read -r id name; do
    [[ -n "${id}" && -n "${name}" ]] || continue
    case $name in
      asset-"${gid}"-*)
        if curl -fsS -m 30 -X DELETE "${auth[@]}" \
            "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases/${gid}/attach_files/${id}?access_token=${GITEE_TOKEN}" >/dev/null; then
          log "removed legacy attachment ${name} from ${GITEE_ORG}/${target_path} ${gid}"
        else
          warn "failed to remove legacy attachment ${name} from ${GITEE_ORG}/${target_path} ${gid}"
        fi
        ;;
    esac
  done < <(jq -r '.[] | [.id, .name] | @tsv' <<<"${listing}" 2>/dev/null || true)
}

# Download one GitHub release asset and upload it to Gitee.
# Cross-border uploads from GitHub runners to Gitee are slow (~10-20 KB/s), so
# the timeout scales with the file size and stalled transfers abort early.
mirror_asset() {
  local target_path="$1" gid="$2" tag="$3" asset_name="$4" asset_url="$5"
  local tmpdir tmpfile size upload_timeout response_file code attempt
  if [[ -z "${asset_url}" ]]; then
    warn "missing download URL for asset ${asset_name} in ${target_path} ${tag}"
    return 1
  fi
  tmpdir="${TMPDIR_ROOT}/${gid}"
  mkdir -p "${tmpdir}"
  # Keep the local basename equal to the asset name: Gitee uses the multipart
  # filename (and the explicit filename= attribute below) as the attachment name.
  tmpfile="${tmpdir}/${asset_name//\//_}"
  if ! curl -fsSL -m 600 -o "${tmpfile}" "${asset_url}"; then
    warn "failed to download GitHub asset ${asset_name} (${target_path} ${tag})"
    rm -f "${tmpfile}"
    return 1
  fi
  size="$(wc -c < "${tmpfile}" | tr -d ' ')"
  if [[ "${size}" -gt 104857600 ]]; then
    warn "skipping asset ${asset_name} (${size} bytes): exceeds Gitee's 100 MB attachment limit"
    rm -f "${tmpfile}"
    return 1
  fi
  upload_timeout=$(( size / 5120 + 600 ))
  [[ "${upload_timeout}" -lt 900 ]] && upload_timeout=900
  [[ "${upload_timeout}" -gt 7200 ]] && upload_timeout=7200
  response_file="${TMPDIR_ROOT}/asset-upload-${gid}-${asset_name//\//_}.json"
  for attempt in 1 2; do
    code="$(curl -sS --connect-timeout 30 --max-time "${upload_timeout}" \
      --speed-limit 2048 --speed-time 300 \
      -o "${response_file}" -w '%{http_code}' -X POST "${auth[@]}" \
      -F "access_token=${GITEE_TOKEN}" -F "file=@${tmpfile};filename=${asset_name}" \
      "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases/${gid}/attach_files" 2>/dev/null || true)"
    if [[ "${code}" == "200" || "${code}" == "201" ]]; then
      log "uploaded asset ${asset_name} to ${GITEE_ORG}/${target_path} ${tag}"
      rm -f "${tmpfile}"
      return 0
    fi
    # A timed-out request may still have been stored by Gitee; check before retrying.
    if curl -fsS -m 30 "${auth[@]}" \
        "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases/${gid}/attach_files?per_page=100" 2>/dev/null \
        | jq -e --arg n "${asset_name}" 'map(.name) | index($n) != null' >/dev/null 2>&1; then
      log "uploaded asset ${asset_name} to ${GITEE_ORG}/${target_path} ${tag} (confirmed after timeout)"
      rm -f "${tmpfile}"
      return 0
    fi
    if [[ "${attempt}" -lt 2 ]]; then
      log "asset upload attempt ${attempt} for ${asset_name} failed (HTTP ${code:-000}); retrying"
      sleep 10
    fi
  done
  local detail=""
  [[ -s "${response_file}" ]] && detail=" $(head -c 300 "${response_file}" | tr '\n' ' ')"
  warn "failed to upload asset ${asset_name} to Gitee (${target_path} ${tag}): HTTP ${code:-000}${detail}"
  rm -f "${tmpfile}"
  return 1
}

# Delete one Gitee release by id. Gitee API requests from GitHub runners
# occasionally hang until timeout, so retry with a short per-attempt timeout.
gitee_delete_release() {
  local target_path="$1" id="$2" tag="$3" attempt code
  for attempt in 1 2 3 4; do
    code="$(curl -sS --connect-timeout 10 -m 20 -o /dev/null -w '%{http_code}' -X DELETE "${auth[@]}" \
      "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases/${id}?access_token=${GITEE_TOKEN}" 2>/dev/null || true)"
    case "${code}" in
      200|204) log "deleted Gitee release ${GITEE_ORG}/${target_path} ${tag} (id=${id})"; return 0 ;;
      404) log "Gitee release ${GITEE_ORG}/${target_path} ${tag} (id=${id}) already absent"; return 0 ;;
    esac
    if [[ "${attempt}" -lt 4 ]]; then
      log "delete attempt ${attempt} for ${GITEE_ORG}/${target_path} ${tag} failed (HTTP ${code:-000}); retrying"
      sleep 2
    fi
  done
  warn "failed to delete Gitee release ${GITEE_ORG}/${target_path} ${tag} (id=${id}): HTTP ${code:-000}"
  return 1
}

# Delete every Gitee release for a mirrored repository (git tags are kept).
# Used by RELEASE_REBUILD_RELEASES to reset Gitee's creation-time ordering.
delete_all_gitee_releases() {
  local target_path="$1" existing id tag failures=0
  if ! existing="$(list_gitee_releases "${target_path}" 2>/dev/null)"; then
    warn "cannot list existing Gitee releases for ${GITEE_ORG}/${target_path}"
    return 1
  fi
  if [[ -z "${existing}" ]]; then
    log "no existing Gitee releases to delete for ${GITEE_ORG}/${target_path}"
    return 0
  fi
  while IFS=$'\t' read -r id tag; do
    [[ -n "${id}" ]] || continue
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "dry-run: would delete Gitee release ${GITEE_ORG}/${target_path} ${tag} (id=${id})"
      continue
    fi
    gitee_delete_release "${target_path}" "${id}" "${tag}" || failures=$((failures + 1))
  done < <(printf '%s\n' "${existing}" | jq -r 'select(.id != null) | [.id, .tag_name] | @tsv' 2>/dev/null || true)
  [[ "${failures}" -eq 0 ]]
}

sync_releases() {
  local full="$1" target_path="$2"
  local gh_releases gitee_releases release tag name body prerelease target_commitish
  local gid existing_name existing_body asset_name asset_url asset_size asset_count recent_count total_releases
  local release_index=0 asset_failures=0 skipped_assets=0

  gh_releases="$(github_get "repos/${full}/releases?per_page=100" 2>/dev/null || true)"
  if [[ -z "${gh_releases}" || "$(jq 'length' <<<"${gh_releases}" 2>/dev/null || echo 0)" -eq 0 ]]; then
    return 0
  fi
  total_releases="$(jq '[.[] | select(.draft != true)] | length' <<<"${gh_releases}" 2>/dev/null || echo 0)"
  if [[ "${REBUILD_RELEASES}" -eq 1 ]]; then
    log "rebuild: resetting Gitee releases for ${GITEE_ORG}/${target_path} to restore creation order"
    if ! delete_all_gitee_releases "${target_path}"; then
      warn "failed to delete all Gitee releases for ${GITEE_ORG}/${target_path}; aborting rebuild for this repository"
      return 1
    fi
    gitee_releases=""
  else
    gitee_releases="$(list_gitee_releases "${target_path}" 2>/dev/null || true)"
  fi
  log "processing ${total_releases} release(s) in ascending creation order (oldest first)"

  while IFS= read -r release; do
    [[ -n "${release}" ]] || continue
    tag="$(jq -r '.tag_name // empty' <<<"${release}")"
    [[ -n "${tag}" ]] || continue
    name="$(jq -r '.name // .tag_name // ""' <<<"${release}")"
    body="$(jq -r '.body // ""' <<<"${release}")"
    # Gitee rejects release creation with an empty body (HTTP 400); use a
    # minimal note when the upstream Release has no description.
    if [[ -z "${body}" ]]; then
      body="Release ${tag}（上游 GitHub Release 未提供说明）"
    fi
    prerelease="$(jq -r '.prerelease // false' <<<"${release}")"
    target_commitish="$(jq -r '.target_commitish // ""' <<<"${release}")"

    existing="$(jq -c --arg tag "${tag}" 'select(.tag_name == $tag)' <<<"${gitee_releases}" 2>/dev/null | head -n1 || true)"
    if [[ -z "${existing}" ]]; then
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "dry-run: would create Gitee release ${GITEE_ORG}/${target_path} tag=${tag} name=${name}"
        gid=""
      else
        local payload code attempt create_ok=0 existing_after
        payload="$(jq -n --arg tag "${tag}" --arg name "${name}" --arg body "${body}" \
          --arg target "${target_commitish}" --argjson pre "${prerelease}" \
          '{tag_name:$tag, name:$name, body:$body, prerelease:$pre, target_commitish:$target}')"
        for attempt in 1 2 3; do
          code="$(curl -sS --connect-timeout 10 -m 25 -o "${TMPDIR_ROOT}/release-create.json" -w '%{http_code}' \
            -X POST "${auth[@]}" "${json[@]}" -d "${payload}" \
            "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases" 2>/dev/null || true)"
          if [[ "${code}" == "200" || "${code}" == "201" ]]; then create_ok=1; break; fi
          if [[ "${attempt}" -lt 3 ]]; then
            log "create attempt ${attempt} for ${GITEE_ORG}/${target_path} ${tag} failed (HTTP ${code:-000}); retrying"
            sleep 2
          fi
        done
        if [[ "${create_ok}" -eq 1 ]]; then
          gid="$(jq -r '.id // empty' "${TMPDIR_ROOT}/release-create.json")"
          log "created Gitee release ${GITEE_ORG}/${target_path} ${tag}"
        else
          # A timed-out POST may still have created the release; check before failing.
          existing_after="$(list_gitee_releases "${target_path}" 2>/dev/null | jq -r --arg t "${tag}" 'select(.tag_name == $t) | .id' | head -n1 || true)"
          if [[ -n "${existing_after}" ]]; then
            gid="${existing_after}"
            log "created Gitee release ${GITEE_ORG}/${target_path} ${tag} (confirmed after timeout)"
          else
            local detail=""
            [[ -s "${TMPDIR_ROOT}/release-create.json" ]] && detail=" $(head -c 300 "${TMPDIR_ROOT}/release-create.json" | tr '\n' ' ')"
            warn "failed to create Gitee release ${GITEE_ORG}/${target_path} ${tag}: HTTP ${code:-000}${detail}"
            release_index=$((release_index + 1))
            continue
          fi
        fi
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
          local update_ok=0 update_attempt
          for update_attempt in 1 2 3; do
            if curl -fsS --connect-timeout 10 -m 30 -X PATCH "${auth[@]}" "${json[@]}" -d "${payload}" \
                "${GITEE_API}/repos/${GITEE_ORG}/${target_path}/releases/${gid}" > /dev/null 2>&1; then
              update_ok=1
              break
            fi
            sleep $((update_attempt * 2))
          done
          if [[ "${update_ok}" -ne 1 ]]; then
            warn "failed to update Gitee release ${GITEE_ORG}/${target_path} ${tag}"
          fi
        fi
      fi
    fi

    # Asset mirroring: only the newest RELEASE_ASSET_RELEASES releases (or all).
    # Releases are processed oldest -> newest, so the newest ones are at the end.
    local mirror_assets=0
    if [[ "${RELEASE_ASSET_RELEASES}" == "all" || "${release_index}" -ge $(( total_releases - RELEASE_ASSET_RELEASES )) ]]; then
      mirror_assets=1
    fi
    if [[ "${mirror_assets}" -eq 1 ]]; then
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        while IFS=$'\t' read -r asset_name asset_url asset_size; do
          [[ -n "${asset_name}" ]] || continue
          if [[ -n "${existing:-}" ]] && jq -e --arg n "${asset_name}" \
              '(.assets // []) | map(.name) | index($n) != null' <<<"${existing}" >/dev/null 2>&1; then
            continue
          fi
          if [[ "${RELEASE_MAX_ASSET_MB}" -gt 0 && "${asset_size:-0}" -gt $(( RELEASE_MAX_ASSET_MB * 1048576 )) ]]; then
            log "dry-run: would skip large asset ${target_path} tag=${tag} asset=${asset_name} (${asset_size} bytes > ${RELEASE_MAX_ASSET_MB} MB limit)"
            continue
          fi
          log "dry-run: would upload asset ${target_path} tag=${tag} asset=${asset_name}"
        done < <(jq -r '(.assets // [])[] | [.name, .browser_download_url, (.size // 0)] | @tsv' <<<"${release}")
      elif [[ -n "${gid:-}" ]]; then
        cleanup_legacy_attachments "${target_path}" "${gid}"
        local -a pending_assets=()
        local running=0 pending asset_name asset_size
        while IFS=$'\t' read -r asset_name asset_url asset_size; do
          [[ -n "${asset_name}" ]] || continue
          if [[ -n "${existing:-}" ]] && jq -e --arg n "${asset_name}" \
              '(.assets // []) | map(.name) | index($n) != null' <<<"${existing}" >/dev/null 2>&1; then
            continue
          fi
          if [[ "${RELEASE_MAX_ASSET_MB}" -gt 0 && "${asset_size:-0}" -gt $(( RELEASE_MAX_ASSET_MB * 1048576 )) ]]; then
            log "skipping large asset ${asset_name} (${asset_size} bytes > ${RELEASE_MAX_ASSET_MB} MB limit; raise max_asset_mb or upload locally)"
            skipped_assets=$((skipped_assets + 1))
            continue
          fi
          pending_assets+=("${asset_name}"$'\t'"${asset_url}")
        done < <(jq -r '(.assets // [])[] | [.name, .browser_download_url, (.size // 0)] | @tsv' <<<"${release}")
        if [[ "${#pending_assets[@]}" -gt 0 ]]; then
          log "mirroring ${#pending_assets[@]} asset(s) for ${GITEE_ORG}/${target_path} ${tag} (parallel=${RELEASE_UPLOAD_PARALLEL})"
        fi
        for pending in "${pending_assets[@]}"; do
          IFS=$'\t' read -r asset_name asset_url <<<"${pending}"
          mirror_asset "${target_path}" "${gid}" "${tag}" "${asset_name}" "${asset_url}" &
          running=$((running + 1))
          if [[ "${running}" -ge "${RELEASE_UPLOAD_PARALLEL}" ]]; then
            wait -n || asset_failures=$((asset_failures + 1))
            running=$((running - 1))
          fi
        done
        while [[ "${running}" -gt 0 ]]; do
          wait -n || asset_failures=$((asset_failures + 1))
          running=$((running - 1))
        done
      fi
    fi
    release_index=$((release_index + 1))
  done < <(jq -c '[.[] | select(.draft != true)] | sort_by((.created_at // .published_at // ""), (.published_at // ""), .tag_name) | .[]' <<<"${gh_releases}")

  if [[ "${skipped_assets}" -gt 0 ]]; then
    warn "${skipped_assets} large asset(s) skipped for ${GITEE_ORG}/${target_path} (limit ${RELEASE_MAX_ASSET_MB} MB); upload them locally or rerun with max_asset_mb raised"
  fi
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
