# shellcheck shell=bash
# azure-oidc.sh — sourced by deploy-azure.yml steps that talk to Azure.
#
#   azure_login            log in with the job's GitHub OIDC token
#   az_retry <command…>    run a command that needs a new Entra ID token
#
# A federated credential registered shortly before the deploy is accepted by
# some Entra ID nodes and rejected by others for several minutes, with
# AADSTS700213, even after a successful login. Both functions retry only that
# error, logging in again with a fresh GitHub ID token before every retry,
# until AZ_RETRY_WINDOW seconds have passed since their first attempt. Any
# other error fails at once. Progress goes to stderr, so the stdout of the
# command can be captured.
#
# Requires: AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_SUBSCRIPTION_ID, and the
# job's id-token: write permission.

AZ_RETRY_WINDOW="${AZ_RETRY_WINDOW:-600}"
AZ_RETRY_DELAY="${AZ_RETRY_DELAY:-30}"
AZ_AUDIENCE="api://AzureADTokenExchange"
AZ_SUBJECT=""
AZ_ID_TOKEN=""
# Workflow commands go to the step's stderr even while a retry redirects it.
exec 3>&2

# Sets AZ_ID_TOKEN to a fresh GitHub OIDC token and AZ_SUBJECT to its subject,
# the value Entra ID matches against the federated credential.
_az_id_token() {
  local payload
  AZ_ID_TOKEN=$(curl -sSf \
    -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${AZ_AUDIENCE}" | jq -r '.value // empty')
  [[ -n "${AZ_ID_TOKEN}" ]] || return 1
  echo "::add-mask::${AZ_ID_TOKEN}" >&3
  payload=$(cut -d. -f2 <<<"${AZ_ID_TOKEN}" | tr '_-' '/+')
  while (( ${#payload} % 4 )); do payload+="="; done
  AZ_SUBJECT=$(base64 -d <<<"${payload}" 2>/dev/null | jq -r '.sub // empty' 2>/dev/null || true)
}

_az_login_once() {
  _az_id_token || { echo "Could not obtain a GitHub OIDC token" >&2; return 1; }
  az login --service-principal \
    --username        "${AZURE_CLIENT_ID}" \
    --tenant          "${AZURE_TENANT_ID}" \
    --federated-token "${AZ_ID_TOKEN}" \
    --output none &&
  az account set --subscription "${AZURE_SUBSCRIPTION_ID}"
}

# _az_with_retry <label> <relogin: yes|no> <command…>
_az_with_retry() {
  local label="$1" relogin="$2"; shift 2
  local deadline=$(( SECONDS + AZ_RETRY_WINDOW )) attempt=0 err rc
  err=$(mktemp)
  while :; do
    attempt=$(( attempt + 1 ))
    rc=0
    if (( attempt > 1 )) && [[ "${relogin}" == "yes" ]]; then
      { _az_login_once 2>"${err}" && "$@" 2>>"${err}"; } || rc=$?
    else
      "$@" 2>"${err}" || rc=$?
    fi
    if (( rc == 0 )); then
      (( attempt == 1 )) || echo "${label}: succeeded on attempt ${attempt}." >&2
      rm -f "${err}"
      return 0
    fi
    if ! grep -q 'AADSTS700213' "${err}"; then
      cat "${err}" >&2; rm -f "${err}"
      echo "::error::${label} failed on attempt ${attempt} with an error other than" \
        "federated credential propagation (AADSTS700213); not retrying." >&2
      return "${rc}"
    fi
    if (( SECONDS >= deadline )); then
      cat "${err}" >&2; rm -f "${err}"
      echo "::error::${label} still rejected with AADSTS700213 after ${attempt} attempts" \
        "(${AZ_RETRY_WINDOW} s). No federated credential on app registration" \
        "${AZURE_CLIENT_ID} matches subject '${AZ_SUBJECT:-unknown}' (repository" \
        "${GITHUB_REPOSITORY}, environment ${TARGET_ENV:-unknown}): it is missing, has" \
        "a different subject, or has not propagated." >&2
      return "${rc}"
    fi
    echo "  ${label}: attempt ${attempt} rejected with AADSTS700213 (federated credential" \
      "not visible to every Entra ID node yet); retrying in ${AZ_RETRY_DELAY} s" >&2
    sleep "${AZ_RETRY_DELAY}"
  done
}

azure_login() {
  _az_with_retry "Azure login" no _az_login_once
  local rc=$?
  (( rc == 0 )) && echo "Azure login succeeded." >&2
  return "${rc}"
}

az_retry() {
  _az_with_retry "$*" yes "$@"
}
