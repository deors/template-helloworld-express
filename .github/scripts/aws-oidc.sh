# shellcheck shell=bash
# aws-oidc.sh — sourced by deploy-aws.yml to obtain AWS credentials.
#
#   aws_assume_role        assume AWS_ROLE_ARN with the job's GitHub OIDC token
#                          and export the session to later steps
#
# A trust subject added to the role shortly before the deploy can be rejected
# with AccessDenied for a few minutes. Only that error is retried, with a fresh
# GitHub ID token per attempt, until AWS_RETRY_WINDOW seconds have passed since
# the first attempt. Any other error fails at once.
#
# Requires: AWS_ROLE_ARN, AWS_REGION, GITHUB_ENV, and the job's
# id-token: write permission.

AWS_RETRY_WINDOW="${AWS_RETRY_WINDOW:-300}"
AWS_RETRY_DELAY="${AWS_RETRY_DELAY:-20}"
AWS_AUDIENCE="sts.amazonaws.com"
AWS_SUBJECT=""
AWS_ID_TOKEN=""

# Sets AWS_ID_TOKEN to a fresh GitHub OIDC token and AWS_SUBJECT to its subject,
# the value the role's trust policy matches.
_aws_id_token() {
  local payload
  AWS_ID_TOKEN=$(curl -sSf \
    -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${AWS_AUDIENCE}" | jq -r '.value // empty')
  [[ -n "${AWS_ID_TOKEN}" ]] || return 1
  echo "::add-mask::${AWS_ID_TOKEN}"
  payload=$(cut -d. -f2 <<<"${AWS_ID_TOKEN}" | tr '_-' '/+')
  while (( ${#payload} % 4 )); do payload+="="; done
  AWS_SUBJECT=$(base64 -d <<<"${payload}" 2>/dev/null | jq -r '.sub // empty' 2>/dev/null || true)
}

aws_assume_role() {
  local deadline=$(( SECONDS + AWS_RETRY_WINDOW )) attempt=0 creds rc key_id secret session
  while :; do
    attempt=$(( attempt + 1 ))
    _aws_id_token || { echo "::error::Could not obtain a GitHub OIDC token."; return 1; }

    rc=0
    creds=$(aws sts assume-role-with-web-identity \
              --region             "${AWS_REGION}" \
              --role-arn           "${AWS_ROLE_ARN}" \
              --role-session-name  GitHubActions \
              --web-identity-token "${AWS_ID_TOKEN}" \
              --duration-seconds   3600 \
              --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
              --output text 2>&1) || rc=$?

    if (( rc == 0 )); then
      read -r key_id secret session <<<"${creds}"
      echo "::add-mask::${secret}"
      echo "::add-mask::${session}"
      {
        echo "AWS_ACCESS_KEY_ID=${key_id}"
        echo "AWS_SECRET_ACCESS_KEY=${secret}"
        echo "AWS_SESSION_TOKEN=${session}"
        echo "AWS_REGION=${AWS_REGION}"
        echo "AWS_DEFAULT_REGION=${AWS_REGION}"
      } >> "${GITHUB_ENV}"
      echo "Assumed ${AWS_ROLE_ARN##*/} (attempt ${attempt})."
      return 0
    fi

    if ! grep -q 'AccessDenied' <<<"${creds}"; then
      echo "${creds}"
      echo "::error::AssumeRoleWithWebIdentity failed on attempt ${attempt} with an error" \
        "other than AccessDenied; not retrying."
      return "${rc}"
    fi

    if (( SECONDS >= deadline )); then
      echo "${creds}"
      echo "::error::AssumeRoleWithWebIdentity still denied after ${attempt} attempts" \
        "(${AWS_RETRY_WINDOW} s). The trust policy of ${AWS_ROLE_ARN##*/} does not admit" \
        "subject '${AWS_SUBJECT:-unknown}' (repository ${GITHUB_REPOSITORY}, environment" \
        "${TARGET_ENV:-unknown}): it is missing, has a different subject, or has not propagated."
      return "${rc}"
    fi

    echo "  attempt ${attempt}: AccessDenied (trust subject not visible to STS yet);" \
      "retrying in ${AWS_RETRY_DELAY} s"
    sleep "${AWS_RETRY_DELAY}"
  done
}
