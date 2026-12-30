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

# The pivot and the return to No-Pivot. One release manages the child, either
# on the parent or in the child itself. The pivot: the release on the parent
# stops managing the child and only keeps the kubeconfig, a release with the
# same values is installed in the child and adopts the anchors without a
# restart. The return: the release in the child is uninstalled first, then the
# one on the parent installs the anchors again. The static pods of the control
# plane don't change during these steps.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

# the pods of the anchors in the child
anchors() {
  kubectl -n kube-system get pods \
    -l 'component in (kubernetes-kubeadm-anchor, kubernetes-kubeadm-workers-anchor)' \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.uid}{"\n"}{end}'
}
# the static pods of the child
control_plane() {
  kubectl -n kube-system get pods -l tier=control-plane \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.uid}{"\n"}{end}'
}
ANCHORS=$(anchors)
CONTROL_PLANE=$(control_plane)
test -n "${ANCHORS}"
test -n "${CONTROL_PLANE}"

# the pivot: the release on the parent only keeps the kubeconfig, the anchors
# stay in the child and aren't installed on the parent
{
  sed -e '/^  job_cert_rotation:/d' -e '/^  secret_child_manifests:/d' "${ON_PARENT_VALUES}"
  for gate in secret_child_manifests daemonset_masters daemonset_workers configmap_bin rbac_anchor \
    etcd_service cronjob_cert_renewal job_cert_rotation helm_test; do
    echo "  ${gate}: false"
  done
} > "${WORK_DIR}/kubeconfig-only.yaml"
values_secret on-parent "${WORK_DIR}/kubeconfig-only.yaml"
reconcile kubeadm 15m
test -z "$(parent -n "${NAMESPACE}" get secret kubeadm-service-child-manifests --ignore-not-found -o name)"
test -z "$(parent -n "${NAMESPACE}" get daemonsets -o name)"
child_kubeconfig
test "$(anchors)" = "${ANCHORS}"

# the release in the child: the objects exist already, --take-ownership adopts
# them, --force-conflicts sets the fields the child lifecycle manager owns
${HELM} upgrade --install kubeadm "${KUBEADM_CHART}" --namespace kube-system \
  -f "${VALUES}" -f "${CHILD_SETTINGS}" -f "${DAY1_VALUES}" -f "${WORK_DIR}/pki-values.yaml" \
  --set manifests.job_cert_rotation=true --take-ownership --force-conflicts
kubectl -n kube-system rollout status daemonset/kubeadm-service-masters-anchor --timeout=300s
kubectl -n kube-system rollout status daemonset/kubeadm-service-workers-anchor --timeout=300s
${HELM} test kubeadm --namespace kube-system --logs --timeout 10m
test "$(anchors)" = "${ANCHORS}"

# the return: wait until the anchors are gone, or the parent would apply its
# changes to the objects being deleted
${HELM} uninstall kubeadm --namespace kube-system --cascade foreground --wait --timeout 15m
test -z "$(anchors)"
kubectl wait --for=condition=Ready nodes --all --timeout=300s
test "$(control_plane)" = "${CONTROL_PLANE}"

values_secret on-parent "${ON_PARENT_VALUES}"
reconcile_child
test -n "$(anchors)"
test -z "$(kubectl -n kube-system get secret -l owner=helm,name=kubeadm -o name)"
test "$(control_plane)" = "${CONTROL_PLANE}"
