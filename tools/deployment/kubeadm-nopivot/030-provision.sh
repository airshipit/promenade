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

# The provisioning of the child cluster, simulated: the nodes of the gate have
# Ubuntu already, a provisioner (e.g. MAAS) would install them and run the
# bootstrap scripts. A Job on the parent runs the ssh-bootstrap.sh tool of the
# release of the child (020-child-release.sh) with the phase-runner scripts of
# that release (SCRIPTS_DIR) over ssh to the nodes of the child, with the key
# of the gate.

set -exo pipefail

: "${WORK_DIR:="${HOME}/kubeadm-gate"}"
: "${CHILD_SETTINGS:="${WORK_DIR}/child-settings.yaml"}"
: "${NAMESPACE:="kubeadm-child"}"
# the key of the gate (the zuul playbook adds it to all the nodes)
: "${SSH_KEY:="${HOME}/.ssh/kubeadm-gate"}"
: "${SSH_USER:="${USER}"}"
# bash and the ssh client are installed at the start
: "${PROVISION_IMAGE:="docker.io/library/alpine:3.22.2"}"
: "${PROVISION_TIMEOUT:="3600"}"
: "${PARENT_KUBECONFIG:="${HOME}/.kube/config"}"
export KUBECONFIG="${PARENT_KUBECONFIG}"

kubectl -n "${NAMESPACE}" create secret generic provision-ssh-key --from-file=key="${SSH_KEY}" \
  --dry-run=client -o yaml | kubectl apply -f -

# the Secret of the scripts of all the nodes, or the ones of the nodes with
# files of their own (phase_runner)
SOURCES="
            - secret:
                name: kubeadm-service-phase-runner
                optional: true
                items:
                  - {key: script, path: script}"
for node in $(python3 -c '
import sys, yaml
for node in yaml.safe_load(open(sys.argv[1]))["nodes"]:
    print(node["name"])' "${CHILD_SETTINGS}"); do
  SOURCES="${SOURCES}
            - secret:
                name: kubeadm-service-phase-runner-${node}
                optional: true
                items:
                  - {key: script, path: ${node}}"
done

kubectl -n "${NAMESPACE}" delete job provision --ignore-not-found --wait
kubectl -n "${NAMESPACE}" apply -f - << EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: provision
spec:
  backoffLimit: 0
  activeDeadlineSeconds: ${PROVISION_TIMEOUT}
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: provision
          image: ${PROVISION_IMAGE}
          command:
            - sh
            - -ec
            - apk add --no-cache bash openssh-client && bash /tools/ssh-bootstrap.sh
          env:
            - name: SCRIPTS_DIR
              value: /scripts
            - name: SSH
              value: ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i /ssh/key -l ${SSH_USER}
          volumeMounts:
            - name: tools
              mountPath: /tools
            - name: scripts
              mountPath: /scripts/bootstrap
            - name: ssh
              mountPath: /ssh
      volumes:
        - name: tools
          secret:
            secretName: kubeadm-service-tools
        - name: scripts
          projected:
            sources:${SOURCES}
        - name: ssh
          secret:
            secretName: provision-ssh-key
            defaultMode: 0400
EOF

kubectl -n "${NAMESPACE}" logs -f job/provision --pod-running-timeout=600s || true
kubectl -n "${NAMESPACE}" wait job/provision --for=jsonpath='{.status.succeeded}'=1 --timeout=60s
