#!/usr/bin/env bash
set -e
unset private_flag external_link gitea_link gitea_token

function exit_script {
  set +x
  unset err_stat
  case "${1,,}" in
    err)  shift; echo -e "\033[1;33mError!\n${@}\033[0m"; err_stat=yes ;;
    warn) shift; echo -e "\033[1;34mWarning!\n${@}\033[0m";;
    info) shift; echo -e "$@" ;;
  esac
  [ -z "${err_stat}" ] && exit 0
  [ -n "${err_stat}" -a "${err_stat}" = yes ] && exit 1
}

getdomain() {
  echo "$1" | sed -E 's|^https?://([^/]+).*|\1|'
}
getlocation() {
  echo "$1" | sed -E 's|^https?://[^/]+||'
}

# Проверка jq
if ! command -v jq &>/dev/null; then
    exit_script err "jq is required but not installed. Please install jq first."
fi

t_help="Usage: $0 [OPTIONS]
Options:
  -e, --external_org URL    URL of external organization (GitHub or Gitea)
  -l, --local_org URL       URL of local Gitea organization
  -p, --private             Make mirrored repositories private (default: public)
  -t, --gitea-token TOKEN   Authentication token for local Gitea
  -h, --help                Show this help message

Example:
  $0 -e https://github.com/kubernetes -l https://gitea.example.com/myorg -t ghp_xyz123
  $0 -e https://opendev.org/openstack -l https://gitea.local.com/mirror -t ghp_abc456"

while [ ! -z "${1}" ]; do
  case "${1,,}" in
    -e|--external_org)
      shift
      [ -z "${1}" ] && exit_script err "The link to the external organization is not specified!"
      external_org_url="${1}"
      external_org_domain="$(getdomain ${1})"
      external_org_location="$(getlocation ${1})"
      [ -z "${external_org_domain}" -o -z "${external_org_location}" ] && \
      exit_script err "Error in external org link: ${1}"
      shift;;
    -l|--local_org)
      shift
      [ -z "${1}" ] && exit_script err "The link to the local gitea organization is not specified!"
      gitea_local_domain="$(getdomain ${1})"
      gitea_local_location="$(getlocation ${1})"
      gitea_local_org="${1##*/}"
      [ -z "${gitea_local_domain}" -o -z "${gitea_local_location}" ] && \
      exit_script err "Error in gitea link: ${1}"
      shift;;
    -p|--private)
      private_flag="true"
      shift;;
    -t|--gitea-token)
      shift
      [ -z "${1}" ] && exit_script err "The token of the local gitea is not specified!"
      gitea_token="${1}"
      shift;;
    -h|--help)
      exit_script info "${t_help}";;
    *) exit_script err "Error flag - ${1}\n\n${t_help}";;
  esac
done

detect_vendor() {
    if [ "${1}" = "github.com" ]; then
        echo "github"
        return
    elif [ "$(timeout 2 curl -sLk -w '%{http_code}' -o /dev/null \"https://${1}/api/v4\")" = 200 ]; then
        echo "gitlab"
        return
    elif [ "$(timeout 2 curl -sLk -w '%{http_code}' -o /dev/null \"${1}/api/v1/version\")" = 200 ]; then
        echo "gitea"
        return
    else
        exit_script warn "unknown"
    fi
}

source_type="$(detect_vendor ${external_org_domain})"
echo ${source_type}
exit

# Получение UID организации в Gitea
gitea_local_uid=$(curl -s -H "Authorization: token ${gitea_token}" \
    "${gitea_local_domain}/api/v1/orgs/${gitea_local_org}" | jq -r '.id')

if [[ "${gitea_local_uid}" == "null" || -z "${gitea_local_uid}" ]]; then
    exit_script err "Cannot get Gitea org ID for ${gitea_local_org}. Please check the organization name and token permissions."
fi

echo "Gitea org ID: ${gitea_local_uid}"

# Function to check if repository exists in target Gitea
repo_exists() {
    local repo_name="$1"
    local response=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: token ${gitea_token}" \
        "${gitea_local_domain}/api/v1/repos/${gitea_local_org}/${repo_name}")
    [ "$response" -eq "200" ]
}

if [ "$source_type" = "github" ]; then
    # GitHub API handling
    count_repo=$(curl -s "https://api.github.com/users/${github_org}" | jq -r '.public_repos')
    count_repo_list=$(( $(curl -s "https://api.github.com/users/${github_org}" | jq -r '.public_repos') / 100 + 1 ))
    
    for p in $(seq 1 ${count_repo_list}); do
        repos=$(curl -s "https://api.github.com/users/${github_org}/repos?page=${p}&per_page=100&type=all" | jq -r '.[].name')
        if [[ -z "$repos" ]]; then
            exit_script warn "No repositories found for GitHub org: ${github_org}"
            exit 0
        fi
        
        for repo in $repos; do
            if repo_exists "$repo"; then
                echo "Repository ${repo} already exists in target Gitea, skipping..."
                continue
            fi
            
            echo "Creating mirror for: ${repo}"
            clone_url="https://github.com/${github_org}/${repo}.git"
            
            curl -s -X POST "${gitea_local_domain}/api/v1/repos/migrate" \
                -H "Authorization: token ${gitea_token}" \
                -H "Content-Type: application/json" \
                -d @- <<EOF
{
    "clone_addr": "${clone_url}",
    "repo_name": "${repo}",
    "mirror": true,
    "private": ${private_flag:-false},
    "wiki": true,
    "uid": ${gitea_local_uid}
}
EOF
            echo "Mirror created for ${repo}"
        done
    done
else
    # Gitea API handling
    page=1
    while true; do
        repos=$(curl -s "https://${external_org_domain}/api/v1/orgs/${gitea_external_org}/repos?page=${page}&limit=100" | jq -r '.[].name')
        if [[ -z "$repos" ]]; then
            break
        fi
        
        for repo in $repos; do
            if repo_exists "$repo"; then
                echo "Repository ${repo} already exists in target Gitea, skipping..."
                continue
            fi
            
            echo "Creating mirror for: ${repo}"
            clone_url="https://${external_org_domain}/${gitea_external_org}/${repo}.git"
            
            curl -s -X POST "${gitea_local_domain}/api/v1/repos/migrate" \
                -H "Authorization: token ${gitea_token}" \
                -H "Content-Type: application/json" \
                -d @- <<EOF
{
    "clone_addr": "${clone_url}",
    "repo_name": "${repo}",
    "mirror": true,
    "private": ${private_flag},
    "wiki": true,
    "uid": ${gitea_local_uid}
}
EOF
            echo "Mirror created for ${repo}"
        done
        
        page=$((page + 1))
    done
fi

echo "Mirroring process completed."
