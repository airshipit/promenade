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

# Cilium deployed to the child by Flux on the parent, the HelmRelease
# cilium-child with the kubeconfig the release on the parent keeps (the Secret
# kubeadm-service-kubeconfig, key value). The child lifecycle manager applies
# the anchors to the child by itself once its API is up. Cilium reaches the
# API by the VIP, plain routing over the overlay network of the nodes, no
# hubble.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

# Helm chart of https://helm.cilium.io
: "${CILIUM_VERSION:="1.20.4"}"

read -r ENDPOINT POD_CIDR < <(python3 -c '
import sys, yaml
values, settings = (yaml.safe_load(open(f)) for f in sys.argv[1:])
endpoint = (settings.get("kubeconfig") or {}).get("controlPlaneEndpoint") or values["kubeconfig"]["controlPlaneEndpoint"]
print(endpoint, values["network"]["pod_cidr"])' "${VALUES}" "${CHILD_SETTINGS}")

parent -n "${NAMESPACE}" apply -f - << EOF
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: cilium-child
spec:
  interval: 1h
  releaseName: cilium
  targetNamespace: kube-system
  storageNamespace: kube-system
  timeout: 15m
  kubeConfig:
    secretRef:
      name: kubeadm-service-kubeconfig
  dependsOn:
    - name: kubeadm
  chart:
    spec:
      chart: cilium
      version: "${CILIUM_VERSION}"
      sourceRef:
        kind: HelmRepository
        name: cilium
  values:
    k8sServiceHost: "${ENDPOINT%:*}"
    k8sServicePort: ${ENDPOINT##*:}
    ipam:
      mode: kubernetes
    routingMode: native
    autoDirectNodeRoutes: true
    ipv4NativeRoutingCIDR: "${POD_CIDR}"
    hubble:
      enabled: false
EOF
reconcile cilium-child 15m
wait_child
helm_test_manifest

# no release of the chart in the child
test -z "$(kubectl -n kube-system get secret -l owner=helm,name=kubeadm -o name)"

# the child: KUBECONFIG of the gate step, the kubeconfig of the release on the
# parent
kubectl get nodes -o wide
kubectl wait --for=condition=Ready nodes --all --timeout=300s
test -z "$(kubectl get nodes -o jsonpath='{.items[*].spec.unschedulable}')"
kubectl -n kube-system wait --for=condition=Ready pods --all --timeout=600s \
  --field-selector=status.phase!=Succeeded
kubectl get pods -A -o wide
