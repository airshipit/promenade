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

# Day 2 reconfiguration of the child, No-Pivot: the change of the values
# (day2/reconfigure.yaml) goes to the Secret values-day2-reconfigure, Flux
# applies it to the chart in the child, then to the release on the parent.
# The checks of 060-day2-reconfigure.sh: the anchors apply it to the control
# plane (kubeadm upgrade node) and upgrade kube-vip.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

values_secret day2-reconfigure "${DAY2_DIR}/reconfigure.yaml"
reconcile_child
helm_test_manifest -f "${DAY2_DIR}/reconfigure.yaml"

NODE_PORT_RANGE=$(python3 -c \
  'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["network"]["service_node_port_range"])' \
  "${DAY2_DIR}/reconfigure.yaml")
CONTROL_PLANE=$(kubectl get nodes -l kubernetes-apiserver=enabled -o jsonpath='{.items[*].metadata.name}')
for name in ${CONTROL_PLANE}; do
  kubectl -n kube-system wait --for=condition=Ready pod --timeout=300s \
    -l component=kube-apiserver --field-selector "spec.nodeName=${name}"
  kubectl -n kube-system get pod "kube-apiserver-${name}" \
    -o jsonpath='{range .spec.containers[0].command[*]}{@}{"\n"}{end}' | \
    grep -Fx -- "--service-node-port-range=${NODE_PORT_RANGE}"
done

# the anchors upgrade the static pod of kube-vip on the control plane nodes
VIP_IMAGE=$(python3 -c \
  'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["images"]["tags"]["kube_vip"])' \
  "${DAY2_DIR}/reconfigure.yaml")
for name in ${CONTROL_PLANE}; do
  kubectl -n kube-system wait --timeout=300s pod "kube-vip-${name}" \
    --for=jsonpath='{.spec.containers[0].image}'="${VIP_IMAGE}"
  kubectl -n kube-system wait --timeout=300s pod "kube-vip-${name}" --for=condition=Ready
done
kubectl get --raw /livez

./tools/deployment/kubeadm-nopivot/020-child-release.sh
