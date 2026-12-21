#!/bin/bash
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Abrupt rotation of the CAs of the child, No-Pivot: the ssh-rebootstrap.sh
# tool of the chart puts new CAs on all the nodes of the child from this node
# (kubeadm generates the rest again, the workers go through the TLS bootstrap
# of kubelet again). The kubeconfig of the parent stops working with the old
# CA: the release on the parent gets the new PKI (020-child-release.sh), its
# secrets builder issues a new admin certificate, and with it Flux applies the
# new PKI to the chart in the child. The anchors wait for the lock of the
# rebootstrap meanwhile: the lock is released once the new PKI is applied,
# then the release in the child gets ready.
#
# API_DOWN=true: the apiservers are stopped first (as with an expired CA, the
# API doesn't work), the rebootstrap mustn't need the API until the control
# plane nodes restart with the new CAs.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

# the key of the gate (the zuul playbook adds it to all the nodes)
: "${SSH_KEY:="${HOME}/.ssh/kubeadm-gate"}"
: "${API_DOWN:="false"}"
: "${APPLY_TIMEOUT:="600"}"
# the kubeconfig of the child built on the parent
export KUBECONFIG="${WORK_DIR}/kubeconfig"

export HELM
export SSH="ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i ${SSH_KEY}"
CLUSTER_ARGS="kubeadm ${KUBEADM_CHART} -f ${VALUES} -f ${CHILD_SETTINGS} -f ${DAY1_VALUES}"

CONTROL_PLANE=$(python3 -c '
import sys, yaml
for node in yaml.safe_load(open(sys.argv[1]))["nodes"]:
    if node["role"] == "control-plane":
        print(node["ip"])' "${CHILD_SETTINGS}")
FIRST_IP=$(head -n 1 <<< "${CONTROL_PLANE}")
ca_sha256() {
  ${SSH} "${FIRST_IP}" sudo sha256sum /etc/kubernetes/pki/ca.crt | cut -d ' ' -f 1
}
fs_hash() {
  kubectl -n kube-system get daemonset kubeadm-service-masters-anchor \
    -o jsonpath='{.spec.template.metadata.annotations.secret-daemonset_fs-hash}'
}

# the new PKI, only the tools are rendered (entrypoint.default is off)
rm -f "${WORK_DIR}/pki-values-rotated.yaml"
# shellcheck disable=SC2086 # CLUSTER_ARGS is a list of arguments
${HELM} template ${CLUSTER_ARGS} \
  --set manifests.secret_tools=true --set entrypoint.default=null \
  | sed -n 's/^ *gen-pki.sh: *\(.*\)/\1/p' | base64 -d \
  | bash -s -- --out-file "${WORK_DIR}/pki-values-rotated.yaml"
test -s "${WORK_DIR}/pki-values-rotated.yaml"
export CHART_ARGS="${CLUSTER_ARGS} -f ${WORK_DIR}/pki-values-rotated.yaml"

# shellcheck disable=SC2086 # CHART_ARGS is a list of arguments
${HELM} template ${CHART_ARGS} \
  --set manifests.secret_tools=true --set entrypoint.default=null \
  | sed -n 's/^ *ssh-rebootstrap.sh: *\(.*\)/\1/p' | base64 -d > "${WORK_DIR}/ssh-rebootstrap.sh"
test -s "${WORK_DIR}/ssh-rebootstrap.sh"

CA_BEFORE=$(ca_sha256)
FS_BEFORE=$(fs_hash)

# kubelet stopped first: it doesn't start the apiservers again. The containers
# are stopped before the sandbox, as static_pods_stop does: stopp waits for them
# up to its RPC timeout, and the apiserver may ignore SIGTERM for a minute (the
# first --timeout is the RPC timeout, the second the time before SIGKILL)
if [ "${API_DOWN}" = "true" ]; then
  for ip in ${CONTROL_PLANE}; do
    ${SSH} "${ip}" 'sudo systemctl stop kubelet &&
      for pod in $(sudo crictl pods -q --namespace kube-system --label component=kube-apiserver); do
        sudo crictl ps -q --pod "${pod}" | xargs -r sudo crictl --timeout 90s stop --timeout 60 &&
          sudo crictl --timeout 60s stopp "${pod}" || exit 1
      done'
  done
  if kubectl get --raw /livez --request-timeout=10s; then
    echo "the API is still up" >&2
    exit 1
  fi
fi

bash "${WORK_DIR}/ssh-rebootstrap.sh" --refresh-sa-in-selected-pods
test "$(ca_sha256)" != "${CA_BEFORE}"

# the release on the parent with the new PKI: a new kubeconfig
mv "${WORK_DIR}/pki-values.yaml" "${WORK_DIR}/pki-values-old.yaml"
mv "${WORK_DIR}/pki-values-rotated.yaml" "${WORK_DIR}/pki-values.yaml"
export CHART_ARGS="${CLUSTER_ARGS} -f ${WORK_DIR}/pki-values.yaml"
./tools/deployment/kubeadm-nopivot/020-child-release.sh
kubectl get nodes -o wide

# the chart in the child with the new PKI: not ready until the lock is
# released, so the reconcile isn't waited for, only its new files
parent -n "${NAMESPACE}" annotate --overwrite helmrelease kubeadm-child \
  reconcile.fluxcd.io/requestedAt="$(date +%s)"
END=$(($(date +%s) + APPLY_TIMEOUT))
until fs=$(fs_hash) && [ -n "${fs}" ] && [ "${fs}" != "${FS_BEFORE}" ]; do
  if [ "$(date +%s)" -gt "${END}" ]; then
    echo "Timed out waiting for the new PKI in the chart of the child" >&2
    exit 1
  fi
  sleep 5
done
bash "${WORK_DIR}/ssh-rebootstrap.sh" -- backup remove
reconcile_child
helm_test_manifest

kubectl wait --for=condition=Ready nodes --all --timeout=300s
# all the static pods restarted at once with the new PKI: etcd and the
# apiservers take a while to be ready again
kubectl -n kube-system wait --for=condition=Ready pod -l tier=control-plane --timeout=300s
