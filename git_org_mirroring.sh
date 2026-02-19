#!/usr/bin/env bash
set -e
unset private_flag source_url dest_url source_token dest_token

# ─── Helpers ─────────────────────────────────────────────────────────────────

function exit_script {
  set +x
  unset err_stat
  case "${1,,}" in
    err)  shift; echo -e "\033[1;33mError!\n${@}\033[0m"; err_stat=yes ;;
    warn) shift; echo -e "\033[1;34mWarning!\n${@}\033[0m" ;;
    info) shift; echo -e "$@" ;;
  esac
  [ -z "${err_stat}" ] && exit 0
  [ -n "${err_stat}" ] && exit 1
}

getdomain() { echo "$1" | sed -E 's|^https?://([^/]+).*|\1|'; }
getorg()    { echo "$1" | sed -E 's|^https?://[^/]+/([^/]+).*|\1|'; }

# ─── Dependencies ────────────────────────────────────────────────────────────

for dep in curl jq; do
  command -v "$dep" &>/dev/null || exit_script err "$dep is required but not installed."
done

# ─── Help ────────────────────────────────────────────────────────────────────

t_help="Usage: $0 [OPTIONS]

Options:
  -s,  --source URL           Source organization URL (GitHub / GitLab / Gitea)
  -d,  --dest URL             Destination organization URL (GitHub / GitLab / Gitea)
  -st, --source-token TOKEN   Auth token for source (optional; needed for private repos)
  -dt, --dest-token TOKEN     Auth token for destination (required)
  -p,  --private              Make mirrored repos private (default: public)
  -h,  --help                 Show this help message

  # Backward-compatible aliases:
  -e,  --external_org URL     Alias for --source
  -l,  --local_org URL        Alias for --dest
  -t,  --gitea-token TOKEN    Alias for --dest-token

Notes:
  * For Gitea destinations, ongoing sync mirrors are created via the Gitea migrate API.
  * For GitHub/GitLab destinations, repos are created and a full git push --mirror is
    performed (one-time sync). 'git' must be installed for non-Gitea destinations.

Examples:
  # GitHub → Gitea (mirror with ongoing sync)
  $0 -s https://github.com/kubernetes -d https://gitea.example.com/myorg -dt <gitea_token>

  # Gitea → GitHub (one-time push-mirror)
  $0 -s https://gitea.example.com/myorg -d https://github.com/myorg -st <gitea_token> -dt <github_token>

  # Gitea → Gitea (mirror with ongoing sync)
  $0 -s https://gitea1.example.com/myorg -d https://gitea2.example.com/myorg -st <token1> -dt <token2>

  # GitHub → GitLab (one-time push-mirror)
  $0 -s https://github.com/kubernetes -d https://gitlab.example.com/mygroup -dt <gitlab_token>"

# ─── Argument parsing ────────────────────────────────────────────────────────

while [ -n "${1}" ]; do
  case "${1,,}" in
    -s|--source|-e|--external_org)
      shift
      [ -z "${1}" ] && exit_script err "Source URL not specified!"
      source_url="${1}"
      source_domain="$(getdomain "${1}")"
      source_org="$(getorg "${1}")"
      shift ;;
    -d|--dest|-l|--local_org)
      shift
      [ -z "${1}" ] && exit_script err "Destination URL not specified!"
      dest_url="${1}"
      dest_domain="$(getdomain "${1}")"
      dest_org="$(getorg "${1}")"
      shift ;;
    -st|--source-token)
      shift
      [ -z "${1}" ] && exit_script err "Source token not specified!"
      source_token="${1}"
      shift ;;
    -dt|--dest-token|-t|--gitea-token)
      shift
      [ -z "${1}" ] && exit_script err "Destination token not specified!"
      dest_token="${1}"
      shift ;;
    -p|--private)
      private_flag="true"
      shift ;;
    -h|--help)
      exit_script info "${t_help}" ;;
    *)
      exit_script err "Unknown flag: ${1}\n\n${t_help}" ;;
  esac
done

# Validate required args
[ -z "${source_url}" ] && exit_script err "Source URL (-s/--source) is required.\n\n${t_help}"
[ -z "${dest_url}" ]   && exit_script err "Destination URL (-d/--dest) is required.\n\n${t_help}"
[ -z "${dest_token}" ] && exit_script err "Destination token (-dt/--dest-token) is required.\n\n${t_help}"

private_val="${private_flag:-false}"

# ─── Vendor detection ────────────────────────────────────────────────────────

