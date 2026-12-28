{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}

# The CA rotation without downtime (manifests.job_cert_rotation) and the
# renewal of the certificates kubeadm generates (certs.renewal_cronjob)
# over the nodes: the job of the release or the CronJob runs
# certs_rotation_orchestrate on a control plane node, it runs
# certs_rotation_run_step on each node by a job pinned to it.
# It goes after the modules in _modules.tpl: the job mounts only the archives
# with files, and the modules fill them.

#!define: certs_rotation_node_run

# prints the job of the role $1 (master or worker)
_certs_rotation_job() {
  if [ "$1" == "master" ]; then
    cat << 'EOF_ROTATION_JOB'
{{ tuple $envAll "templates/phases/modules/certs/_job-rotation-step.yaml" (tuple $envAll $mainDict "master") | include "kubeadm.bundle.patched_template" }}
EOF_ROTATION_JOB
  else
    cat << 'EOF_ROTATION_JOB'
{{ tuple $envAll "templates/phases/modules/certs/_job-rotation-step.yaml" (tuple $envAll $mainDict "worker") | include "kubeadm.bundle.patched_template" }}
EOF_ROTATION_JOB
  fi
}

# runs certs_rotation_run_step $3 on the node $1 of the role $2 by a job and
# waits for it up to an hour, prints its log if it fails
certs_rotation_node_run() {
  local node="$1" role="$2" step="$3" job status i
  # quoted, the steps 1, 2 and 3 would be numbers
  job=$(_certs_rotation_job "${role}" | sed -e "s|__NODE_NAME__|${node}|" -e "s|__STEP__|\"${step}\"|" |
    kubectl create -n "${NAMESPACE}" -f - -o name)
  for i in $(seq 720); do
    # the API may be unavailable for a while, while a pass restarts it
    status=$(kubectl get -n "${NAMESPACE}" "${job}" -o jsonpath='{.status.succeeded}/{.status.failed}') || true
    case "${status}" in
      1/*) return 0 ;;
      */1) break ;;
    esac
    sleep 5
  done
  echo "certs_rotation_run_step ${step} on ${node}: ${job} didn't succeed" >&2
  kubectl logs -n "${NAMESPACE}" "${job}" --tail=200 >&2 || true
  return 1
}

#!define: certs_rotation_orchestrate
#!needs: CERTS_CA_FILES, _certs_ca_changed, certs_rotation_node_run
{{- $state := printf "%s-cert-rotation" (include "kubeadm.fullname" $envAll) }}
{{- $tokenSecret := printf "%s-cert-rotation-token" (include "kubeadm.fullname" $envAll) }}
{{- $renewal := printf "%s-cert-renewal" (include "kubeadm.fullname" $envAll) }}
{{- $labels := $envAll.Values.anchor.labels }}
{{- $common := printf "%s=%s" $labels.common.node_selector_key $labels.common.node_selector_value }}
{{- $masters := printf "%s,%s=%s" $common $labels.masters.node_selector_key $labels.masters.node_selector_value }}
{{- $workers := printf "%s,!%s" $common $labels.masters.node_selector_key }}
{{- $kubeadmCerts := not (($envAll.Values.certs).apiserver_kubelet_client).crt }}

# prints the actions of the rotation, "<step> <node> <role>" for
# certs_rotation_run_step or "<action> - -" for certs_rotation_orchestrate
# itself. $1 is the files of the node the values change
_certs_rotation_plan() {
  local masters workers first step node
  masters=$(kubectl get nodes -l '{{ $masters }}' -o name | sed 's|^node/||' | sort)
  workers=$(kubectl get nodes -l '{{ $workers }}' -o name | sed 's|^node/||' | sort)
  first=$(echo "${masters}" | head -n 1)
  for step in lock 1; do
    for node in ${masters}; do echo "${step} ${node} master"; done
    for node in ${workers}; do echo "${step} ${node} worker"; done
  done
  echo "publish ${first} master"
  echo "refresh ${first} master"
{{- if $kubeadmCerts }}
  # the workers get the client certificates of kubelet by the TLS bootstrap
  [ -z "${workers}" ] || echo "token - -"
  # all the nodes trust the new CAs, the new CA signs the CSRs of pass 2 from
  # here on. The certificates of the values need no CSR
  for node in ${masters}; do echo "sign ${node} master"; done
{{- end }}
  for node in ${masters}; do echo "2 ${node} master"; done
  for node in ${workers}; do echo "2 ${node} worker"; done
  case "$1" in
{{- if $envAll.Values.certs.rotation.force_sa_refresh }}
    *sa.pub*) echo "refresh ${first} master" ;;
{{- else }}
    *sa.pub*) echo "wait - -" ;;
{{- end }}
  esac
  for node in ${masters}; do echo "3 ${node} master"; done
  for node in ${workers}; do echo "3 ${node} worker"; done
  echo "publish ${first} master"
{{- if $kubeadmCerts }}
  [ -z "${workers}" ] || echo "untoken - -"
{{- end }}
  # the control plane nodes last: the reconcile goes on there at once, and an
  # upgrade restarts the runtime under this job
  for node in ${workers}; do echo "unlock ${node} worker"; done
  for node in ${masters}; do echo "unlock ${node} master"; done
}

