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

# The release of the child on the parent, the HelmRelease kubeadm (lib.sh)
# with the values of the child and child-on-parent.yaml: the secrets builder
# builds the kubeconfig of the child (the VIP) with an admin client
# certificate it issues with the CA of the values; the phase-runner scripts of
# the nodes and the tools wait for the provisioning (030-provision.sh). The
# PKI of the child (gen-pki.sh of the chart) is generated first unless it
# exists. Run again after a change of the values (the rotation, day 2).
#
# The release is ready once the builder is: a new CA or endpoint restarts it,
# it isn't ready until it built the kubeconfig. The kubeconfig goes to
# ${WORK_DIR}/kubeconfig for the steps of the gate reaching the child.

set -exo pipefail

source ./tools/deployment/kubeadm-nopivot/lib.sh

: "${ON_PARENT_VALUES:="./tools/deployment/kubeadm-nopivot/child-on-parent.yaml"}"

if [ ! -s "${WORK_DIR}/pki-values.yaml" ]; then
  ${HELM} template kubeadm "${KUBEADM_CHART}" -f "${VALUES}" -f "${CHILD_SETTINGS}" -f "${DAY1_VALUES}" \
    --set manifests.secret_tools=true --set entrypoint.default=null \
    | sed -n 's/^ *gen-pki.sh: *\(.*\)/\1/p' | base64 -d \
    | bash -s -- --out-file "${WORK_DIR}/pki-values.yaml"
  test -s "${WORK_DIR}/pki-values.yaml"
fi

values_secret orchestration "${VALUES}"
values_secret settings "${CHILD_SETTINGS}"
values_secret version "${DAY1_VALUES}"
values_secret pki "${WORK_DIR}/pki-values.yaml"
values_secret on-parent "${ON_PARENT_VALUES}"

CHART_VERSION=$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["version"])' \
  "${KUBEADM_CHART}/Chart.yaml")
parent -n "${NAMESPACE}" apply -f - << EOF
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: kubeadm
spec:
  interval: 1h
  releaseName: kubeadm
  timeout: 15m
  chart:
    spec:
      chart: kubeadm
      version: "${CHART_VERSION}"
      sourceRef:
        kind: HelmRepository
        name: kubeadm
  valuesFrom:
$(values_from)
    - {kind: Secret, name: values-on-parent, valuesKey: values.yaml}
EOF
reconcile kubeadm 15m

( umask 077
  parent -n "${NAMESPACE}" get secret kubeadm-service-kubeconfig -o jsonpath='{.data.value}' \
    | base64 -d > "${WORK_DIR}/kubeconfig" )
test -s "${WORK_DIR}/kubeconfig"
