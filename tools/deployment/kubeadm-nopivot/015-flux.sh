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

# Flux on the parent (010-parent.sh), its source and helm controllers, and the
# Helm repositories of the child: the kubeadm chart of this checkout, packaged
# and served on the parent by a plain HTTP server (a ConfigMap with the
# archive and the index), and Cilium.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

: "${FLUX_VERSION:="2.10.0"}"
: "${FLUX_SHA256:="208dd7012c04fedeed5b2d0b6e63df3b15b1c34a381527811685c098bc9f8659"}"
# serves the charts, python3 -m http.server
: "${CHARTS_IMAGE:="docker.io/library/python:3.14.9-slim-trixie"}"
: "${CHARTS_URL:="http://kubeadm-charts.flux-system.svc.cluster.local:8000"}"

tmp=$(mktemp -d)
trap 'rm -rf "${tmp}"' EXIT
curl -fsSL --retry 5 -o "${tmp}/flux.tar.gz" \
  "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/flux_${FLUX_VERSION}_linux_amd64.tar.gz"
echo "${FLUX_SHA256}  ${tmp}/flux.tar.gz" | sha256sum -c --quiet -
tar -xzf "${tmp}/flux.tar.gz" -C "${tmp}" flux
sudo install -m 0755 "${tmp}/flux" /usr/local/bin/flux

flux --kubeconfig "${PARENT_KUBECONFIG}" install --components=source-controller,helm-controller
parent -n flux-system rollout status deployment/source-controller --timeout=300s
parent -n flux-system rollout status deployment/helm-controller --timeout=300s

${HELM} package "${KUBEADM_CHART}" -d "${tmp}/charts"
${HELM} repo index "${tmp}/charts" --url "${CHARTS_URL}"
parent -n flux-system create configmap kubeadm-charts --from-file="${tmp}/charts" \
  --dry-run=client -o yaml | parent apply --server-side -f -
parent -n flux-system apply -f - << EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kubeadm-charts
spec:
  replicas: 1
  selector:
    matchLabels:
      app: kubeadm-charts
  template:
    metadata:
      labels:
        app: kubeadm-charts
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
      containers:
        - name: http
          image: ${CHARTS_IMAGE}
          command: [python3, -m, http.server, "8000", --directory, /charts]
          ports:
            - containerPort: 8000
          readinessProbe:
            tcpSocket:
              port: 8000
          volumeMounts:
            - name: charts
              mountPath: /charts
      volumes:
        - name: charts
          configMap:
            name: kubeadm-charts
---
apiVersion: v1
kind: Service
metadata:
  name: kubeadm-charts
spec:
  selector:
    app: kubeadm-charts
  ports:
    - port: 8000
EOF
parent -n flux-system rollout status deployment/kubeadm-charts --timeout=300s

parent create namespace "${NAMESPACE}" --dry-run=client -o yaml | parent apply -f -
parent -n "${NAMESPACE}" apply -f - << EOF
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: kubeadm
spec:
  interval: 1h
  url: ${CHARTS_URL}
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: cilium
spec:
  interval: 1h
  url: https://helm.cilium.io
EOF
parent -n "${NAMESPACE}" wait helmrepository/kubeadm helmrepository/cilium --for=condition=Ready --timeout=300s
