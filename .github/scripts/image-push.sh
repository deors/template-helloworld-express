# shellcheck shell=bash
# image-push.sh — sourced by ci.yml to push the container image to the registry.
#
#   push_image <image:tag>   docker push, retrying a transient registry refusal
#
# The push that creates a new GHCR package can be refused with a bare `denied`
# after every layer has uploaded; the package exists a moment later and the
# same push then succeeds. Only that refusal is retried, up to
# IMAGE_PUSH_ATTEMPTS attempts, waiting IMAGE_PUSH_DELAY seconds and doubling
# the wait after each attempt. Any other error fails at once, including
# `permission_denied`, which GHCR returns when the package belongs to another
# repository and which no retry can fix.

IMAGE_PUSH_ATTEMPTS="${IMAGE_PUSH_ATTEMPTS:-3}"
IMAGE_PUSH_DELAY="${IMAGE_PUSH_DELAY:-10}"

push_image() {
  local ref="$1" attempt=0 delay="${IMAGE_PUSH_DELAY}" rc out
  out=$(mktemp)
  while :; do
    attempt=$(( attempt + 1 ))
    rc=0
    docker push "${ref}" > "${out}" 2>&1 || rc=$?
    cat "${out}"

    if (( rc == 0 )); then
      (( attempt > 1 )) && echo "Pushed ${ref} on attempt ${attempt}."
      rm -f "${out}"
      return 0
    fi

    if ! grep -qxE '(error from registry: )?denied' "${out}" || grep -q 'permission_denied' "${out}"; then
      echo "::error::docker push of ${ref} failed on attempt ${attempt} with an error" \
        "other than a transient registry refusal; not retrying."
      rm -f "${out}"
      return "${rc}"
    fi

    if (( attempt >= IMAGE_PUSH_ATTEMPTS )); then
      echo "::error::docker push of ${ref} still refused by the registry (denied)" \
        "after ${attempt} attempts."
      rm -f "${out}"
      return "${rc}"
    fi

    echo "  attempt ${attempt}: registry refused the push (denied);" \
      "retrying in ${delay} s"
    sleep "${delay}"
    delay=$(( delay * 2 ))
  done
}
