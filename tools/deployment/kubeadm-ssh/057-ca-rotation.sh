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

# The CA rotation without downtime (manifests.job_cert_rotation): the chart
# in the cluster gets new CAs and service account key (the catalog of
# 035-generate-catalog.sh, as helm upgrade would do), the job of the release
# rotates them over the nodes; full: the other certificates are issued from
# the new CAs (gen-pki-full.sh).
#
# DAY2=true: the same change of the values brings the reconfiguration and the
# upgrade of day 2 (day2/*.yaml). The reconcile waits for the rotation, then
# applies them, 060-day2-reconfigure.sh and 070-day2-upgrade.sh check it.
#
# Meanwhile /version is requested every second through the control plane
# endpoint, a failed request fails the step. Not /readyz: a stopping
# apiserver fails it on purpose while it still serves, until haproxy takes it
# out.

set -exo pipefail

: "${WORK_DIR:="${HOME}/kubeadm-gate"}"
: "${KUBEADM_CHART:="./charts/kubeadm"}"
: "${NODES:="${WORK_DIR}/nodes.yaml"}"
# the Kubernetes version till day 2
: "${DAY1_VALUES:="./tools/deployment/kubeadm/day1/version.yaml"}"
: "${CATALOG:="${WORK_DIR}/catalog"}"
: "${HELM:="helm"}"
# the reference orchestration: ca or full
: "${ORCHESTRATION:="ca"}"
# the values of the cluster: the reference orchestration
: "${VALUES:="${KUBEADM_CHART}/overrides/reference/orchestration-ssh-${ORCHESTRATION}.yaml"}"
: "${ROTATION_TIMEOUT:="3600"}"
: "${ANCHOR_TIMEOUT:="1800"}"
: "${DAY2:="false"}"
: "${DAY2_DIR:="./tools/deployment/kubeadm/day2"}"

CLUSTER_ARGS="kubeadm ${KUBEADM_CHART} -f ${VALUES} -f ${NODES} -f ${DAY1_VALUES}"
PKI="${WORK_DIR}/pki-values-rotated.yaml"
LOST="${WORK_DIR}/rotation-lost-requests"
# admin.conf trusts the old and the new CAs during the rotation
KUBECTL="sudo kubectl --kubeconfig /etc/kubernetes/admin.conf"

# the tool $1 of the chart, only the tools are rendered (entrypoint.default is
# off)
tool() {
  # shellcheck disable=SC2086 # CLUSTER_ARGS is a list of arguments
  ${HELM} template ${CLUSTER_ARGS} \
    --set manifests.secret_tools=true --set entrypoint.default=null \
    | sed -n "s/^ *$1: *\(.*\)/\1/p" | base64 -d
}

rm -f "${PKI}"
tool gen-pki.sh | bash -s -- --out-file "${PKI}"
[ "${ORCHESTRATION}" != full ] || tool gen-pki-full.sh | bash -s -- --out-file "${PKI}"

# the probe trusts the old and the new CA
SERVER=$(kubectl config view -o jsonpath='{.clusters[0].cluster.server}')
sudo cat /etc/kubernetes/pki/ca.crt > "${WORK_DIR}/rotation-ca.crt"
python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["certs"]["ca"]["crt"], end="")' \
  "${PKI}" >> "${WORK_DIR}/rotation-ca.crt"
rm -f "${LOST}"
(
  set +x
  while true; do
    curl -sf --max-time 5 --cacert "${WORK_DIR}/rotation-ca.crt" "${SERVER}/version" > /dev/null ||
      date -u +%T >> "${LOST}"
    sleep 1
  done
) > /dev/null 2>&1 &
PROBE=$!
trap 'kill "${PROBE}" 2> /dev/null || true' EXIT

CA_BEFORE=$(sudo sha256sum /etc/kubernetes/pki/ca.crt | cut -d ' ' -f 1)
ETCD_CA_BEFORE=$(sudo sha256sum /etc/kubernetes/pki/etcd/ca.crt | cut -d ' ' -f 1)
mv "${WORK_DIR}/pki-values.yaml" "${WORK_DIR}/pki-values-old.yaml"
mv "${PKI}" "${WORK_DIR}/pki-values.yaml"
day2_args=()
[ "${DAY2}" != true ] || day2_args=(-f "${DAY2_DIR}/reconfigure.yaml" -f "${DAY2_DIR}/upgrade.yaml")
./tools/deployment/kubeadm/035-generate-catalog.sh "${day2_args[@]}" --set manifests.job_cert_rotation=true
JOB=$(sed -n 's/^  name: \(kubeadm-service-cert-rotation-orchestrator-[0-9a-f]\{8\}\)$/\1/p' "${CATALOG}/kubeadm/kubeadm.yaml")
test -n "${JOB}"
kubectl apply -k "${CATALOG}/kubeadm" --server-side --force-conflicts

end=$(($(date +%s) + ROTATION_TIMEOUT))
while true; do
  status=$(${KUBECTL} -n kube-system get job "${JOB}" -o jsonpath='{.status.succeeded}/{.status.failed}') || true
  case "${status}" in
    1/* | */1) break ;;
  esac
  [ "$(date +%s)" -lt "${end}" ] || break
  # soon after the job: with DAY2 the reconcile restarts the apiservers next
  sleep 5
done
kill "${PROBE}"
${KUBECTL} -n kube-system logs "job/${JOB}" | tee "${WORK_DIR}/rotation.log"
grep -qx "the CAs are rotated" "${WORK_DIR}/rotation.log"
test "$(sudo sha256sum /etc/kubernetes/pki/ca.crt | cut -d ' ' -f 1)" != "${CA_BEFORE}"
test "$(sudo sha256sum /etc/kubernetes/pki/etcd/ca.crt | cut -d ' ' -f 1)" != "${ETCD_CA_BEFORE}"
# the admin of the new CA, the credentials embedded
( umask 077; sudo kubectl --kubeconfig /etc/kubernetes/admin.conf config view --raw --flatten > "${HOME}/.kube/config" )
# with DAY2 the reconcile restarts the apiservers and the VIP meanwhile, kubectl
# may lose its connection
end=$(($(date +%s) + ANCHOR_TIMEOUT))
for role in masters workers; do
  until kubectl -n kube-system rollout status "daemonset/kubeadm-service-${role}-anchor" --timeout=60s; do
    [ "$(date +%s)" -lt "${end}" ]
    sleep 5
  done
done
kubectl wait --for=condition=Ready nodes --all --timeout=300s

if [ "${DAY2}" = true ]; then
  # the same values: nothing changes, only the checks
  ./tools/deployment/kubeadm/060-day2-reconfigure.sh -f "${DAY2_DIR}/upgrade.yaml" --set manifests.job_cert_rotation=true
  ./tools/deployment/kubeadm/070-day2-upgrade.sh --set manifests.job_cert_rotation=true
fi

# the last one, so that a lost request doesn't hide the result of day 2
if [ -s "${LOST}" ]; then
  echo "the API didn't answer during the rotation at:" >&2
  cat "${LOST}" >&2
  exit 1
fi
