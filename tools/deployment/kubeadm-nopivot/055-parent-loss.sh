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

# The loss of the parent and its recovery, No-Pivot: the release is uninstalled
# with the kubeconfig, then installed again with the same values, as on a new
# parent. The child doesn't change during these steps. After them the new
# release manages the child.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

# a copy of the kubeconfig of the child, the one of the release goes with it
cp "${WORK_DIR}/kubeconfig" "${WORK_DIR}/kubeconfig-before"
export KUBECONFIG="${WORK_DIR}/kubeconfig-before"

# the objects of the child lifecycle manager and the anchors in the child
child_state() {
  kubectl -n kube-system get daemonsets,jobs -l kubeadm-child-lifecycle-manager \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.uid} {.metadata.generation}{"\n"}{end}'
  kubectl -n kube-system get pods \
    -l 'component in (kubernetes-kubeadm-anchor, kubernetes-kubeadm-workers-anchor)' \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.uid}{"\n"}{end}'
}
BEFORE=$(child_state)
test -n "${BEFORE}"

# the parent is lost: Flux uninstalls the release
parent -n "${NAMESPACE}" delete helmrelease kubeadm --timeout=10m
test -z "$(parent -n "${NAMESPACE}" get secret kubeadm-service-kubeconfig --ignore-not-found -o name)"
kubectl wait --for=condition=Ready nodes --all --timeout=300s
test "$(child_state)" = "${BEFORE}"

# the same values again: a new kubeconfig, the child is reached with it
./tools/deployment/kubeadm-nopivot/020-child-release.sh
parent -n "${NAMESPACE}" wait secret kubeadm-service-kubeconfig --timeout=300s \
  --for=jsonpath='{.data.child-reached}'
wait_child
if cmp "${WORK_DIR}/kubeconfig" "${WORK_DIR}/kubeconfig-before"; then
  echo "the kubeconfig isn't a new one" >&2
  exit 1
fi
test "$(child_state)" = "${BEFORE}"
