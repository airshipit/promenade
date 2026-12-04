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

# The parent cluster on this node, bootstrapped over ssh by the ssh-bootstrap.sh
# tool of the chart (030-ssh-bootstrap.sh of the 5 node gates with a work
# directory of its own), then its catalog like any cluster of the chart:
# Calico and the chart in kube-system. One node: the workers anchor has
# nothing to roll out.

set -exo pipefail

: "${PARENT_DIR:="${HOME}/kubeadm-parent"}"

WORK_DIR="${PARENT_DIR}" ./tools/deployment/kubeadm-ssh/030-ssh-bootstrap.sh

mkdir -p "${HOME}/.kube"
( umask 077; sudo kubectl --kubeconfig /etc/kubernetes/admin.conf config view --raw --flatten > "${HOME}/.kube/config" )
kubectl get nodes -o wide

WORK_DIR="${PARENT_DIR}" CNI=calico ./tools/deployment/kubeadm/035-generate-catalog.sh
kubectl apply -k "${PARENT_DIR}/catalog" --server-side --force-conflicts
kubectl -n kube-system rollout status daemonset/calico-node --timeout=600s
kubectl -n kube-system rollout status deployment/calico-kube-controllers --timeout=600s
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl -n kube-system rollout status daemonset/kubeadm-service-masters-anchor --timeout=1800s
kubectl -n kube-system wait --for=condition=Ready pods --all --timeout=600s \
  --field-selector=status.phase!=Succeeded
kubectl get pods -A -o wide