detect_vendor() {
  local domain="$1"
  if [ "${domain}" = "github.com" ]; then
    echo "github"
  elif timeout 5 curl -sfLk -o /dev/null "https://${domain}/api/v4/version" 2>/dev/null; then
    echo "gitlab"
  elif timeout 5 curl -sfLk -o /dev/null "https://${domain}/api/v1/version" 2>/dev/null; then
    echo "gitea"
  else
    exit_script err "Cannot detect vendor for: ${domain} (not GitHub, GitLab, or Gitea)"
  fi
}

echo "Detecting source vendor (${source_domain})..."
source_vendor="$(detect_vendor "${source_domain}")"
echo "  Source : ${source_vendor} (${source_url})"

echo "Detecting destination vendor (${dest_domain})..."
dest_vendor="$(detect_vendor "${dest_domain}")"
echo "  Dest   : ${dest_vendor} (${dest_url})"
echo ""

# For non-Gitea destinations we need git for push-mirror
if [ "${dest_vendor}" != "gitea" ]; then
  command -v git &>/dev/null || exit_script err "'git' is required for mirroring to ${dest_vendor} but is not installed."
fi

# ─── Source: fetch repo list ─────────────────────────────────────────────────

fetch_github_repos() {
  local org="$1" token="$2"
  local page=1
  while true; do
    local result
    # Try org endpoint first, fall back to user endpoint
    if [ -n "$token" ]; then
      result=$(curl -sf -H "Authorization: token ${token}" \
        "https://api.github.com/orgs/${org}/repos?page=${page}&per_page=100&type=all" \
        2>/dev/null | jq -r '.[].name // empty') || true
      if [ -z "$result" ]; then
        result=$(curl -sf -H "Authorization: token ${token}" \
          "https://api.github.com/users/${org}/repos?page=${page}&per_page=100&type=all" \
          2>/dev/null | jq -r '.[].name // empty') || true
      fi
    else
      result=$(curl -sf \
        "https://api.github.com/orgs/${org}/repos?page=${page}&per_page=100&type=all" \
        2>/dev/null | jq -r '.[].name // empty') || true
      if [ -z "$result" ]; then
        result=$(curl -sf \
          "https://api.github.com/users/${org}/repos?page=${page}&per_page=100&type=all" \
          2>/dev/null | jq -r '.[].name // empty') || true
      fi
    fi
    [ -z "$result" ] && break
    echo "$result"
    page=$((page + 1))
  done
}

fetch_gitlab_repos() {
  local domain="$1" org="$2" token="$3"
  local encoded_org
  encoded_org=$(printf '%s' "$org" | sed 's|/|%2F|g')
  local page=1
  while true; do
    local result
    if [ -n "$token" ]; then
      result=$(curl -sf -H "PRIVATE-TOKEN: ${token}" \
        "https://${domain}/api/v4/groups/${encoded_org}/projects?page=${page}&per_page=100&include_subgroups=false" \
        2>/dev/null | jq -r '.[].path // empty') || true
    else
      result=$(curl -sf \
        "https://${domain}/api/v4/groups/${encoded_org}/projects?page=${page}&per_page=100&include_subgroups=false" \
        2>/dev/null | jq -r '.[].path // empty') || true
    fi
    [ -z "$result" ] && break
    echo "$result"
    page=$((page + 1))
  done
}

fetch_gitea_repos() {
  local domain="$1" org="$2" token="$3"
  local page=1
  while true; do
    local result
    if [ -n "$token" ]; then
      # Try org endpoint first, then user endpoint
      result=$(curl -sf -H "Authorization: token ${token}" \
        "https://${domain}/api/v1/orgs/${org}/repos?page=${page}&limit=50" \
        2>/dev/null | jq -r '.[].name // empty') || true
      if [ -z "$result" ]; then
        result=$(curl -sf -H "Authorization: token ${token}" \
          "https://${domain}/api/v1/users/${org}/repos?page=${page}&limit=50" \
          2>/dev/null | jq -r '.[].name // empty') || true
      fi
    else
      result=$(curl -sf \
        "https://${domain}/api/v1/orgs/${org}/repos?page=${page}&limit=50" \
        2>/dev/null | jq -r '.[].name // empty') || true
      if [ -z "$result" ]; then
        result=$(curl -sf \
          "https://${domain}/api/v1/users/${org}/repos?page=${page}&limit=50" \
          2>/dev/null | jq -r '.[].name // empty') || true
      fi
    fi
    [ -z "$result" ] && break
    echo "$result"
    page=$((page + 1))
  done
}

