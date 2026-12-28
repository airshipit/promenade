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

# Rotation of the CAs of the child without downtime, No-Pivot: the release on
# the parent gets the new PKI, its child lifecycle manager runs the rotation in
# the child in two parts and changes its own access (the kubeconfig) between
# them. Nothing reaches the nodes but the API of the child, ssh only checks the
# result.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

# the key of the gate (the zuul playbook adds it to all the nodes)
: "${SSH_KEY:="${HOME}/.ssh/kubeadm-gate"}"
# the kubeconfig of the child kept on the parent
export KUBECONFIG="${WORK_DIR}/kubeconfig"

SSH="ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i ${SSH_KEY}"
CONTROL_PLANE=$(python3 -c '
import sys, yaml
for node in yaml.safe_load(open(sys.argv[1]))["nodes"]:
    if node["role"] == "control-plane":
        print(node["ip"])' "${CHILD_SETTINGS}")
# the CAs of the control plane nodes, without the repeated ones
ca_sha256() {
  local ip
  for ip in ${CONTROL_PLANE}; do
    ${SSH} "${ip}" sudo sha256sum "$1" < /dev/null
  done | cut -d ' ' -f 1 | sort -u
}
CA=/etc/kubernetes/pki/ca.crt
ETCD_CA=/etc/kubernetes/pki/etcd/ca.crt

# the new PKI, only the tools are rendered (entrypoint.default is off)
rm -f "${WORK_DIR}/pki-values-rotated.yaml"
${HELM} template kubeadm "${KUBEADM_CHART}" -f "${VALUES}" -f "${CHILD_SETTINGS}" -f "${DAY1_VALUES}" \
  --set manifests.secret_tools=true --set entrypoint.default=null \
  | sed -n 's/^ *gen-pki.sh: *\(.*\)/\1/p' | base64 -d \
  | bash -s -- --out-file "${WORK_DIR}/pki-values-rotated.yaml"
test -s "${WORK_DIR}/pki-values-rotated.yaml"

CA_BEFORE=$(ca_sha256 "${CA}")
ETCD_CA_BEFORE=$(ca_sha256 "${ETCD_CA}")
cp "${WORK_DIR}/kubeconfig" "${WORK_DIR}/kubeconfig-old"
mv "${WORK_DIR}/pki-values.yaml" "${WORK_DIR}/pki-values-old.yaml"
mv "${WORK_DIR}/pki-values-rotated.yaml" "${WORK_DIR}/pki-values.yaml"
values_secret pki "${WORK_DIR}/pki-values.yaml"
reconcile_child
helm_test_manifest

# one new CA on all the control plane nodes
for ca in "${CA_BEFORE} $(ca_sha256 "${CA}")" "${ETCD_CA_BEFORE} $(ca_sha256 "${ETCD_CA}")"; do
  read -r before after more <<< "${ca//$'\n'/ }"
  test -n "${after}"
  test -z "${more}"
  test "${before}" != "${after}"
done
# the job of the second part is the one left
JOB=$(kubectl -n kube-system get jobs -l kubeadm-child-lifecycle-manager -o name)
kubectl -n kube-system logs "${JOB}" | tee "${WORK_DIR}/rotation.log"
grep -qx "the CAs are rotated" "${WORK_DIR}/rotation.log"
# the kubeconfig is a new one, the old one doesn't work anymore
kubectl get nodes -o wide
if kubectl --kubeconfig "${WORK_DIR}/kubeconfig-old" get nodes; then
  echo "the kubeconfig of the old CA still works" >&2
  exit 1
fi

kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl -n kube-system wait --for=condition=Ready pod -l tier=control-plane --timeout=300s
