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

# The renewal of the certificates without downtime, the CAs stay. ca: the
# CronJob of the renewal (certs.renewal_cronjob) runs at once with all
# the certificates due (days 400, kubeadm issues them for a year); full: the
# values get new certificates of the same CAs (gen-pki-full.sh), the
# reconcile applies them node by node. Every apiserver serves a new
# certificate then.
#
# Meanwhile /version is requested every second through the control plane
# endpoint, a failed request fails the step, as in 057-ca-rotation.sh.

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
: "${RENEWAL_TIMEOUT:="3600"}"

CLUSTER_ARGS="kubeadm ${KUBEADM_CHART} -f ${VALUES} -f ${NODES} -f ${DAY1_VALUES}"
LOST="${WORK_DIR}/renewal-lost-requests"
KUBECTL="sudo kubectl --kubeconfig /etc/kubernetes/admin.conf"
JOB=kubeadm-service-cert-renewal-gate

# the tool $1 of the chart, only the tools are rendered (entrypoint.default is
# off)
tool() {
  # shellcheck disable=SC2086 # CLUSTER_ARGS is a list of arguments
  ${HELM} template ${CLUSTER_ARGS} \
    --set manifests.secret_tools=true --set entrypoint.default=null \
    | sed -n "s/^ *$1: *\(.*\)/\1/p" | base64 -d
}

# the serials of the certificates the apiservers serve, one per line
served_serials() {
  local ip
  for ip in $(kubectl get nodes -l kubernetes-apiserver=enabled \
    -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}'); do
    openssl s_client -connect "${ip}:6443" < /dev/null 2> /dev/null | openssl x509 -noout -serial
  done
}

SERIALS_BEFORE=$(served_serials)
test -n "${SERIALS_BEFORE}"

SERVER=$(kubectl config view -o jsonpath='{.clusters[0].cluster.server}')
sudo cat /etc/kubernetes/pki/ca.crt > "${WORK_DIR}/renewal-ca.crt"
rm -f "${LOST}"
(
  set +x
  while true; do
    curl -sf --max-time 5 --cacert "${WORK_DIR}/renewal-ca.crt" "${SERVER}/version" > /dev/null ||
      date -u +%T >> "${LOST}"
    sleep 1
  done
) > /dev/null 2>&1 &
PROBE=$!
trap 'kill "${PROBE}" 2> /dev/null || true' EXIT

if [ "${ORCHESTRATION}" = full ]; then
  # the CAs and the service account key of the values, gen-pki-full.sh adds
  # the rest. It reads the PEMs of block scalars only
  python3 -c '
import sys, yaml
def block(dumper, data):
    return dumper.represent_scalar("tag:yaml.org,2002:str", data, style="|" if "\n" in data else None)
yaml.SafeDumper.add_representer(str, block)
values = yaml.safe_load(open(sys.argv[1]))
keep = ("ca", "etcd_ca", "etcd_ca_peer", "front_proxy_ca", "sa")
values["certs"] = {k: v for k, v in values["certs"].items() if k in keep}
yaml.safe_dump(values, open(sys.argv[2], "w"))
' "${WORK_DIR}/pki-values.yaml" "${WORK_DIR}/pki-values-renewed.yaml"
  tool gen-pki-full.sh | bash -s -- --out-file "${WORK_DIR}/pki-values-renewed.yaml"
  mv "${WORK_DIR}/pki-values.yaml" "${WORK_DIR}/pki-values-old.yaml"
  mv "${WORK_DIR}/pki-values-renewed.yaml" "${WORK_DIR}/pki-values.yaml"
  ./tools/deployment/kubeadm/035-generate-catalog.sh --set manifests.job_cert_rotation=true
  kubectl apply -k "${CATALOG}/kubeadm" --server-side --force-conflicts
  kubectl -n kube-system rollout status daemonset/kubeadm-service-masters-anchor --timeout="${RENEWAL_TIMEOUT}s"
  kubectl -n kube-system rollout status daemonset/kubeadm-service-workers-anchor --timeout="${RENEWAL_TIMEOUT}s"
else
  ./tools/deployment/kubeadm/035-generate-catalog.sh --set manifests.job_cert_rotation=true \
    --set certs.renewal_cronjob.days=400
  kubectl apply -k "${CATALOG}/kubeadm" --server-side --force-conflicts
  # the new scripts are on the nodes
  kubectl -n kube-system rollout status daemonset/kubeadm-service-masters-anchor --timeout=600s
  ${KUBECTL} -n kube-system delete job "${JOB}" --ignore-not-found
  ${KUBECTL} -n kube-system create job "${JOB}" --from=cronjob/kubeadm-service-cert-renewal
  end=$(($(date +%s) + RENEWAL_TIMEOUT))
  while true; do
    status=$(${KUBECTL} -n kube-system get job "${JOB}" -o jsonpath='{.status.succeeded}/{.status.failed}') || true
    case "${status}" in
      1/* | */1) break ;;
    esac
    [ "$(date +%s)" -lt "${end}" ] || break
    sleep 30
  done
  ${KUBECTL} -n kube-system logs "job/${JOB}" | tee "${WORK_DIR}/renewal.log"
  test "${status%%/*}" = 1
fi
kill "${PROBE}"

# every apiserver serves a new certificate
SERIALS_AFTER=$(served_serials)
test "$(echo "${SERIALS_AFTER}" | wc -l)" = "$(echo "${SERIALS_BEFORE}" | wc -l)"
test -z "$(comm -12 <(echo "${SERIALS_BEFORE}" | sort) <(echo "${SERIALS_AFTER}" | sort))"
if [ -s "${LOST}" ]; then
  echo "the API didn't answer during the renewal at:" >&2
  cat "${LOST}" >&2
  exit 1
fi

# the admin of the renewed certificate, the credentials embedded
( umask 077; sudo kubectl --kubeconfig /etc/kubernetes/admin.conf config view --raw --flatten > "${HOME}/.kube/config" )
kubectl wait --for=condition=Ready nodes --all --timeout=300s