# Build a clone URL with embedded credentials where needed
get_clone_url() {
  local vendor="$1" domain="$2" org="$3" repo="$4" token="$5"
  case "$vendor" in
    github)
      [ -n "$token" ] \
        && echo "https://x-access-token:${token}@github.com/${org}/${repo}.git" \
        || echo "https://github.com/${org}/${repo}.git" ;;
    gitlab)
      [ -n "$token" ] \
        && echo "https://oauth2:${token}@${domain}/${org}/${repo}.git" \
        || echo "https://${domain}/${org}/${repo}.git" ;;
    gitea)
      [ -n "$token" ] \
        && echo "https://token:${token}@${domain}/${org}/${repo}.git" \
        || echo "https://${domain}/${org}/${repo}.git" ;;
  esac
}

# ─── Destination: Gitea ──────────────────────────────────────────────────────

gitea_get_uid() {
  local domain="$1" name="$2" token="$3"
  local uid
  # Try org first, then user
  uid=$(curl -sf -H "Authorization: token ${token}" \
    "https://${domain}/api/v1/orgs/${name}" 2>/dev/null | jq -r '.id // empty') || true
  if [ -z "$uid" ] || [ "$uid" = "null" ]; then
    uid=$(curl -sf -H "Authorization: token ${token}" \
      "https://${domain}/api/v1/users/${name}" 2>/dev/null | jq -r '.id // empty') || true
  fi
  if [ -z "$uid" ] || [ "$uid" = "null" ]; then
    exit_script err "Cannot get Gitea UID for '${name}' on ${domain}. Check org/user name and token permissions."
  fi
  echo "$uid"
}

gitea_repo_exists() {
  local domain="$1" org="$2" repo="$3" token="$4"
  local code
  code=$(curl -sf -o /dev/null -w "%{http_code}" \
    -H "Authorization: token ${token}" \
    "https://${domain}/api/v1/repos/${org}/${repo}" 2>/dev/null) || code="000"
  [ "$code" = "200" ]
}

mirror_to_gitea() {
  local repo="$1" clone_url="$2" uid="$3"
  if gitea_repo_exists "${dest_domain}" "${dest_org}" "${repo}" "${dest_token}"; then
    echo "  [skip]   ${repo} — already exists"
    return
  fi
  echo "  [mirror] ${repo}"
  local http_code
  http_code=$(curl -sf -o /dev/null -w "%{http_code}" \
    -X POST "https://${dest_domain}/api/v1/repos/migrate" \
    -H "Authorization: token ${dest_token}" \
    -H "Content-Type: application/json" \
    -d "{
      \"clone_addr\": \"${clone_url}\",
      \"repo_name\":  \"${repo}\",
      \"mirror\":     true,
      \"private\":    ${private_val},
      \"wiki\":       true,
      \"uid\":        ${uid}
    }") || http_code="000"
  if [ "$http_code" = "201" ]; then
    echo "  [ok]     ${repo}"
  else
    echo "  [error]  ${repo} — HTTP ${http_code}"
  fi
}

# ─── Destination: GitHub ─────────────────────────────────────────────────────

github_repo_exists() {
  local org="$1" repo="$2" token="$3"
  local code
  code=$(curl -sf -o /dev/null -w "%{http_code}" \
    -H "Authorization: token ${token}" \
    "https://api.github.com/repos/${org}/${repo}" 2>/dev/null) || code="000"
  [ "$code" = "200" ]
}

push_to_github() {
  local repo="$1" clone_url="$2"
  local created=false
  if github_repo_exists "${dest_org}" "${repo}" "${dest_token}"; then
    echo "  [exists] ${repo} — pushing update"
  else
    echo "  [create] ${repo}"
    # Try as org, then as authenticated user
    local ok=false
    curl -sf -X POST "https://api.github.com/orgs/${dest_org}/repos" \
      -H "Authorization: token ${dest_token}" \
      -H "Content-Type: application/json" \
      -d "{\"name\": \"${repo}\", \"private\": ${private_val}}" \
      > /dev/null 2>&1 && ok=true
    if ! $ok; then
      curl -sf -X POST "https://api.github.com/user/repos" \
        -H "Authorization: token ${dest_token}" \
        -H "Content-Type: application/json" \
        -d "{\"name\": \"${repo}\", \"private\": ${private_val}}" \
        > /dev/null 2>&1 && ok=true
    fi
    $ok || { echo "  [error]  ${repo} — failed to create repo"; return 1; }
    created=true
  fi

  echo "  [push]   ${repo}"
  local push_url="https://x-access-token:${dest_token}@github.com/${dest_org}/${repo}.git"
  local tmpdir
  tmpdir=$(mktemp -d)
  trap "rm -rf '${tmpdir}'" RETURN
  if git clone --mirror "${clone_url}" "${tmpdir}" 2>/dev/null \
    && git -C "${tmpdir}" push --mirror "${push_url}" 2>/dev/null; then
    echo "  [ok]     ${repo}"
  else
    echo "  [error]  ${repo} — push failed"
  fi
}

