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

# The kube-vip VIP moves: the static pod of the leader is taken away, another
# control plane node takes the Lease and the address, the API answers through
# it. Then the static pod is put back.

set -exo pipefail

: "${WORK_DIR:="${HOME}/kubeadm-gate"}"
: "${NODES:="${WORK_DIR}/nodes.yaml"}"
# the key of the gate (the zuul playbook adds it to all the nodes)
: "${SSH_KEY:="${HOME}/.ssh/kubeadm-gate"}"
: "${FAILOVER_TIMEOUT:="300"}"

SSH="ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i ${SSH_KEY}"
MANIFEST=/etc/kubernetes/manifests/kube-vip.yaml
# the VIP: the control plane endpoint of the kubeconfig of the gate
VIP=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' | sed 's|^https://\([^:/]*\).*|\1|')
test -n "${VIP}"

# the node holding the VIP, empty while the API doesn't answer through it
leader() {
  kubectl -n kube-system get lease plndr-cp-lock -o jsonpath='{.spec.holderIdentity}' 2>/dev/null || true
}

LEADER=$(leader)
test -n "${LEADER}"
LEADER_IP=$(python3 -c '
import sys, yaml
for node in yaml.safe_load(open(sys.argv[1]))["nodes"]:
    if node["name"] == sys.argv[2]:
        print(node["ip"])' "${NODES}" "${LEADER}")
test -n "${LEADER_IP}"

${SSH} "${LEADER_IP}" "sudo mv ${MANIFEST} /etc/kubernetes/kube-vip.yaml.failover"

END=$(($(date +%s) + FAILOVER_TIMEOUT))
until NEW_LEADER=$(leader) && [ -n "${NEW_LEADER}" ] && [ "${NEW_LEADER}" != "${LEADER}" ]; do
  if [ "$(date +%s)" -gt "${END}" ]; then
    echo "Timed out waiting for another holder of the VIP than ${LEADER}" >&2
    exit 1
  fi
  sleep 1
done
kubectl get --raw /livez

# The connections through the VIP to the old holder hang till the health checks
# of their clients (~45s, a node goes Unknown meanwhile): the address is gone,
# nothing resets them. Closed there (the VIP is their local address, of the
# local clients too), they get a reset and reconnect through the new holder
${SSH} "${LEADER_IP}" "sudo ss -K src ${VIP}"

${SSH} "${LEADER_IP}" "sudo mv /etc/kubernetes/kube-vip.yaml.failover ${MANIFEST}"
# the mirror pod appears once kubelet starts the static pod again
END=$(($(date +%s) + FAILOVER_TIMEOUT))
until kubectl -n kube-system wait --for=condition=Ready pod "kube-vip-${LEADER}" --timeout=10s; do
  if [ "$(date +%s)" -gt "${END}" ]; then
    echo "Timed out waiting for kube-vip on ${LEADER}" >&2
    exit 1
  fi
  sleep 5
done