# prints the field $1 of the state of the rotation
_certs_rotation_state() {
  kubectl get configmap -n "${NAMESPACE}" {{ $state }} -o jsonpath="{.data.$1}"
}

# certs_rotation_run_step renew on the control plane nodes one by one. Not
# while a CA rotation goes on: the next run renews what it leaves due
_certs_renewal() {
  local node
  if kubectl get configmap -n "${NAMESPACE}" {{ $state }} > /dev/null 2>&1; then
    echo "a CA rotation goes on, the renewal waits for the next run"
    return 0
  fi
  for node in $(kubectl get nodes -l '{{ $masters }}' -o name | sed 's|^node/||' | sort); do
    certs_rotation_node_run "${node}" master renew
  done
}

# the CA rotation without downtime (manifests.job_cert_rotation) from the
# CAs of this control plane node to the ones of the values: the steps of
# certs_rotation_run_step on all the nodes. The state ConfigMap keeps the actions
# and how many of them are done, a rerun goes on from there. kubectl works with
# admin.conf: the token of the pod is signed with the old service account key.
# With renew, the renewal of the certificates kubeadm generates instead
certs_rotation_orchestrate() {
  local target changed actions active finished=0 n=0 step node role token file
  export KUBECONFIG="${ROOTFS}/etc/kubernetes/admin.conf"
  if [ "${1:-}" == "renew" ]; then
    _certs_renewal
    return
  fi
  target=$(for file in "${CERTS_CA_FILES[@]}"; do
    file="${ROOTFS}/run/kubeadm/${file%%:*}"
    # the values may not have it, e.g. ca-peer.crt
    [ ! -f "${file}" ] || cat "${file}"
  done | sha256sum | cut -c1-64)
  if kubectl get configmap -n "${NAMESPACE}" {{ $state }} > /dev/null 2>&1; then
    if [ "$(_certs_rotation_state target)" != "${target}" ]; then
      echo "the values deliver other CAs than the ones of the rotation in progress, put those back" >&2
      return 1
    fi
    actions=$(_certs_rotation_state actions)
    finished=$(_certs_rotation_state done)
  else
    changed=$(_certs_ca_changed "${CERTS_CA_FILES[@]}")
    if [ -z "${changed}" ]; then
      echo "nothing to rotate: the keys of the node match the values"
      return 0
    fi
    actions=$(_certs_rotation_plan "${changed}")
    kubectl create configmap -n "${NAMESPACE}" {{ $state }} \
      --from-literal=target="${target}" --from-literal=actions="${actions}" --from-literal=done=0
  fi

  # the renewal takes the same lock of the node: the one in progress ends
  # first, the next ones see the ConfigMap. It restarts the apiservers, so a
  # failure of kubectl isn't its end
  until active=$(kubectl get cronjob -n "${NAMESPACE}" {{ $renewal }} --ignore-not-found -o jsonpath='{.status.active}') &&
    [ -z "${active}" ]; do
    echo "waiting for the renewal of the certificates"
    sleep 10
  done

  while read -r -u 3 step node role; do
    n=$((n + 1))
    [ "${n}" -gt "${finished}" ] || continue
    echo "=== ${n}: ${step} ${node}"
    case "${step}" in
      token)
        token=$(kubeadm token create --ttl 24h)
        kubectl create secret generic -n "${NAMESPACE}" {{ $tokenSecret }} --from-literal=token="${token}" \
          --dry-run=client -o yaml | kubectl apply -f -
        ;;
      untoken)
        token=$(kubectl get secret -n "${NAMESPACE}" {{ $tokenSecret }} -o jsonpath='{.data.token}' | base64 -d)
        kubeadm token delete "${token%%.*}"
        kubectl delete secret -n "${NAMESPACE}" {{ $tokenSecret }}
        ;;
      wait)
        # kubelet renews the tokens of the pods before 80% of their hour
        sleep 3600
        ;;
      *) certs_rotation_node_run "${node}" "${role}" "${step}" ;;
    esac
    kubectl patch configmap -n "${NAMESPACE}" {{ $state }} --type merge -p "{\"data\":{\"done\":\"${n}\"}}"
  done 3<<< "${actions}"
  kubectl delete configmap -n "${NAMESPACE}" {{ $state }}
  echo "the CAs are rotated"
}
