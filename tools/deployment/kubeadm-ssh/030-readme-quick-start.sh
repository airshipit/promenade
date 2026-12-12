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

# README CHECK (the job variable kubeadm_readme_check): instead of
# 030-ssh-bootstrap.sh runs the code blocks of the Quick Start of the chart
# README as they are written, but:
# - the chart is cloned from the change under test, not from opendev.org
# - nodes.yaml is the one of the gate, the yaml blocks of the README are skipped
# - the Kubernetes version of day 1 is added to the values, day 2 upgrades it
# - ssh reaches the nodes with the key of the gate (~/.ssh/config)
# Then it waits for the cluster and hands the PKI over to the next steps.

set -exo pipefail

: "${WORK_DIR:="${HOME}/kubeadm-gate"}"
: "${README:="./charts/kubeadm/README.md"}"
: "${NODES:="${WORK_DIR}/nodes.yaml"}"
: "${NODES_ALL:="${WORK_DIR}/nodes-all.yaml"}"
: "${DAY1_VALUES:="./tools/deployment/kubeadm/day1/version.yaml"}"
: "${SSH_KEY:="${HOME}/.ssh/kubeadm-gate"}"
: "${TIMEOUT:="1800"}"

RUN_DIR="${WORK_DIR}/readme"

# the nodes reachable over ssh, as the Quick Start assumes
install -d -m 0700 "${HOME}/.ssh"
for ip in $(python3 -c \
    'import sys, yaml; print(" ".join(n["ip"] for n in yaml.safe_load(open(sys.argv[1]))["nodes"]))' \
    "${NODES_ALL}"); do
  cat >> "${HOME}/.ssh/config" << EOF
Host ${ip}
  IdentityFile ${SSH_KEY}
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  LogLevel ERROR
EOF
done
chmod 0600 "${HOME}/.ssh/config"

python3 - "${README}" "$(pwd)" "${NODES}" "$(realpath "${DAY1_VALUES}")" \
  > "${WORK_DIR}/readme-quick-start.sh" << 'EOF'
import re
import sys
import textwrap

readme, src, nodes, day1 = sys.argv[1:]
text = open(readme).read()
text = text[text.index("### Quick Start"):]
text = text[:re.search(r"^## ", text, re.M).start()]
subs = {
    # the chart of the change packaged, not the published one
    "helm pull kubeadm --repo https://tarballs.opendev.org/airship/promenade":
        "helm package " + src + "/charts/kubeadm",
    "/orchestration-ssh-ca.yaml\"": "/orchestration-ssh-ca.yaml -f " + day1 + "\"",
}
used = set()
out = []
for lang, body in re.findall(r"^ *```(\w+)\n(.*?)^ *```", text, re.M | re.S):
    if lang == "yaml":
        # the nodes of the gate, other examples aren't run
        if body.lstrip().startswith("nodes:"):
            out.append("cp " + nodes + " nodes.yaml\n")
        continue
    body = textwrap.dedent(body)
    for old, new in subs.items():
        if old in body:
            body = body.replace(old, new)
            used.add(old)
    out.append(body)
missing = set(subs) - used
if missing:
    sys.exit("the Quick Start changed, not found: %s" % ", ".join(sorted(missing)))
print("".join(out))
EOF
cat "${WORK_DIR}/readme-quick-start.sh"

rm -rf "${RUN_DIR}"
install -d -m 0700 "${RUN_DIR}"
( cd "${RUN_DIR}" && bash -ex "${WORK_DIR}/readme-quick-start.sh" )

kubectl get nodes -o wide
kubectl wait --for=condition=Ready nodes --all --timeout="${TIMEOUT}s"
for ds in kubeadm-service-masters-anchor kubeadm-service-workers-anchor; do
  kubectl -n kube-system rollout status daemonset "${ds}" --timeout="${TIMEOUT}s"
done
kubectl get pods -A -o wide

( umask 077; cp "${RUN_DIR}/cluster/values-pki.yaml" "${WORK_DIR}/pki-values.yaml" )
