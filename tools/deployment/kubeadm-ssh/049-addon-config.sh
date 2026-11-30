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

# The addons of the full orchestration have the configuration of its values:
# the kubeadm patch of the CoreDNS Deployment (memory limit) after kubeadm init
# and kubeadm upgrade, and the KubeProxyConfiguration (metrics on all the
# addresses of the node).

set -exo pipefail

: "${WORK_DIR:="${HOME}/kubeadm-gate"}"
: "${NODES:="${WORK_DIR}/nodes.yaml"}"

kubectl -n kube-system rollout status deployment coredns --timeout=600s
test "$(kubectl -n kube-system get deployment coredns \
  -o jsonpath='{.spec.template.spec.containers[?(@.name=="coredns")].resources.limits.memory}')" = 256Mi

IP=$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["nodes"][0]["ip"])' "${NODES}")
metrics=$(curl -fsS --retry 10 --retry-delay 6 --retry-all-errors "http://${IP}:10249/metrics")
grep -q '^kubeproxy_' <<< "${metrics}"
