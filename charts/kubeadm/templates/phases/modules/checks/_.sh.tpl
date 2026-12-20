{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}

# Other modules define their checks with check_result, check_run runs them by
# name.

#!define: CHECK_FAILURES
CHECK_FAILURES=0

#!define: check_result
#!needs: CHECK_FAILURES
# logs "check <status> <check> <message>", the status is OK, SKIP, WARN or
# FAIL; only FAIL fails check_run
check_result() {
  local status="$1"
  shift
  echo "check ${status} $*"
  if [ "${status}" = "FAIL" ]; then
    CHECK_FAILURES=$((CHECK_FAILURES + 1))
  fi
  return 0
}

#!define: check_attempts
# runs "$@" until it succeeds, 2 seconds apart for up to checks.attempts times
# 2 seconds: a deadline, so slow attempts don't stretch it
check_attempts() {
  local end=$((SECONDS + {{ mul 2 ($envAll.Values.checks.attempts | int) }}))
  until "$@"; do
    [ "${SECONDS}" -ge "${end}" ] && return 1
    sleep 2
  done
}

#!define: check_api
#!needs: check_attempts, check_result

# checks only the liveness of the endpoint, its certificate isn't verified
_check_livez() {
  curl -ksf --max-time 5 "$1" > /dev/null 2>&1
}

# checks that the node reaches the API through the control plane endpoint
check_api() {
  local url="https://{{ $envAll.Values.kubeconfig.controlPlaneEndpoint }}/livez"
  if check_attempts _check_livez "${url}"; then
    check_result OK api "${url}"
  else
    check_result FAIL api "${url}: not live"
  fi
  return 0
}

#!define: check_static_pods
#!needs: check_attempts, check_result

# 0 if the ready sandbox of the static pod $1 on the node runs its manifest $2
# (created after the manifest was written: the manifests are written only when
# they change) and the mirror pod of kube-system in the API is the one of the
# sandbox (kubernetes.io/config.mirror is the uid of the sandbox, the hash of
# the manifest), isn't being deleted and is ready
_check_mirror_pod() {
  local pods uid created mirror ready deleting
  pods=$(crictl pods --name "^$1\$" --namespace kube-system --state ready -o yaml)
  uid=$(sed -n 's/^ *uid: *//p' <<< "${pods}" | head -n 1)
  created=$(sed -n 's/^ *createdAt: *"\{0,1\}\([0-9]*\)"\{0,1\}$/\1/p' <<< "${pods}" | head -n 1)
  read -r mirror ready deleting <<< "$(kubectl -n kube-system get pod "$1" \
    -o jsonpath='{.metadata.annotations.kubernetes\.io/config\.mirror} {.status.conditions[?(@.type=="Ready")].status} {.metadata.deletionTimestamp}' 2> /dev/null)"
  [ -n "${uid}" ] && [ -n "${created}" ] && [ "${created}" -ge "$(date -r "$2" +%s%N)" ] &&
    [ "${mirror}" = "${uid}" ] && [ "${ready}" = True ] && [ -z "${deleting}" ]
}

# checks that the API shows the static pods of the node as they run, e.g.
# after a restore from a snapshot with the mirror pods of the old ones. Checks
# the pods of checks.static_pods, each named as its manifest. The kubelet runs
# no pod for an empty manifest, e.g. the ones Airship left truncated
check_static_pods() {
  local name manifest pod
  for name in {{ $envAll.Values.checks.static_pods | join " " }}; do
    manifest="${ROOTFS}/etc/kubernetes/manifests/${name}.yaml"
    [ -s "${manifest}" ] || continue
    pod="${name}-${NODE_NAME}"
    if check_attempts _check_mirror_pod "${pod}" "${manifest}"; then
      check_result OK static-pods "${pod}"
    else
      check_result FAIL static-pods "${pod}: the mirror pod isn't the one running on the node or isn't ready"
    fi
  done
  return 0
}

#!define: check_run
#!needs: CHECK_FAILURES, check_api
# runs the given checks (default: check_api) and fails if any of them failed
check_run() {
  local check
  [ $# -gt 0 ] || set -- check_api
  CHECK_FAILURES=0
  for check in "$@"; do
    "${check}"
  done
  if [ "${CHECK_FAILURES}" -gt 0 ]; then
    echo "checks: ${CHECK_FAILURES} failed" >&2
    return 1
  fi
  echo "checks passed"
}