# ─── Destination: GitLab ─────────────────────────────────────────────────────

gitlab_get_namespace_id() {
  local domain="$1" name="$2" token="$3"
  curl -sf -H "PRIVATE-TOKEN: ${token}" \
    "https://${domain}/api/v4/namespaces?search=${name}" \
    2>/dev/null | jq -r '.[0].id // empty'
}

gitlab_repo_exists() {
  local domain="$1" org="$2" repo="$3" token="$4"
  local encoded
  encoded=$(printf '%s' "${org}/${repo}" | sed 's|/|%2F|g')
  local code
  code=$(curl -sf -o /dev/null -w "%{http_code}" \
    -H "PRIVATE-TOKEN: ${token}" \
    "https://${domain}/api/v4/projects/${encoded}" 2>/dev/null) || code="000"
  [ "$code" = "200" ]
}

push_to_gitlab() {
  local repo="$1" clone_url="$2" ns_id="$3"
  if gitlab_repo_exists "${dest_domain}" "${dest_org}" "${repo}" "${dest_token}"; then
    echo "  [exists] ${repo} — pushing update"
  else
    echo "  [create] ${repo}"
    local visibility
    visibility="$([ "${private_val}" = "true" ] && echo "private" || echo "public")"
    local ns_arg=""
    [ -n "$ns_id" ] && [ "$ns_id" != "null" ] && ns_arg=", \"namespace_id\": ${ns_id}"
    curl -sf -X POST "https://${dest_domain}/api/v4/projects" \
      -H "PRIVATE-TOKEN: ${dest_token}" \
      -H "Content-Type: application/json" \
      -d "{\"name\": \"${repo}\", \"visibility\": \"${visibility}\"${ns_arg}}" \
      > /dev/null 2>&1 || { echo "  [error]  ${repo} — failed to create repo"; return 1; }
  fi

  echo "  [push]   ${repo}"
  local push_url="https://oauth2:${dest_token}@${dest_domain}/${dest_org}/${repo}.git"
  local tmpdir
  tmpdir=$(mktemp -d)
  trap "rm -rf '${tmpdir}'" RETURN
  if git clone --mirror "${clone_url}" "${tmpdir}" 2>/dev/null \
    && git -C "${tmpdir}" push --mirror "${push_url}" 2>/dev/null; then
    echo "  [ok]     ${repo}"
  else
    echo "  [error]  ${repo} — push failed"
  fi
}

# ─── Main ────────────────────────────────────────────────────────────────────

echo "Fetching repositories from source..."
repos=""
case "${source_vendor}" in
  github) repos=$(fetch_github_repos "${source_org}" "${source_token}") ;;
  gitlab) repos=$(fetch_gitlab_repos "${source_domain}" "${source_org}" "${source_token}") ;;
  gitea)  repos=$(fetch_gitea_repos  "${source_domain}" "${source_org}" "${source_token}") ;;
esac

if [ -z "${repos}" ]; then
  exit_script err "No repositories found in source organization: ${source_url}"
fi

repo_count=$(echo "${repos}" | wc -l)
echo "Found ${repo_count} repositories."
echo ""

# Prepare destination-specific state
gitea_uid=""
gitlab_ns_id=""

case "${dest_vendor}" in
  gitea)
    echo "Fetching destination Gitea org UID..."
    gitea_uid=$(gitea_get_uid "${dest_domain}" "${dest_org}" "${dest_token}")
    echo "  Gitea org UID: ${gitea_uid}"
    ;;
  gitlab)
    echo "Fetching destination GitLab namespace ID..."
    gitlab_ns_id=$(gitlab_get_namespace_id "${dest_domain}" "${dest_org}" "${dest_token}")
    echo "  GitLab namespace ID: ${gitlab_ns_id}"
    ;;
esac

echo ""
echo "Mirroring: ${source_vendor}/${source_org} → ${dest_vendor}/${dest_org}"
echo "─────────────────────────────────────────────────────"

for repo in ${repos}; do
  clone_url=$(get_clone_url "${source_vendor}" "${source_domain}" "${source_org}" "${repo}" "${source_token}")
  case "${dest_vendor}" in
    gitea)  mirror_to_gitea "${repo}" "${clone_url}" "${gitea_uid}" ;;
    github) push_to_github  "${repo}" "${clone_url}" ;;
    gitlab) push_to_gitlab  "${repo}" "${clone_url}" "${gitlab_ns_id}" ;;
  esac
done

echo ""
echo "Done."
