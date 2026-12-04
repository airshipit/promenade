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

# Day 2 upgrade of the child to the next Kubernetes minor version, No-Pivot:
# the version (day2/upgrade.yaml) goes to the Secret values-day2-upgrade, Flux
# applies it to the chart in the child, then to the release on the parent (its
# secrets builder takes the kubeadm of the new version). The checks of
# 070-day2-upgrade.sh: the anchors upgrade the control plane, the addons, the
# kubelets and CRI-O.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

: "${UPGRADE_TIMEOUT:="2400"}"

VERSION=$(python3 -c \
  'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["cluster_config"]["kubernetesVersion"])' \
  "${DAY2_DIR}/upgrade.yaml")
CRIO_VERSION=$(python3 -c \
  'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["binaries"]["cri"]["version"])' \
  "${DAY2_DIR}/upgrade.yaml")

values_secret day2-upgrade "${DAY2_DIR}/upgrade.yaml"
reconcile_child
helm_test_manifest -f "${DAY2_DIR}/reconfigure.yaml" -f "${DAY2_DIR}/upgrade.yaml"

image_tags() {
  kubectl -n kube-system get pods -l "$1" \
    -o jsonpath='{range .items[*]}{.spec.containers[0].image}{"\n"}{end}' | sed 's/.*://' | sort -u
}

upgraded() {
  [[ "$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' | sort -u)" \
    == "${VERSION}" ]] || return 1
  local component runtimes
  for component in kube-apiserver kube-controller-manager kube-scheduler kube-proxy; do
    [[ "$(image_tags "component=${component}")" == "${VERSION}" ]] || \
      [[ "$(image_tags "k8s-app=${component}")" == "${VERSION}" ]] || return 1
  done
  runtimes=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.containerRuntimeVersion}{"\n"}{end}' | sort -u)
  [[ "${runtimes}" == "cri-o://${CRIO_VERSION#v}" ]]
}

END=$(($(date +%s) + UPGRADE_TIMEOUT))
until upgraded; do
  if [[ "$(date +%s)" -gt "${END}" ]]; then
    echo "Timed out waiting for the upgrade to ${VERSION}" >&2
    exit 1
  fi
  kubectl get nodes -o wide || true
  sleep 30
done

kubectl version
kubectl -n kube-system rollout status daemonset/kube-proxy --timeout=300s
kubectl -n kube-system rollout status deployment/coredns --timeout=300s
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl get --raw /livez

./tools/deployment/kubeadm-nopivot/020-child-release.sh
