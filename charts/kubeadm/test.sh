#!/bin/bash

#set -euo pipefail

# number of failed checks, the script fails if there are any
FAILURES=0

# the node scripts run without the kubeconfig of the shell running the tests
unset KUBECONFIG

_rootfs_mock() {
  local test_bin="${ROOTFS}/bin"
  mkdir -p "${test_bin}"

  # swapoff, sysctl
  for cmd in swapoff sysctl; do
    cat << 'EOF' > "${test_bin}/${cmd}"
#!/usr/bin/env bash
echo "[MOCK ${0##*/}] ${0##*/} $@" >> "${ROOTFS}/mock_calls.log"
EOF
  done
  mkdir -p "${ROOTFS}/etc"
  # curtin separates the fields with tabs
  printf '/swap.img\tnone\tswap\tsw\t0\t0\n/swap2.img none swap sw 0 0\n' > "${ROOTFS}/etc/fstab"

  # systemctl
  cat << 'EOF' > "${test_bin}/systemctl"
#!/usr/bin/env bash
echo "[MOCK systemctl] systemctl $@" >> "${ROOTFS}/mock_calls.log"
exit 0
EOF

  # kubeadm
  cat << 'EOF' > "${test_bin}/kubeadm"
#!/usr/bin/env bash
echo "[MOCK kubeadm] kubeadm $@" >> "${ROOTFS}/mock_calls.log"
# init phase etcd local --dry-run: the etcd manifest kubeadm gives the node
if [[ " $* " == *" phase etcd local "*" --dry-run "* ]]; then
  cat << EOF_ETCD > "${KUBEADM_INIT_DRYRUN_DIR}/etcd.yaml"
spec:
  containers:
  - command:
    - etcd
    - --data-dir=/var/lib/etcd
    - --initial-advertise-peer-urls=https://${NODE_IP}:2380
    - --name=${NODE_NAME}
EOF_ETCD
fi
# the configuration kubeadm got
while [ $# -gt 0 ]; do
  case "$1" in
    --config) cp "$2" "${ROOTFS}/kubeadm-config.yaml"; shift ;;
    --config=*) cp "${1#--config=}" "${ROOTFS}/kubeadm-config.yaml" ;;
  esac
  shift
done

# if called with init/join, simulate activity
# if [[ "$1" == "init" ]]; then
#   mkdir -p "${ROOTFS}/etc/kubernetes/pki"
#   touch "${ROOTFS}/etc/kubernetes/admin.conf"
# fi
exit 0
EOF

  # kubectl
  cat << 'EOF' > "${test_bin}/kubectl"
#!/usr/bin/env bash
echo "[MOCK kubectl] ${KUBECONFIG:+KUBECONFIG=${KUBECONFIG} }kubectl $@" >> "${ROOTFS}/mock_calls.log"
# the controller-manager has published the CA of the node
case "$*" in
  *" get namespaces -o name") echo "namespace/kube-system" ;;
  *" get configmap kube-root-ca.crt "*) cat "${ROOTFS}/etc/kubernetes/pki/ca.crt" ;;
esac
exit 0
EOF

  # curl: the API is live (the checks phase)
  cat << 'EOF' > "${test_bin}/curl"
#!/usr/bin/env bash
echo "[MOCK curl] curl $@" >> "${ROOTFS}/mock_calls.log"
exit 0
EOF

  # crictl: the static pods of the control plane, one per component
  cat << 'EOF' > "${test_bin}/crictl"
#!/usr/bin/env bash
echo "[MOCK crictl] crictl $@" >> "${ROOTFS}/mock_calls.log"
last="${!#}"
[ "$1" = "pods" ] && echo "pod-${last#component=}"
exit 0
EOF

  # the packages of the node: dpkg-query prints the version apt-get installed
  cat << 'EOF' > "${test_bin}/dpkg-query"
#!/usr/bin/env bash
echo "[MOCK dpkg-query] dpkg-query $@" >> "${ROOTFS}/mock_calls.log"
cat "${ROOTFS}/var/lib/dpkg-mock/${!#}" 2>/dev/null
EOF

  # apt-get install <package>=<version>-*: the package of <version>-1.1, and
  # whether the policy keeps the services from restarting
  cat << 'EOF' > "${test_bin}/apt-get"
#!/usr/bin/env bash
echo "[MOCK apt-get] apt-get $@" >> "${ROOTFS}/mock_calls.log"
[ ! -x "${ROOTFS}/usr/sbin/policy-rc.d" ] || echo "[MOCK apt-get] policy-rc.d is there" >> "${ROOTFS}/mock_calls.log"
for arg in "$@"; do
  case "${arg}" in
    *=*)
      mkdir -p "${ROOTFS}/var/lib/dpkg-mock"
      ver="${arg#*=}"
      echo "${ver%\*}1.1" > "${ROOTFS}/var/lib/dpkg-mock/${arg%%=*}"
      ;;
  esac
done
exit 0
EOF

  cat << 'EOF' > "${test_bin}/apt-mark"
#!/usr/bin/env bash
echo "[MOCK apt-mark] apt-mark $@" >> "${ROOTFS}/mock_calls.log"
EOF

  # gpg --dearmor -o <file>
  cat << 'EOF' > "${test_bin}/gpg"
#!/usr/bin/env bash
echo "[MOCK gpg] gpg $@" >> "${ROOTFS}/mock_calls.log"
cat > /dev/null
while [ $# -gt 0 ]; do
  [ "$1" != "-o" ] || echo "key" > "$2"
  shift
done
EOF

  # etcdutl snapshot restore: refuses an existing data dir as the real one
  cat << 'EOF' > "${test_bin}/etcdutl"
#!/usr/bin/env bash
echo "[MOCK etcdutl] etcdutl $@" >> "${ROOTFS}/mock_calls.log"
while [ $# -gt 0 ]; do
  [ "$1" != "--data-dir" ] || dir="$2"
  shift
done
[ ! -e "${dir}" ] || { echo "data-dir \"${dir}\" exists" >&2; exit 1; }
mkdir -p "${dir}/member"
EOF

chmod +x "${test_bin}"/*
# the node scripts run kubeadm and kubectl by name, the PATH has the mocks.
# binary_kubernetes_sync_rc compares with binaries.install_dir
mkdir -p "${ROOTFS}/usr/local/bin"
ln -sf ../../../bin/kubeadm ../../../bin/kubectl "${ROOTFS}/usr/local/bin/"
}

assert_logged() {
  local log_file="${ROOTFS}/mock_calls.log"
  local pattern="$1"
  local msg="$2"

  if grep -E -q "${pattern}" "${log_file}" 2>/dev/null; then
    echo "  ✅ [OK] ${msg}"
  else
    echo "  ❌ [FAIL] Missing execution: ${msg} (pattern: '${pattern}')" >&2
    FAILURES=$((FAILURES + 1))
    return 1
  fi
}

assert_before() {
  local log_file="${ROOTFS}/mock_calls.log"
  local first_pattern="$1"
  local second_pattern="$2"
  local msg="$3"

  local line_a line_b
  line_a=$(grep -n -E "${first_pattern}" "${log_file}" | head -n1 | cut -d: -f1)
  line_b=$(grep -n -E "${second_pattern}" "${log_file}" | head -n1 | cut -d: -f1)

  if [[ -n "$line_a" && -n "$line_b" && "$line_a" -lt "$line_b" ]]; then
    echo "  ✅ [OK] Order verified: ${msg}"
  else
    echo "  ❌ [FAIL] Order violation: expected '${first_pattern}' line($line_a) before '${second_pattern}' line($line_b)" >&2
    FAILURES=$((FAILURES + 1))
    return 1
  fi
}


RUN_COUNTER=0
# a new rootfs with the mocks for the next run_phase_runner
rootfs_new() {
  RUN_COUNTER=$((RUN_COUNTER + 1))
  export ROOTFS="kubeadm-test-rootfs-${RUN_COUNTER}"
  rm -rf "${ROOTFS}"
  mkdir -p "${ROOTFS}/tmp"
  _rootfs_mock
  export PATH="${ROOTFS}/bin:${PATH}"
  export SKIPPERM=1
}

rootfs_clean() {
  # delete if not set otherwise
  [ -n "${KEEP_ROOTFS:-}" ] || rm -rf "${ROOTFS}" || true
}

# run_phase_runner <nodename> [<helm arguments>] [-- <script arguments>]
# renders the phase-runner script of the node and runs it on ${ROOTFS}, e.g.
# the rebootstrap with --set phase_runner.profile=rebootstrap. Returns its
# status, the script is kept in ${ROOTFS}/tmp/script.sh and its output in
# ${ROOTFS}/tmp/script.log. An empty nodename is for the values without
# per-node files, with one Secret for all the nodes
run_phase_runner() {
  local nodename="$1" secret="kubeadm-service-phase-runner" helm_args=() script_args=()
  shift
  [ -z "${nodename}" ] || secret="${secret}-${nodename}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --)
        shift
        script_args=("$@")
        break
        ;;
      *)
        helm_args+=("$1")
        shift
        ;;
    esac
  done
  echo "[Run #${RUN_COUNTER}] ${helm_args[*]+${helm_args[*]}} -- ${script_args[*]+${script_args[*]}}"
  "${HELM:-helm}" template kubeadm ${helm_args[@]+"${helm_args[@]}"} --set manifests.secret_phase_runner=true |
    "${YQ:-yq}" eval ". | select(.kind == \"Secret\" and .metadata.name == \"${secret}\") | .data.script | @base64d" \
    > "${ROOTFS}/tmp/script.sh" 2>/dev/null
  if [ ! -s "${ROOTFS}/tmp/script.sh" ]; then
    echo "  ❌ [FAIL] the script isn't found in the Secret ${secret}" >&2
    FAILURES=$((FAILURES + 1))
    return 1
  fi
  bash "${ROOTFS}/tmp/script.sh" ${script_args[@]+"${script_args[@]}"} 2>&1 | tee "${ROOTFS}/tmp/script.log"
  return "${PIPESTATUS[0]}"
}

assert_file_exists() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    echo "  ❌ [FAIL] Missing file: $file" >&2
    FAILURES=$((FAILURES + 1))
    return 1
  else
    echo "  ✅ [OK] Found: $file"
  fi
}

assert_file_absent() {
  local file="$1"
  if [[ -f "$file" ]]; then
    echo "  ❌ [FAIL] Unexpected file found on worker: $file" >&2
    FAILURES=$((FAILURES + 1))
    return 1
  fi
}

# checks that the bootstrap saved the VIP with the implementation $1 and its
# argument $2 for the reconcile
assert_vip_file() {
  local file="${ROOTFS}/etc/kubernetes/kubeadm/addons/vip"
  if [ "$(cat "${file}" 2>/dev/null)" = "$(printf '%s\n%s' "$1" "$2")" ]; then
    echo "  ✅ [OK] VIP file: $1 $2"
  else
    echo "  ❌ [FAIL] VIP file: expected $1 $2, got: $(cat "${file}" 2>&1 | tr '\n' ' ')" >&2
    FAILURES=$((FAILURES + 1))
    return 1
  fi
}

assert_content_matches() {
  local file="$1"
  local pattern="$2"
  local msg="$3"

# tr -d '\r' removed Windows style CRLF
if tr -d '\r' < "${file}" | grep -E -q -- "${pattern}"; then
    echo "  ✅ [OK] ${msg}"
  else
    echo "  ❌ [FAIL] Content check failed for ${file}: ${msg} (pattern: '${pattern}')" >&2
    FAILURES=$((FAILURES + 1))
    return 1
  fi
}

assert_tgz_is_valid() {
  local file="$1"
  if ! gzip --test "$file"; then
    echo "  ❌ [FAIL] TGZ test failed: $file" >&2
    FAILURES=$((FAILURES + 1))
    return 1
  else
    echo "  ✅ [OK] TGZ test passed: $file"
  fi
}

ovrds=kubeadm/overrides/test

# COVERAGE matrix
#################
# NO certs
# - 1 node control plane (without vip/haproxy).
# kubeadm will generate everything except service and default.
# it's ok to generate kubeconfig - it will rewrite them
rootfs_new
run_phase_runner ""
assert_file_exists "${ROOTFS}/etc/systemd/system/kubelet.service"
assert_file_exists "${ROOTFS}/etc/default/kubelet"

assert_logged "systemd-modules-load"           "Kernel modules loaded"
assert_logged "sysctl --system"                 "Network sysctl applied"
assert_logged "swapoff"                         "Swap disabled"
assert_content_matches "${ROOTFS}/etc/fstab" $'^#/swap\.img\t' "Swap with tabs commented out in fstab"
assert_content_matches "${ROOTFS}/etc/fstab" '^#/swap2\.img ' "Swap with spaces commented out in fstab"
assert_logged "kubeadm init"                    "Init called"

assert_before "swapoff"          "kubeadm init" "Swap disabled BEFORE kubeadm init"
assert_before "sysctl"           "kubeadm init" "Sysctl applied BEFORE kubeadm init"
assert_before "systemctl.*kubelet" "kubeadm init" "Kubelet service pre-started BEFORE kubeadm init"

rootfs_clean

# token has to be taken from controller.
# we're running without vip, so we assume that join runs as worker
rootfs_new
run_phase_runner "" -- -- kubeadm_run join
assert_file_exists "${ROOTFS}/etc/systemd/system/kubelet.service"
assert_file_exists "${ROOTFS}/etc/default/kubelet"
assert_file_absent "${ROOTFS}/etc/kubernetes/manifests/kube-apiserver.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/pki/ca.key"

assert_logged "systemd-modules-load"           "Kernel modules loaded"
assert_logged "sysctl --system"                 "Network sysctl applied"
assert_logged "swapoff"                         "Swap disabled"
assert_logged "kubeadm join"                    "Kubeadm join executed"

assert_before "swapoff"            "kubeadm join" "Swap disabled BEFORE kubeadm join"
assert_before "sysctl"             "kubeadm join" "Sysctl applied BEFORE kubeadm join"
assert_before "systemctl.*kubelet" "kubeadm join" "Kubelet service pre-started BEFORE kubeadm join"

rootfs_clean

# 3 nodes: with parameter
export NODE_IP="172.29.0.139"
export NODE_NAME="test-node-0"
rootfs_new
run_phase_runner "" -- -- vip_setup haproxy '*:6553|172.29.0.139:6443,172.29.0.144:6443,172.29.0.149:6443' -- kubeadm_run init --control-plane-endpoint="127.0.0.1:6553"
# the endpoint of the values stays 127.0.0.1:6443
assert_content_matches "${ROOTFS}/tmp/script.log" '^check OK vip-endpoint 127.0.0.1:6553$' "vip-endpoint: haproxy serves the endpoint of the arguments"

assert_logged "systemd-modules-load"           "Kernel modules loaded"
assert_logged "sysctl --system"                 "Network sysctl applied"
assert_logged "swapoff"                         "Swap disabled"
assert_logged "systemctl restart kubelet"       "Kubelet service pre-started"
assert_logged "kubeadm init .*--control-plane-endpoint=127.0.0.1:6553" \
              "Kubeadm init called with correct control-plane-endpoint"

assert_before "swapoff"            "kubeadm init" "Swap disabled BEFORE kubeadm init"
assert_before "sysctl"             "kubeadm init" "Sysctl applied BEFORE kubeadm init"
assert_before "systemctl.*kubelet" "kubeadm init" "Kubelet pre-started BEFORE kubeadm init"

kubelet_env="${ROOTFS}/etc/default/kubelet"
assert_file_exists "${kubelet_env}"

assert_content_matches "${kubelet_env}" "--hostname-override=${NODE_NAME}" \
                       "Kubelet env contains correct hostname-override"
assert_content_matches "${kubelet_env}" "--node-ip=${NODE_IP}" \
                       "Kubelet env contains correct node-ip"

haproxy_cfg="${ROOTFS}/etc/kubernetes/kubeadm/addons/haproxy.cfg"
assert_file_exists "${haproxy_cfg}"

assert_content_matches "${haproxy_cfg}" "bind \*:6553" \
                       "HAProxy cfg binds to *:6553"
assert_content_matches "${haproxy_cfg}" "stats socket /tmp/haproxy.sock" \
                       "HAProxy cfg has stats socket for zero-downtime reload"
assert_content_matches "${haproxy_cfg}" "http-check send meth GET uri /readyz" \
                       "HAProxy cfg checks the readiness of the apiservers"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.139 172.29.0.139:6443 check port 6443" \
                       "HAProxy cfg contains backend node .139"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.144 172.29.0.144:6443 check port 6443" \
                       "HAProxy cfg contains backend node .144"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.149 172.29.0.149:6443 check port 6443" \
                       "HAProxy cfg contains backend node .149"
# the argument of the script replaces vip.init_val
assert_vip_file haproxy '*:6553|172.29.0.139:6443,172.29.0.144:6443,172.29.0.149:6443'

rootfs_clean

# 2nd controller
export NODE_IP="172.29.0.144"
export NODE_NAME="test-node-1"
rootfs_new
run_phase_runner "" -- -- vip_setup haproxy '*:6553|172.29.0.139:6443,172.29.0.144:6443,172.29.0.149:6443' -- kubeadm_run join --control-plane --discovery-token abcdef.1234567890abcdef --discovery-token-ca-cert-hash sha256:1234..cdef 127.0.0.1:6553
# the endpoint of join is the one of the values, 127.0.0.1:6553 is for the
# discovery only
assert_content_matches "${ROOTFS}/tmp/script.log" '^check WARN vip-endpoint haproxy binds \*:6553, the control plane endpoint is 127.0.0.1:6443$' "vip-endpoint: haproxy listens on another port"

assert_logged "systemd-modules-load"           "Kernel modules loaded"
assert_logged "sysctl --system"                 "Network sysctl applied"
assert_logged "swapoff"                         "Swap disabled"
assert_logged "systemctl restart kubelet"       "Kubelet service pre-started"
assert_logged "kubeadm join .*127.0.0.1:6553.*" \
              "Kubeadm join called with correct control-plane-endpoint"

assert_before "swapoff"            "kubeadm join" "Swap disabled BEFORE kubeadm join"
assert_before "sysctl"             "kubeadm join" "Sysctl applied BEFORE kubeadm join"
assert_before "systemctl.*kubelet" "kubeadm join" "Kubelet pre-started BEFORE kubeadm join"

kubelet_env="${ROOTFS}/etc/default/kubelet"
assert_file_exists "${kubelet_env}"

assert_content_matches "${kubelet_env}" "--hostname-override=${NODE_NAME}" \
                       "Kubelet env contains correct hostname-override"
assert_content_matches "${kubelet_env}" "--node-ip=${NODE_IP}" \
                       "Kubelet env contains correct node-ip"

haproxy_cfg="${ROOTFS}/etc/kubernetes/kubeadm/addons/haproxy.cfg"
assert_file_exists "${haproxy_cfg}"

assert_content_matches "${haproxy_cfg}" "bind \*:6553" \
                       "HAProxy cfg binds to *:6553"
assert_content_matches "${haproxy_cfg}" "stats socket /tmp/haproxy.sock" \
                       "HAProxy cfg has stats socket for zero-downtime reload"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.139 172.29.0.139:6443 check port 6443" \
                       "HAProxy cfg contains backend node .139"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.144 172.29.0.144:6443 check port 6443" \
                       "HAProxy cfg contains backend node .144"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.149 172.29.0.149:6443 check port 6443" \
                       "HAProxy cfg contains backend node .149"
rootfs_clean

# kube_vip: the static pod on a control plane node, nothing on a worker, no
# haproxy on either
kube_vip=(
  --set kubeconfig.controlPlaneEndpoint=10.248.0.10:6443
)
rootfs_new
run_phase_runner "" "${kube_vip[@]}" -- -- vip_setup kube_vip '10.248.0.10|brvxlan' -- kubeadm_run init
assert_content_matches "${ROOTFS}/tmp/script.log" '^check OK vip-endpoint 10.248.0.10:6443$' "vip-endpoint: served by kube-vip"
kube_vip_pod="${ROOTFS}/etc/kubernetes/manifests/kube-vip.yaml"
assert_file_exists "${kube_vip_pod}"
assert_content_matches "${kube_vip_pod}" 'value: 10.248.0.10$' "kube-vip pod has the address"
assert_content_matches "${kube_vip_pod}" 'value: brvxlan$' "kube-vip pod has the interface"
assert_content_matches "${kube_vip_pod}" 'value: "6443"' "kube-vip pod has the port of the control plane endpoint"
assert_content_matches "${kube_vip_pod}" 'type: File' "kube-vip waits for admin.conf"
assert_file_absent "${ROOTFS}/etc/kubernetes/manifests/haproxy.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/addons/haproxy.cfg"
assert_vip_file kube_vip '10.248.0.10|brvxlan'
rootfs_clean

export NODE_ROLE="worker"
rootfs_new
run_phase_runner "" "${kube_vip[@]}" -- -- vip_setup kube_vip '10.248.0.10|brvxlan' -- kubeadm_run join
assert_file_absent "${ROOTFS}/etc/kubernetes/manifests/kube-vip.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/manifests/haproxy.yaml"
assert_vip_file kube_vip '10.248.0.10|brvxlan'
unset NODE_ROLE
rootfs_clean
#################
# CA certs
uc0_ca=(
  -f ${ovrds}/uc0.yaml
  -f ${ovrds}/pki-ca.yaml
)
export NODE_IP="172.29.0.139"
export NODE_NAME="test-node-0"
rootfs_new
run_phase_runner "" "${uc0_ca[@]}" -- -- vip_setup haproxy '*:6553|172.29.0.139:6443,172.29.0.144:6443,172.29.0.149:6443' -- kubeadm_run init --control-plane-endpoint="127.0.0.1:6553" --skip-phases certs/ca
assert_file_exists "${ROOTFS}/etc/systemd/system/kubelet.service"
assert_file_exists "${ROOTFS}/etc/default/kubelet"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/ca.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/ca.crt"

assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/ClusterConfiguration"
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/init_config.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/upgrade_config.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/join_config.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-scheduler.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/patches/etcd.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-apiserver.yaml"
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-controller-manager.yaml"

haproxy_cfg="${ROOTFS}/etc/kubernetes/kubeadm/addons/haproxy.cfg"
assert_file_exists "${haproxy_cfg}"

assert_content_matches "${haproxy_cfg}" "bind \*:6553" \
                       "HAProxy cfg binds to *:6553"
assert_content_matches "${haproxy_cfg}" "stats socket /tmp/haproxy.sock" \
                       "HAProxy cfg has stats socket for zero-downtime reload"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.139 172.29.0.139:6443 check port 6443" \
                       "HAProxy cfg contains backend node .139"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.144 172.29.0.144:6443 check port 6443" \
                       "HAProxy cfg contains backend node .144"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.149 172.29.0.149:6443 check port 6443" \
                       "HAProxy cfg contains backend node .149"
rootfs_clean

# the same but with declarative kubeadm config
uc1_ca=(
  -f ${ovrds}/uc0.yaml
  -f ${ovrds}/pki-ca.yaml
  -f ${ovrds}/kubeadm.yaml
)
export NODE_IP="172.29.0.139"
export NODE_NAME="test-node-0"
rootfs_new
run_phase_runner "" "${uc1_ca[@]}" -- -- vip_setup haproxy '*:6553|172.29.0.139:6443,172.29.0.144:6443,172.29.0.149:6443' -- kubeadm_run init --control-plane-endpoint="127.0.0.1:6553" --skip-phases certs/ca
assert_file_exists "${ROOTFS}/etc/systemd/system/kubelet.service"
assert_file_exists "${ROOTFS}/etc/default/kubelet"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/ca.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/ca.crt"

assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/ClusterConfiguration"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/init_config.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/upgrade_config.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/join_config.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-scheduler.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/patches/etcd.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-apiserver.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-controller-manager.yaml"

haproxy_cfg="${ROOTFS}/etc/kubernetes/kubeadm/addons/haproxy.cfg"
assert_file_exists "${haproxy_cfg}"

assert_content_matches "${haproxy_cfg}" "bind \*:6553" \
                       "HAProxy cfg binds to *:6553"
assert_content_matches "${haproxy_cfg}" "stats socket /tmp/haproxy.sock" \
                       "HAProxy cfg has stats socket for zero-downtime reload"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.139 172.29.0.139:6443 check port 6443" \
                       "HAProxy cfg contains backend node .139"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.144 172.29.0.144:6443 check port 6443" \
                       "HAProxy cfg contains backend node .144"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.149 172.29.0.149:6443 check port 6443" \
                       "HAProxy cfg contains backend node .149"

rootfs_clean

# the join: the token is in the configuration kubeadm gets only
export KUBEADM_TOKEN="abcdef.0123456789abcdef"
rootfs_new
run_phase_runner "" "${uc1_ca[@]}" -- -- kubeadm_run join --config /etc/kubernetes/kubeadm/join_worker_config.yaml
unset KUBEADM_TOKEN
assert_content_matches "${ROOTFS}/kubeadm-config.yaml" 'tlsBootstrapToken: "abcdef.0123456789abcdef"' \
                       "kubeadm gets the token of the join"
assert_content_matches "${ROOTFS}/etc/kubernetes/kubeadm/join_worker_config.yaml" 'tlsBootstrapToken: "\${KUBEADM_TOKEN}"' \
                       "the join configuration of the node doesn't have the token"
assert_content_matches "${ROOTFS}/mock_calls.log" "kubeadm join --config [^ ]*/config.yaml$" \
                       "kubeadm gets a copy of the configuration"
assert_file_absent "$(sed -n 's/.*kubeadm join --config \([^ ]*\)$/\1/p' "${ROOTFS}/mock_calls.log")"

rootfs_clean

# FULL mode with vip
uc0_full_haproxy=(
  -f ${ovrds}/uc0.yaml
  -f ${ovrds}/pki-ca.yaml
  -f ${ovrds}/pki-full-node0.yaml
  -f ${ovrds}/pki-full-node1-4.yaml
  -f ${ovrds}/pki-full-genesis.yaml
  -f ${ovrds}/pki-admin.yaml
  -f ${ovrds}/kubeadm.yaml
  -f ${ovrds}/kubelet.yaml
  -f ${ovrds}/vip.yaml
  -f ${ovrds}/patch.yaml
  -f ${ovrds}/tgz.yaml
)
export NODE_IP="172.29.0.139"
export NODE_NAME="nodename1"
rootfs_new
run_phase_runner "nodename0" "${uc0_full_haproxy[@]}"
# os_setup of overrides/test/patch.yaml (bundle.tpl."templates/phases/_overrides.sh.tpl"):
# the new body runs with its needs, the old one is gone
assert_content_matches "${ROOTFS}/tmp/script.log" '^check OK os_setup overridden$' "overrides: the new os_setup runs"
if grep -q swapoff "${ROOTFS}/mock_calls.log"; then
  echo "  ❌ [FAIL] overrides: the old os_setup ran (swapoff)" >&2
  FAILURES=$((FAILURES + 1))
else
  echo "  ✅ [OK] overrides: the old os_setup doesn't run"
fi
assert_logged "kubeadm init" "overrides: the rest of the phases run"
# the VIP of the values (overrides/test/vip.yaml)
assert_vip_file haproxy '*:6553|172.29.0.139:6443,172.29.0.144:6443,172.29.0.149:6443,172.29.0.154:6443'
assert_file_exists "${ROOTFS}/etc/systemd/system/kubelet.service"
assert_file_exists "${ROOTFS}/etc/default/kubelet"

assert_file_exists "${ROOTFS}/etc/kubernetes/pki/ca.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/ca.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/apiserver-kubelet-client.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/apiserver-kubelet-client.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/apiserver.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/apiserver.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/front-proxy-ca.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/front-proxy-ca.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/front-proxy-client.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/front-proxy-client.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/kubelet-client-ca.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/kubelet-key.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/kubelet.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/sa.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/sa.pub"

assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/ca-peer.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/ca.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/healthcheck-client.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/healthcheck-client.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/peer.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/peer.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/server.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/server.key"

assert_file_exists "${ROOTFS}/etc/kubernetes/admin/pki/cluster-ca.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/admin/pki/admin.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/admin/pki/admin-key.pem"

assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/ClusterConfiguration"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/init_config.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/upgrade_config.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/join_config.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-scheduler.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/patches/etcd.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-apiserver.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/patches/kube-controller-manager.yaml"

assert_file_exists "${ROOTFS}/etc/kubernetes/apiserver/acconfig.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/apiserver/audit-policy.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/apiserver/encryption_provider.yaml"
assert_file_exists "${ROOTFS}/etc/kubernetes/apiserver/eventconfig.yaml"


assert_file_exists "${ROOTFS}/var/lib/kubelet/config.yaml"

haproxy_cfg="${ROOTFS}/etc/kubernetes/kubeadm/addons/haproxy.cfg"
assert_file_exists "${haproxy_cfg}"

assert_content_matches "${haproxy_cfg}" "bind \*:6553" \
                       "HAProxy cfg binds to *:6553"
assert_content_matches "${haproxy_cfg}" "stats socket /tmp/haproxy.sock" \
                       "HAProxy cfg has stats socket for zero-downtime reload"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.139 172.29.0.139:6443 check port 6443" \
                       "HAProxy cfg contains backend node .139"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.144 172.29.0.144:6443 check port 6443" \
                       "HAProxy cfg contains backend node .144"
assert_content_matches "${haproxy_cfg}" "server s172.29.0.149 172.29.0.149:6443 check port 6443" \
                       "HAProxy cfg contains backend node .149"

assert_tgz_is_valid "${ROOTFS}/tmp/fs.tgz"

rootfs_clean

# certs_expiry_check: a certificate file and the client certificate of a
# kubeconfig that expire in 10 days are reported with the default threshold
# (30 days), 0 turns the check off
rootfs_new
mkdir -p "${ROOTFS}/etc/kubernetes/pki"
openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -subj /CN=expiry -days 10 \
  -out "${ROOTFS}/etc/kubernetes/pki/ca.crt" 2> /dev/null
echo "    client-certificate-data: $(base64 < "${ROOTFS}/etc/kubernetes/pki/ca.crt" | tr -d '\n')" > "${ROOTFS}/etc/kubernetes/admin.conf"
expiry_profile=(-f ${ovrds}/uc0.yaml --set-json 'phase_runner.profiles.expiry=["certs_expiry_check"]' --set phase_runner.profile=expiry)
run_phase_runner "" "${expiry_profile[@]}"
expiry_line='not_after=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z days_left=(9|10)$'
assert_content_matches "${ROOTFS}/tmp/script.log" "^check WARN cert-expiry file=/etc/kubernetes/pki/ca.crt ${expiry_line}" "expiry: a certificate file"
assert_content_matches "${ROOTFS}/tmp/script.log" "^check WARN cert-expiry file=/etc/kubernetes/admin.conf ${expiry_line}" "expiry: a client certificate of a kubeconfig"
run_phase_runner "" "${expiry_profile[@]}" --set checks.certs_expiry_days=0
assert_content_matches "${ROOTFS}/tmp/script.log" '^check SKIP cert-expiry ' "expiry: turned off"
rootfs_clean

# FULL mode, single node control plane without vip
uc0_full_1node=(
  -f ${ovrds}/uc0.yaml
  -f ${ovrds}/pki-ca.yaml
  -f ${ovrds}/pki-full-node0.yaml
  -f ${ovrds}/pki-full-node1-4.yaml
  -f ${ovrds}/pki-full-genesis.yaml
  -f ${ovrds}/pki-admin.yaml
  -f ${ovrds}/kubeadm.yaml
  -f ${ovrds}/kubelet.yaml
)
export NODE_IP="172.29.0.139"
export NODE_NAME="nodename0"

echo "[extraction] the script of a node with sed and base64, as README.md shows"
# with phase_runner.nodename the only Secret is rendered, without the node
# suffix. Both tools read the same output, because the embedded tarballs have
# the render time as mtime and two renders are never identical
extract_rendered=$("${HELM:-helm}" template kubeadm "${uc0_full_1node[@]}" \
  --set manifests.secret_phase_runner=true --set phase_runner.nodename=nodename0)
extract_yq=$(echo "${extract_rendered}" | "${YQ:-yq}" eval \
  '. | select(.kind == "Secret" and .metadata.name == "kubeadm-service-phase-runner") | .data.script | @base64d')
extract_sed=$(echo "${extract_rendered}" | sed -n 's/^ *script: *\(.*\)/\1/p' | base64 -d)
if [[ -n "${extract_sed}" && "${extract_sed}" == "${extract_yq}" ]]; then
  echo "  ✅ [OK] the script taken with sed and base64 is the one taken with yq"
else
  echo "  ❌ [FAIL] the script taken with sed and base64 differs from the one taken with yq" >&2
  FAILURES=$((FAILURES + 1))
fi

# the certificate of the API of the node (certs.nodes.<node>.apiserver) instead
# of the one shared by the control plane nodes (certs.apiserver)
rootfs_new
run_phase_runner "nodename0" "${uc0_full_1node[@]}" -f ${ovrds}/pki-apiserver-pernode.yaml \
  --set certs.apiserver=null -- -- kubeadm_run init --skip-phases certs,kubeconfig
assert_content_matches "${ROOTFS}/etc/kubernetes/pki/apiserver.crt" "^apiserver_node0-crt-placeholder$" \
                       "The certificate of the API of the node"
assert_content_matches "${ROOTFS}/etc/kubernetes/pki/apiserver.key" "^apiserver_node0-key-placeholder$" \
                       "The key of the API of the node"
rootfs_clean

rootfs_new
run_phase_runner "nodename0" "${uc0_full_1node[@]}" -- -- kubeadm_run init --skip-phases certs,kubeconfig
assert_file_exists "${ROOTFS}/etc/systemd/system/kubelet.service"
assert_file_exists "${ROOTFS}/etc/default/kubelet"
assert_file_exists "${ROOTFS}/var/lib/kubelet/config.yaml"

assert_file_exists "${ROOTFS}/etc/kubernetes/pki/ca.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/ca.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/apiserver.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/apiserver.key"
assert_content_matches "${ROOTFS}/etc/kubernetes/pki/apiserver.crt" "^apiserver-crt-placeholder$" \
                       "The certificate of the API shared by the control plane nodes"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/kubelet.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/kubelet-key.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/sa.key"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/sa.pub"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/ca.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/server.crt"
assert_file_exists "${ROOTFS}/etc/kubernetes/pki/etcd/server.key"

assert_file_exists "${ROOTFS}/etc/kubernetes/admin/pki/cluster-ca.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/admin/pki/admin.pem"
assert_file_exists "${ROOTFS}/etc/kubernetes/admin/pki/admin-key.pem"

assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/ClusterConfiguration"
assert_file_exists "${ROOTFS}/etc/kubernetes/kubeadm/init_config.yaml"

# no vip: haproxy isn't configured
assert_file_absent "${ROOTFS}/etc/kubernetes/kubeadm/addons/haproxy.cfg"

assert_content_matches "${ROOTFS}/etc/default/kubelet" "--hostname-override=${NODE_NAME}" \
                       "Kubelet env contains correct hostname-override"
assert_content_matches "${ROOTFS}/etc/default/kubelet" "--node-ip=${NODE_IP}" \
                       "Kubelet env contains correct node-ip"

assert_logged "systemd-modules-load"           "Kernel modules loaded"
assert_logged "sysctl --system"                 "Network sysctl applied"
assert_logged "swapoff"                         "Swap disabled"
assert_logged "kubeadm init .*--skip-phases certs,kubeconfig" \
              "Kubeadm init called with certs and kubeconfig phases skipped"
assert_logged "KUBECONFIG=${ROOTFS}/etc/kubernetes/kubelet.conf kubectl annotate node --overwrite ${NODE_NAME} last-applied-kubelet-cfg-sha256=[0-9a-f]{64}$" \
              "The node is annotated with the applied kubelet configuration (as the node)"
assert_logged "KUBECONFIG=${ROOTFS}/etc/kubernetes/kubelet.conf kubectl annotate node --overwrite ${NODE_NAME} last-applied-kubeadm-cfg-sha256=[0-9a-f]{64}$" \
              "The node is annotated with the applied kubeadm configuration (as the node)"
assert_before "kubeadm init" "kubectl annotate node" "Annotated AFTER kubeadm init"

assert_before "swapoff"            "kubeadm init" "Swap disabled BEFORE kubeadm init"
assert_before "sysctl"             "kubeadm init" "Sysctl applied BEFORE kubeadm init"
assert_before "systemctl.*kubelet" "kubeadm init" "Kubelet pre-started BEFORE kubeadm init"

echo "[rebootstrap] the certificates of the values again on the bootstrapped node"
rebootstrap_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] rebootstrap: ${msg}"
  else
    echo "  ❌ [FAIL] rebootstrap: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
# the rebootstrap of the node with the rotated certificates in the values
rebootstrap_run() {
  run_phase_runner "nodename0" "${uc0_full_1node[@]}" -f ${ovrds}/pki-rotated.yaml \
    --set phase_runner.profile=rebootstrap -- "$@"
}
rebootstrap_log() {
  grep -q -- "$1" "${ROOTFS}/tmp/script.log"
}
rebootstrap_pki="${ROOTFS}/etc/kubernetes/pki"
rebootstrap_backups="${ROOTFS}/var/lib/kubeadm-backup"


: > "${ROOTFS}/mock_calls.log"
rebootstrap_check "the default phases pass" rebootstrap_run
rebootstrap_check "certs_generate_with_kubeadm is skipped by default" rebootstrap_log "phase certs_generate_with_kubeadm: skipped"
rebootstrap_check "an unknown backup action fails" eval '! rebootstrap_run --run -- backup nope'
rebootstrap_check "an unknown backup action is reported" rebootstrap_log "usage: backup"
rebootstrap_backup="${rebootstrap_backups}/$(ls -1 "${rebootstrap_backups}" | tail -n 1)"
rebootstrap_check "backup: the CA of the node" \
  grep -qx "ca-crt-placeholder" "${rebootstrap_backup}/etc/kubernetes/pki/ca.crt"
rebootstrap_check "backup: the etcd certificate of the node" \
  grep -qx "etcd_client_node0-crt-placeholder" "${rebootstrap_backup}/etc/kubernetes/pki/etcd/server.crt"
rebootstrap_check "backup: the kubelet certificate of the node" \
  grep -qx "kubelet_node0-crt-placeholder" "${rebootstrap_backup}/etc/kubernetes/pki/kubelet.pem"
rebootstrap_check "backup: the admin certificate of the node" \
  grep -qx "admin-crt-placeholder" "${rebootstrap_backup}/etc/kubernetes/admin/pki/admin.pem"
rebootstrap_check "backup: not the etcd CA key the node didn't have" \
  test ! -e "${rebootstrap_backup}/etc/kubernetes/pki/etcd/ca.key"
rebootstrap_check "certs: the rotated CA" grep -qx "ca-crt-rotated" "${rebootstrap_pki}/ca.crt"
rebootstrap_check "certs: the rotated etcd certificate" \
  grep -qx "etcd_client_node0-crt-rotated" "${rebootstrap_pki}/etcd/server.crt"
rebootstrap_check "kubelet: the rotated kubelet certificate" \
  grep -qx "kubelet_node0-crt-rotated" "${rebootstrap_pki}/kubelet.pem"
rebootstrap_check "certs: the rotated admin certificate" \
  grep -qx "admin-crt-rotated" "${ROOTFS}/etc/kubernetes/admin/pki/admin.pem"
rebootstrap_check "certs: the new etcd CA key" grep -qx "etcd_ca-key-rotated" "${rebootstrap_pki}/etcd/ca.key"
rebootstrap_check "certs: the certificates the rotation keeps" \
  grep -qx "etcd_peer_node0-crt-placeholder" "${rebootstrap_pki}/etcd/peer.crt"
rebootstrap_check "the backups lock the reconcile" test -d "${rebootstrap_backups}"
assert_before "stopp pod-kube-apiserver" "stopp pod-etcd" "rebootstrap: etcd after the others"
assert_before "systemctl stop kubelet" "stopp pod-" "rebootstrap: kubelet, then the static pods"
assert_before "systemctl stop kubelet" "systemctl restart containerd" "rebootstrap: kubelet, then the runtime is restarted"
assert_before "systemctl restart containerd" "systemctl restart kubelet" "rebootstrap: the runtime, then kubelet"

rebootstrap_check "backup restore passes" rebootstrap_run --run -- backup restore
rebootstrap_check "backup restore: the CA of the node" grep -qx "ca-crt-placeholder" "${rebootstrap_pki}/ca.crt"
rebootstrap_check "backup restore: the etcd certificate of the node" \
  grep -qx "etcd_client_node0-crt-placeholder" "${rebootstrap_pki}/etcd/server.crt"
rebootstrap_check "backup restore: the kubelet certificate of the node" \
  grep -qx "kubelet_node0-crt-placeholder" "${rebootstrap_pki}/kubelet.pem"
rebootstrap_check "backup restore: the admin certificate of the node" \
  grep -qx "admin-crt-placeholder" "${ROOTFS}/etc/kubernetes/admin/pki/admin.pem"
rebootstrap_check "backup restore: the etcd CA key the node didn't have is removed" \
  test ! -e "${rebootstrap_pki}/etcd/ca.key"

rebootstrap_check "backup remove passes" rebootstrap_run --run -- backup remove
rebootstrap_check "backup remove: no backups, no lock" test ! -e "${rebootstrap_backups}"

rootfs_clean

echo "[rebootstrap] the CAs only: kubeadm generates the rest again"
export NODE_IP="172.29.0.139"
export NODE_NAME="test-node-0"
export NODE_ROLE="master"
rootfs_new
run_phase_runner "" "${uc1_ca[@]}" -- -- kubeadm_run init
# the files kubeadm generated from the old CA
ca_kubernetes="${ROOTFS}/etc/kubernetes"
ca_kubelet_pki="${ROOTFS}/var/lib/kubelet/pki"
mkdir -p "${ca_kubernetes}/pki/etcd" "${ca_kubelet_pki}"
for f in pki/apiserver.crt pki/apiserver.key pki/etcd/server.crt admin.conf super-admin.conf kubelet.conf; do
  echo "old" > "${ca_kubernetes}/${f}"
done
echo "old" > "${ca_kubelet_pki}/kubelet-client-2025.pem"
ln -sf "kubelet-client-2025.pem" "${ca_kubelet_pki}/kubelet-client-current.pem"
echo "old" > "${ca_kubelet_pki}/kubelet.crt"
ca_rebootstrap_run() {
  run_phase_runner "" "${uc1_ca[@]}" -f ${ovrds}/kubelet.yaml -f ${ovrds}/pki-ca-rotated.yaml \
    --set phase_runner.profile=rebootstrap -- "$@"
}
ca_backups="${ROOTFS}/var/lib/kubeadm-backup"


: > "${ROOTFS}/mock_calls.log"
# the phases of the orchestration on a control plane node
rebootstrap_check "the CAs only: the phases of a control plane node pass" ca_rebootstrap_run \
  --run -- reconcile_guard -- backup -- certs_sync -- kubeconfig_sync -- kubelet_sync_rc -- certs_generate_with_kubeadm -- kubelet_stop -- static_pods_stop -- cri_restart -- kubelet_start -- kubelet_mark_applied
ca_backup="${ca_backups}/$(ls -1 "${ca_backups}" | tail -n 1)"
rebootstrap_check "the CAs only, backup: the certificates kubeadm generated" \
  grep -qx "old" "${ca_backup}/etc/kubernetes/pki/apiserver.crt"
rebootstrap_check "the CAs only, backup: the kubeconfigs kubeadm generated" \
  grep -qx "old" "${ca_backup}/etc/kubernetes/super-admin.conf"
rebootstrap_check "the CAs only, backup: the client certificate of kubelet" \
  test -L "${ca_backup}/var/lib/kubelet/pki/kubelet-client-current.pem"
rebootstrap_check "the CAs only, certs: the new CA" grep -qx "ca-crt-rotated" "${ca_kubernetes}/pki/ca.crt"
rebootstrap_check "the CAs only: the old certificates are removed" \
  test ! -e "${ca_kubernetes}/pki/apiserver.crt" -a ! -e "${ca_kubernetes}/pki/etcd/server.crt"
rebootstrap_check "the CAs only: the old kubeconfigs are removed" \
  test ! -e "${ca_kubernetes}/admin.conf" -a ! -e "${ca_kubernetes}/kubelet.conf"
rebootstrap_check "the CAs only: the old client certificates of kubelet are removed" \
  test ! -e "${ca_kubelet_pki}/kubelet-client-2025.pem" -a ! -L "${ca_kubelet_pki}/kubelet-client-current.pem"
rebootstrap_check "the CAs only: the serving certificate of kubelet is kept" grep -qx "old" "${ca_kubelet_pki}/kubelet.crt"
assert_logged "kubeadm init phase certs all --config" "rebootstrap: kubeadm generates the certificates"
for k in admin controller-manager scheduler kubelet super-admin; do
  assert_logged "kubeadm init phase kubeconfig ${k} --config" "rebootstrap: kubeadm generates the ${k} kubeconfig"
done
assert_before "kubeadm init phase certs all" "stopp pod-" "rebootstrap: the certificates, then the restart"
assert_logged "KUBECONFIG=${ROOTFS}/etc/kubernetes/kubelet.conf kubectl annotate node --overwrite [^ ]+ last-applied-kubelet-cfg-sha256=[0-9a-f]{64}$" \
              "rebootstrap: the node is annotated with the configuration of kubelet (as the node)"
rebootstrap_check "rebootstrap: the kubeadm configuration isn't annotated" \
  eval '! grep -q "last-applied-kubeadm-cfg-sha256" "${ROOTFS}/mock_calls.log"'
assert_before "systemctl restart kubelet" "kubectl annotate node" "rebootstrap: annotated AFTER kubelet_start"

rebootstrap_check "the CAs only: backup restore passes" ca_rebootstrap_run --run -- backup restore
rebootstrap_check "the CAs only, backup restore: the certificates kubeadm generated" \
  grep -qx "old" "${ca_kubernetes}/pki/apiserver.crt"
rebootstrap_check "the CAs only, backup restore: the kubeconfigs kubeadm generated" \
  grep -qx "old" "${ca_kubernetes}/kubelet.conf"
rebootstrap_check "the CAs only, backup restore: the client certificate of kubelet" \
  grep -qx "old" "${ca_kubelet_pki}/kubelet-client-current.pem"
rebootstrap_check "the CAs only, backup restore: the CA" grep -qx "ca-crt-placeholder" "${ca_kubernetes}/pki/ca.crt"

# a worker: the TLS bootstrap of kubelet again
: > "${ROOTFS}/mock_calls.log"
export NODE_ROLE="worker"
rebootstrap_check "the CAs only: certs_generate_with_kubeadm on a worker needs the token" eval \
  '! ca_rebootstrap_run --run -- certs_generate_with_kubeadm'
rebootstrap_check "the CAs only: the missing token is reported" rebootstrap_log "the bootstrap token of the cluster"
# kubelet goes through the TLS bootstrap: it writes the new kubeconfig, then
# the client certificate once the CSR is approved
cp "${ROOTFS}/bin/systemctl" "${ROOTFS}/tmp/systemctl"
cat << 'EOF' > "${ROOTFS}/bin/systemctl"
#!/usr/bin/env bash
echo "[MOCK systemctl] systemctl $@" >> "${ROOTFS}/mock_calls.log"
if [ "$*" = "restart kubelet" ]; then
  echo "new" > "${ROOTFS}/etc/kubernetes/kubelet.conf"
  echo "new" > "${ROOTFS}/var/lib/kubelet/pki/kubelet-client-2026.pem"
  ln -sf kubelet-client-2026.pem "${ROOTFS}/var/lib/kubelet/pki/kubelet-client-current.pem"
fi
exit 0
EOF
export KUBEADM_TOKEN="abcdef.0123456789abcdef"
rebootstrap_check "the CAs only: certs_generate_with_kubeadm passes on a worker" \
  ca_rebootstrap_run --run -- certs_generate_with_kubeadm
unset KUBEADM_TOKEN
export NODE_ROLE="master"
mv "${ROOTFS}/tmp/systemctl" "${ROOTFS}/bin/systemctl"
rebootstrap_check "the CAs only, certs_generate_with_kubeadm on a worker: the old client certificates are removed" \
  test ! -e "${ca_kubelet_pki}/kubelet-client-2025.pem"
rebootstrap_check "the CAs only, certs_generate_with_kubeadm on a worker: the client certificate after the TLS bootstrap" \
  grep -qx "new" "${ca_kubelet_pki}/kubelet-client-current.pem"
rebootstrap_check "the CAs only, certs_generate_with_kubeadm on a worker: the kubeconfig of kubelet after the TLS bootstrap" \
  grep -qx "new" "${ca_kubernetes}/kubelet.conf"
rebootstrap_check "the CAs only, certs_generate_with_kubeadm on a worker: the bootstrap kubeconfig is removed" \
  test ! -e "${ca_kubernetes}/bootstrap-kubelet.conf"
assert_logged "kubectl config --kubeconfig ${ROOTFS}/etc/kubernetes/bootstrap-kubelet.conf set-credentials tls-bootstrap-token-user --token abcdef.0123456789abcdef" \
  "rebootstrap: the bootstrap kubeconfig with the token"
assert_logged "kubectl config --kubeconfig ${ROOTFS}/etc/kubernetes/bootstrap-kubelet.conf set-cluster kubernetes --server https://.* --certificate-authority ${ROOTFS}/etc/kubernetes/pki/kubelet-client-ca.pem --embed-certs" \
  "rebootstrap: the bootstrap kubeconfig with the new CA"
assert_before "set-credentials" "systemctl restart kubelet" "rebootstrap: the bootstrap kubeconfig, then kubelet"

# the cluster: the CAs of the cluster wide objects, the restart of the clients
: > "${ROOTFS}/mock_calls.log"
rebootstrap_check "kubeadm_cluster_info passes" ca_rebootstrap_run --run -- kubeadm_cluster_info
assert_logged "kubectl --kubeconfig ${ROOTFS}/etc/kubernetes/admin.conf -n kube-public create configmap cluster-info" \
  "rebootstrap: the CA of cluster-info"
assert_logged "kubectl --kubeconfig ${ROOTFS}/etc/kubernetes/admin.conf apply --server-side" \
  "rebootstrap: cluster-info keeps the signatures of the tokens"
assert_logged "kubectl --kubeconfig ${ROOTFS}/etc/kubernetes/admin.conf -n kube-system delete configmap extension-apiserver-authentication" \
  "rebootstrap: the apiserver creates extension-apiserver-authentication again"
: > "${ROOTFS}/mock_calls.log"
rebootstrap_check "certs_refresh_clients passes" ca_rebootstrap_run --run -- certs_refresh_clients
assert_logged "kubectl --kubeconfig ${ROOTFS}/etc/kubernetes/admin.conf delete pods --all-namespaces -l k8s-app=kube-dns --grace-period=0 --force" \
  "rebootstrap: the pods of the selectors are deleted"
assert_before "pods --all-namespaces -l k8s-app=kube-dns" "pods --all-namespaces -l component=kubernetes-kubeadm-anchor" \
  "rebootstrap: the pods in the order of the selectors"
assert_before "kube-system get configmap kube-root-ca.crt" "delete pods" \
  "rebootstrap: the pods are deleted once the new CA is published"

rootfs_clean
unset NODE_ROLE

echo "[ca_guard] the keys of the node aren't replaced"
ca_guard_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] ca_guard: ${msg}"
  else
    echo "  ❌ [FAIL] ca_guard: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
rootfs_new
run_phase_runner "" -f ${ovrds}/uc0.yaml -f ${ovrds}/pki-ca.yaml
ca_guard_pki="${ROOTFS}/etc/kubernetes/pki"
# the phase runner runs the bootstrap again on the node, it fails later in the
# mock rootfs without a container runtime
ca_guard_rerun() {
  bash "${ROOTFS}/tmp/script.sh" > "${ROOTFS}/tmp/ca-guard.log" 2>&1 || true
}
ca_guard_log() {
  grep -q -- "$1" "${ROOTFS}/tmp/ca-guard.log"
}
ca_guard_check "the CA is on the node" test -f "${ca_guard_pki}/ca.crt"
ca_guard_rerun
ca_guard_check "the same keys: the bootstrap goes on" ca_guard_log "certs_ca_guard: the keys of the node match the values"
ca_guard_check "the same keys: the certs are synced" ca_guard_log "certs are synced"
echo "other-ca-crt" > "${ca_guard_pki}/ca.crt"
ca_guard_rerun
ca_guard_check "another CA on the node: reported" \
  ca_guard_log "certs_ca_guard: the values deliver other keys than the ones of the node: /etc/kubernetes/pki/ca.crt$"
ca_guard_check "another CA on the node: the bootstrap stops" eval '! ca_guard_log "certs are synced"'
ca_guard_check "another CA on the node: not replaced" grep -qx "other-ca-crt" "${ca_guard_pki}/ca.crt"

rootfs_clean

echo "[binaries] kubeadm, kubelet and kubectl from the deb packages"
apt_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] apt: ${msg}"
  else
    echo "  ❌ [FAIL] apt: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
rootfs_new
run_phase_runner "" -f ${ovrds}/binaries-apt.yaml
for name in kubeadm kubelet kubectl; do
  assert_logged "apt-get install .* ${name}=1\.37\.0-\*" "apt: ${name} of the version is installed"
  assert_logged "apt-mark hold ${name}$" "apt: ${name} is held"
done
apt_check "the repository of the minor version" \
  grep -qx "deb \[signed-by=/etc/apt/keyrings/kubernetes.gpg\] https://pkgs.k8s.io/core:/stable:/v1.37/deb/ /" \
  "${ROOTFS}/etc/apt/sources.list.d/kubernetes.list"
assert_logged "policy-rc.d is there" "apt: the services don't restart while installed"
assert_file_absent "${ROOTFS}/usr/sbin/policy-rc.d"
apt_check "the drop-in of the package is replaced by an empty one" \
  test -f "${ROOTFS}/etc/systemd/system/kubelet.service.d/10-kubeadm.conf" -a \
  ! -s "${ROOTFS}/etc/systemd/system/kubelet.service.d/10-kubeadm.conf"
# the binaries phase runs again on the node: the packages are there
: > "${ROOTFS}/mock_calls.log"
bash "${ROOTFS}/tmp/script.sh" --run -- binaries_sync_rc > "${ROOTFS}/tmp/apt-rerun.log" 2>&1 || true
apt_check "the packages of the version are there: nothing is installed" eval '! grep -q "apt-get" "${ROOTFS}/mock_calls.log"'
apt_check "the packages of the version are there: the versions are asked" grep -q "dpkg-query -W" "${ROOTFS}/mock_calls.log"

rootfs_clean

echo "[etcd] the etcd of kubeadm init from a snapshot"
etcd_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] etcd: ${msg}"
  else
    echo "  ❌ [FAIL] etcd: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
rootfs_new
run_phase_runner ""
# etcd_restore <snapshot> on the node, before kubeadm init
etcd_restore_run() {
  NODE_NAME=node0 NODE_IP=10.0.0.10 bash "${ROOTFS}/tmp/script.sh" --run -- etcd_restore /tmp/snapshot.db \
    > "${ROOTFS}/tmp/etcd-restore.log" 2>&1
}
: > "${ROOTFS}/mock_calls.log"
mkdir -p "${ROOTFS}/var/lib/etcd"
etcd_check "an empty data dir (kubeadm reset): restored" etcd_restore_run
assert_logged "etcdutl snapshot restore /tmp/snapshot.db --data-dir ${ROOTFS}/var/lib/etcd --name node0 --initial-cluster node0=https://10\.0\.0\.10:2380 --initial-advertise-peer-urls https://10\.0\.0\.10:2380$" \
  "etcd: the member has the name and the peer URL kubeadm gives it"
etcd_check "etcdutl and etcdctl aren't managed without binaries.etcd.version" \
  grep -q "etcdutl and etcdctl aren't managed" "${ROOTFS}/tmp/etcd-restore.log"
etcd_check "the binaries as a phase: not managed isn't a failure" \
  bash "${ROOTFS}/tmp/script.sh" --run -- binary_etcd_sync_rc
etcd_check "the data of the node: not replaced" eval '! etcd_restore_run'
etcd_check "the data of the node: refused by etcdutl" grep -q "exists" "${ROOTFS}/tmp/etcd-restore.log"

rootfs_clean

# patches of the templates (bundle.tpl."<template>.patch", overrides/test/patch.yaml):
# the patch is applied, the lists are merged (the rest of the template stays)

echo "[patches] daemonsets, kubelet restart job, haproxy static pod"
patches_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] patches: ${msg}"
  else
    echo "  ❌ [FAIL] patches: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
patches_dir=$(mktemp -d)
"${HELM:-helm}" template kubeadm kubeadm -f kubeadm/overrides/test/patch.yaml > "${patches_dir}/rendered.yaml"
# the value of the yq expression in the file is the expected one
patches_eq() {
  [ "$("${YQ:-yq}" "$2" "$1")" = "$3" ]
}
patches_ds='select(.kind == "DaemonSet" and .metadata.name == "kubeadm-service-'
patches_check "masters: the field is patched" patches_eq "${patches_dir}/rendered.yaml" \
  "${patches_ds}masters-anchor\") | .spec.template.spec.terminationGracePeriodSeconds" 2400
patches_check "workers: the field is patched" patches_eq "${patches_dir}/rendered.yaml" \
  "${patches_ds}workers-anchor\") | .spec.template.spec.terminationGracePeriodSeconds" 1200
patches_check "masters: env is merged" patches_eq "${patches_dir}/rendered.yaml" \
  "${patches_ds}masters-anchor\") | .spec.template.spec.containers[0].env[] | select(.name == \"NODE_NAME\" or .name == \"TEST_ENV\") | .name" \
  "$(printf 'NODE_NAME\nTEST_ENV')"
# the job is in the reconcile script
"${YQ:-yq}" 'select(.kind == "ConfigMap" and .metadata.name == "kubeadm-service-bin") | .data.reconcile' "${patches_dir}/rendered.yaml" \
  | awk '/^EOF_DATA/ { f = 0 } f; /job_name=\$\(kubectl create/ { f = 1 }' > "${patches_dir}/job.yaml"
patches_check "job: the container is patched" patches_eq "${patches_dir}/job.yaml" \
  '.spec.template.spec.containers[0].securityContext.appArmorProfile.type' RuntimeDefault
patches_check "job: the container keeps its fields" patches_eq "${patches_dir}/job.yaml" \
  '.spec.template.spec.containers[0].securityContext.privileged' true
patches_check "job: images.pull_policy" patches_eq "${patches_dir}/job.yaml" \
  '.spec.template.spec.containers[0].imagePullPolicy' IfNotPresent
# the static pod is in the archive of the files of all the nodes
"${YQ:-yq}" 'select(.kind == "Secret" and .metadata.name == "kubeadm-service-fs-all") | .data["all.tar"]' "${patches_dir}/rendered.yaml" \
  | base64 -d | tar -xO -f - _haproxy/haproxy.yaml > "${patches_dir}/haproxy.yaml"
patches_check "haproxy: the annotation is added" patches_eq "${patches_dir}/haproxy.yaml" \
  '.metadata.annotations["test-annotation"]' test-value
patches_check "haproxy: the container stays" patches_eq "${patches_dir}/haproxy.yaml" \
  '.spec.containers[0].name' haproxy
rm -rf "${patches_dir}"

# tar: a hardlink target sorted after the link is written once, '%' in a path,
# a long path (USTAR prefix), root owner, reproducible with an explicit mtime

echo "[tar] links, '%' in a path, long path, owner, reproducibility"
tar_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] tar: ${msg}"
  else
    echo "  ❌ [FAIL] tar: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
tar_chart=$(mktemp -d)
mkdir -p "${tar_chart}/templates" "${tar_chart}/out"
cp kubeadm/templates/lib/_tar.tpl "${tar_chart}/templates/"
printf 'apiVersion: v2\nname: tar-test\nversion: 0.1.0\n' > "${tar_chart}/Chart.yaml"
cat > "${tar_chart}/templates/configmap.yaml" << 'EOF'
{{- $long := print (repeat 12 "longdir/") (repeat 8 "longname") -}}
{{- $files := dict
    "a.link" (dict "type" "1" "link_path" "z" "mod_timestamp" 0)
    "z" (dict "content" "z\n" "mod_timestamp" 0)
    "x/100%done" (dict "content" "pct\n" "mod_timestamp" 0)
    $long (dict "content" "long\n" "mod_timestamp" 0) -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: tar-test
data:
  tar: {{ $files | include "tar" | b64enc }}
EOF
tar_long="$(printf 'longdir/%.0s' {1..12})$(printf 'longname%.0s' {1..8})"
"${HELM:-helm}" template tar-test "${tar_chart}" | sed -n 's/^  tar: //p' | base64 -d > "${tar_chart}/1.tar"
# another second: the archive would differ with the default mtime (now)
sleep 1
"${HELM:-helm}" template tar-test "${tar_chart}" | sed -n 's/^  tar: //p' | base64 -d > "${tar_chart}/2.tar"
tar_check "the same archive on every render" cmp -s "${tar_chart}/1.tar" "${tar_chart}/2.tar"
tar_check "every entry is written once" test \
  "$(tar -tf "${tar_chart}/1.tar" | sort)" = "$(printf '%s\n' a.link "${tar_long}" 'x/100%done' z | sort)"
tar_check "hardlink" grep -q 'a\.link link to z$' <(tar -tvf "${tar_chart}/1.tar")
# read from the first header: the listing format differs between GNU tar and bsdtar
tar_owner=$(for f in 108:6 116:6 265:4 297:4; do
  dd if="${tar_chart}/1.tar" bs=1 skip="${f%:*}" count="${f#*:}" 2>/dev/null; echo
done)
tar_check "root owner" test "$(echo ${tar_owner})" = "000000 000000 root root"
tar_check "extraction" tar -xf "${tar_chart}/1.tar" -C "${tar_chart}/out"
tar_check "'%' in a path" test "$(cat "${tar_chart}/out/x/100%done")" = pct
tar_check "long path" test "$(cat "${tar_chart}/out/${tar_long}")" = long
rm -rf "${tar_chart}"

# gzip of incompressible data: STORED blocks, also after a compressed one, and
# without compression (text_random and stored have 2 blocks, the max block size
# is 65535)

echo "[gzip] incompressible data and no compression"
gzip_chart=$(mktemp -d)
mkdir -p "${gzip_chart}/templates"
cp kubeadm/templates/lib/_gzip.tpl "${gzip_chart}/templates/"
printf 'apiVersion: v2\nname: gzip-test\nversion: 0.1.0\n' > "${gzip_chart}/Chart.yaml"
cat > "${gzip_chart}/templates/configmap.yaml" << 'EOF'
{{- $random := randBytes 3000 | b64dec -}}
{{- $textRandom := print (repeat 5500 "hello world ") $random -}}
{{- $cases := dict
    "random" (dict "content" $random)
    "text_random" (dict "content" $textRandom)
    "stored" (dict "content" $textRandom "compress" false) -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: gzip-test
data:
{{- range $name, $case := $cases }}
  {{ $name }}: {{ $case.content | b64enc }}
  {{ $name }}_gz: {{ $case | include "gzip" | b64enc }}
{{- end }}
EOF
gzip_rendered=$("${HELM:-helm}" template gzip-test "${gzip_chart}")
for name in random text_random stored; do
  echo "${gzip_rendered}" | sed -n "s/^  ${name}: //p" | base64 -d > "${gzip_chart}/${name}"
  echo "${gzip_rendered}" | sed -n "s/^  ${name}_gz: //p" | base64 -d > "${gzip_chart}/${name}.gz"
  if gzip -dc "${gzip_chart}/${name}.gz" | cmp -s - "${gzip_chart}/${name}"; then
    echo "  ✅ [OK] gzip round trip: ${name}"
  else
    echo "  ❌ [FAIL] gzip round trip: ${name}" >&2
    FAILURES=$((FAILURES + 1))
  fi
done
rm -rf "${gzip_chart}"

# fs.groups: every state, the mode is applied, the second sync with nothing to
# change (unchanged files, an absent file to remove) doesn't stop the script

echo "[fs.groups] states, mode, second sync"
files_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] files: ${msg}"
  else
    echo "  ❌ [FAIL] files: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
files_mode() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"
}
files_chart=$(mktemp -d)
mkdir -p "${files_chart}/templates/snippets" "${files_chart}/templates/phases/modules/fs" "${files_chart}/rootfs"
cp kubeadm/templates/lib/bundle/_template.tpl kubeadm/templates/lib/_tar.tpl kubeadm/templates/lib/_linker.tpl "${files_chart}/templates/"
cp kubeadm/templates/phases/modules/fs/_.sh.tpl "${files_chart}/templates/phases/modules/fs/"
cp kubeadm/templates/phases/modules/fs/_helpers.tpl "${files_chart}/templates/snippets/"
printf 'apiVersion: v2\nname: files-test\nversion: 0.1.0\n' > "${files_chart}/Chart.yaml"
cat > "${files_chart}/values.yaml" << 'EOF'
word: rendered
bundle:
  tpl:
    file.tpl: "{{ .Values.word }}\n"
fs:
  groups:
    test:
      - path: /d
        state: dir
        mode: "0750"
      - path: /d/content
        state: content
        from: "content\n"
        mode: "0640"
      - path: /d/tpl
        state: tpl
        from: file.tpl
      - path: /d/copy
        state: copy
        from: /d/content
      - path: /d/touched
        state: touch
      - path: /d/removed
        state: touch
      - path: /d/removed
        state: rm
      - path: /d/absent
        state: rm
EOF
cat > "${files_chart}/templates/configmap.yaml" << 'EOF'
{{- $conf := dict "symbols" (dict) "fs" (dict "all" (dict)) -}}
{{- $_ := include "files-test/templates/phases/modules/fs/_.sh.tpl" (tuple . $conf) | tuple $conf.symbols | include "linker_symbols_from_sh" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: files-test
data:
  lib: {{ include "linker" (dict "symbols" $conf.symbols "needs" (list "fsgroup_test_sync_rc")) | b64enc }}
  tar: {{ $conf.fs.all | include "tar" | b64enc }}
EOF
files_rendered=$("${HELM:-helm}" template files-test "${files_chart}")
echo "${files_rendered}" | sed -n 's/^  lib: //p' | base64 -d > "${files_chart}/lib.sh"
# the files of the chart are in /run/kubeadm on the node (ensure_fs)
mkdir -p "${files_chart}/rootfs/run/kubeadm/all"
echo "${files_rendered}" | sed -n 's/^  tar: //p' | base64 -d | tar -x -C "${files_chart}/rootfs/run/kubeadm/all"
# returns the status of fsgroup_test_sync_rc: 0 changed, 1 unchanged, 2 if it didn't finish
files_sync() {
  local rc=0
  ROOTFS="${files_chart}/rootfs" SKIPPERM= bash -c 'set -euo pipefail; source "$1"; fsgroup_test_sync_rc' _ "${files_chart}/lib.sh" > "${files_chart}/out" || rc=$?
  grep -qx "fsgroup_test_sync_rc is synced" "${files_chart}/out" || return 2
  return "${rc}"
}
files_unchanged() {
  local rc=0
  files_sync || rc=$?
  [ "${rc}" -eq 1 ]
}
files_d="${files_chart}/rootfs/d"
files_check "first sync changes files" files_sync
files_check "dir mode" test "$(files_mode "${files_d}")" = 750
files_check "content" test "$(cat "${files_d}/content")" = content
files_check "content mode" test "$(files_mode "${files_d}/content")" = 640
files_check "tpl" test "$(cat "${files_d}/tpl")" = rendered
files_check "copy" cmp -s "${files_d}/content" "${files_d}/copy"
files_check "touch" test -f "${files_d}/touched"
files_check "rm" test ! -e "${files_d}/removed"
# base64 of the content and tpl files: they come from the fs, not the script
files_not_inlined() {
  ! grep -q -e Y29udGVudAo= -e cmVuZGVyZWQK "${files_chart}/lib.sh"
}
files_check "content isn't in the script" files_not_inlined
files_check "second sync changes nothing" files_unchanged
rm -rf "${files_chart}"

# strategic merge patch: maps, null, $patch directives, lists merged by the
# key in the order of the base, other lists replaced, an own schema
# (the one of the chart extended), the base isn't modified, the errors

echo "[smp] strategic merge patch"
smp_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] smp: ${msg}"
  else
    echo "  ❌ [FAIL] smp: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
smp_chart=$(mktemp -d)
mkdir -p "${smp_chart}/templates"
cp kubeadm/templates/lib/_smp_lt.tpl "${smp_chart}/templates/"
printf 'apiVersion: v2\nname: smp-test\nversion: 0.1.0\n' > "${smp_chart}/Chart.yaml"
cat > "${smp_chart}/values.yaml" << 'EOF'
# a string parsed by fromYaml: helm drops the null values of the values (and
# YAML 1.1 booleans like y or n are avoided in the keys)
cases: |
    maps:
      base: {a: 1, b: keep, m: {x: 1, w: 2}}
      patch: {a: 2, m: {w: 3, z: 4}, p: {new: true}}
      expected: {a: 2, b: keep, m: {x: 1, w: 3, z: 4}, p: {new: true}}
    null_field:
      base: {a: 1, b: 2, m: {x: 1, w: 2}}
      patch: {a: null, m: {x: null}}
      expected: {b: 2, m: {w: 2}}
    map_replace:
      base: {m: {x: 1, w: 2}}
      patch: {m: {$patch: replace, z: 3}}
      expected: {m: {z: 3}}
    map_delete:
      base: {m: {x: 1}, k: 1}
      patch: {m: {$patch: delete}}
      expected: {k: 1}
    list_replace:
      base: {args: [a, b], items: [{name: x}]}
      patch: {args: [c], items: [{name: q}]}
      expected: {args: [c], items: [{name: q}]}
    daemonset:
      gvk: apps/v1/DaemonSet
      base:
        apiVersion: apps/v1
        kind: DaemonSet
        spec:
          template:
            spec:
              initContainers: [{name: i2, image: i2}, {name: i1, image: i1}]
              containers:
                - name: b
                  image: b:1
                  env: [{name: Z, value: z}, {name: A, value: a}]
                  volumeMounts: [{name: v, mountPath: /v}]
                  args: [x, q]
                - name: a
                  image: a:1
                - name: c
                  image: c:1
              tolerations: [{key: k1}]
      patch:
        spec:
          template:
            spec:
              initContainers: [{name: i1, image: i1:2}]
              containers:
                - name: new
                  image: new:1
                  env: [{name: N, value: nv, valueFrom: null}]
                - name: b
                  image: b:2
                  env: [{name: A, value: a2}, {name: M, value: m}, {name: Z, $patch: delete}]
                  volumeMounts: [{name: w, mountPath: /w}]
                  args: [z]
                - name: c
                  $patch: delete
                - name: gone
                  $patch: delete
              tolerations: [{key: k2}]
      expected:
        apiVersion: apps/v1
        kind: DaemonSet
        spec:
          template:
            spec:
              initContainers: [{name: i2, image: i2}, {name: i1, image: i1:2}]
              containers:
                - name: b
                  image: b:2
                  env: [{name: A, value: a2}, {name: M, value: m}]
                  volumeMounts: [{name: v, mountPath: /v}, {name: w, mountPath: /w}]
                  args: [z]
                - name: a
                  image: a:1
                - name: new
                  image: new:1
                  env: [{name: N, value: nv}]
              tolerations: [{key: k2}]
    list_replace_directive:
      gvk: v1/Pod
      base: {apiVersion: v1, kind: Pod, spec: {volumes: [{name: a}, {name: b}]}}
      patch: {spec: {volumes: [{$patch: replace}, {name: c}]}}
      expected: {apiVersion: v1, kind: Pod, spec: {volumes: [{name: c}]}}
    podspec:
      gvk: v1/PodSpec
      base: {containers: [{name: a, image: a:1}, {name: b, image: b:1}]}
      patch: {containers: [{name: b, image: b:2}]}
      expected: {containers: [{name: a, image: a:1}, {name: b, image: b:2}]}
    service_ports:
      gvk: v1/Service
      base: {apiVersion: v1, kind: Service, spec: {ports: [{port: 80, name: http}, {port: 443, name: https}]}}
      patch: {spec: {ports: [{port: 443, targetPort: 8443}, {port: 8080}]}}
      expected: {apiVersion: v1, kind: Service, spec: {ports: [{port: 80, name: http}, {port: 443, name: https, targetPort: 8443}, {port: 8080}]}}
    # the schema of the chart extended with an own type
    custom_schema:
      gvk: example/v1/Thing
      schema:
        example/v1/Thing:
          items: {strategy: merge, key: id}
          pod: {$ref: v1/PodSpec}
      base: {items: [{id: 1, v: a}, {id: 2, v: b}], pod: {containers: [{name: a, image: a:1}]}}
      patch: {items: [{id: 2, v: c}], pod: {containers: [{name: b, image: b:1}]}}
      expected: {items: [{id: 1, v: a}, {id: 2, v: c}], pod: {containers: [{name: a, image: a:1}, {name: b, image: b:1}]}}
    # the pod spec deep in the cronjob, the lists of the pod spec and the container
    cronjob:
      gvk: batch/v1/CronJob
      base:
        spec:
          jobTemplate:
            spec:
              template:
                spec:
                  containers: [{name: a, image: a:1, resizePolicy: [{resourceName: cpu, restartPolicy: NotRequired}]}]
                  schedulingGates: [{name: g1}]
                  resourceClaims: [{name: r1}]
      patch:
        spec:
          jobTemplate:
            spec:
              template:
                spec:
                  containers: [{name: a, resizePolicy: [{resourceName: memory, restartPolicy: RestartContainer}]}]
                  ephemeralContainers: [{name: debug, image: busybox}]
                  schedulingGates: [{name: g2}]
                  resourceClaims: [{name: r1, resourceClaimName: claim}]
      expected:
        spec:
          jobTemplate:
            spec:
              template:
                spec:
                  containers: [{name: a, image: a:1, resizePolicy: [{resourceName: cpu, restartPolicy: NotRequired}, {resourceName: memory, restartPolicy: RestartContainer}]}]
                  ephemeralContainers: [{name: debug, image: busybox}]
                  schedulingGates: [{name: g1}, {name: g2}]
                  resourceClaims: [{name: r1, resourceClaimName: claim}]
    podtemplate:
      gvk: v1/PodTemplate
      base: {template: {spec: {containers: [{name: a, image: a:1}]}}}
      patch: {template: {spec: {containers: [{name: b, image: b:1}]}}}
      expected: {template: {spec: {containers: [{name: a, image: a:1}, {name: b, image: b:1}]}}}
    # a rule added to the daemonset doesn't change the deployment
    extend_isolated:
      gvk: apps/v1/Deployment
      extend:
        apps/v1/DaemonSet:
          spec.items: {strategy: merge, key: id}
      base: {spec: {items: [{id: 1}]}}
      patch: {spec: {items: [{id: 2}]}}
      expected: {spec: {items: [{id: 2}]}}
EOF
cat > "${smp_chart}/templates/configmap.yaml" << 'EOF'
{{- $error := .Values.error | default "" -}}
{{- if eq $error "not_empty" -}}
{{- $_ := include "strategic_merge_patch" (tuple (dict) "" (dict) (dict) (dict "x" 1)) -}}
{{- else if eq $error "directive" -}}
{{- $_ := include "strategic_merge_patch" (tuple (dict) "" (dict) (dict "$retainKeys" (list "a")) (dict)) -}}
{{- else if eq $error "gvk" -}}
{{- $_ := include "strategic_merge_patch" (tuple (dict) nil (dict) (dict) (dict)) -}}
{{- else if eq $error "schema" -}}
{{- $_ := include "strategic_merge_patch" (tuple (list) "" (dict) (dict) (dict)) -}}
{{- end -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: smp-test
data:
{{- range $name, $c := fromYaml .Values.cases }}
  {{- $before := toJson $c.base }}
  {{- $out := dict }}
  {{- $schema := dict }}
  {{- $_ := include "strategic_merge_patch_schema" $schema }}
  {{- range $k, $v := $c.schema }}{{ $_ := set $schema $k $v }}{{ end }}
  {{- range $gvk, $rules := $c.extend }}{{ range $path, $rule := $rules }}{{ $_ := set (index $schema $gvk) $path $rule }}{{ end }}{{ end }}
  {{- $_ := include "strategic_merge_patch" (tuple $schema ($c.gvk | default "") $c.base $c.patch $out) }}
  {{ $name }}: {{ if eq (toJson $out) (toJson $c.expected) }}OK{{ else }}{{ toJson $out | quote }}{{ end }}
  {{ $name }}_base: {{ if eq (toJson $c.base) $before }}OK{{ else }}{{ toJson $c.base | quote }}{{ end }}
{{- end }}
EOF
smp_rendered=$("${HELM:-helm}" template smp-test "${smp_chart}" 2>&1)
smp_result() {
  local line
  line=$(echo "${smp_rendered}" | sed -n "s/^  $1: //p")
  [ "${line}" = OK ] && return 0
  echo "    got: ${line:-${smp_rendered}}" >&2
  return 1
}
for name in maps null_field map_replace map_delete list_replace daemonset list_replace_directive podspec service_ports custom_schema cronjob podtemplate extend_isolated; do
  smp_check "${name}" smp_result "${name}"
  smp_check "${name}: the base isn't modified" smp_result "${name}_base"
done
# the rendering fails with the message
smp_fails() {
  local out
  out=$("${HELM:-helm}" template smp-test "${smp_chart}" --set "error=$1" 2>&1) && return 1
  grep -q "$2" <<< "${out}"
}
smp_check "fails if the dict for the result isn't empty" smp_fails not_empty "must be empty"
smp_check "fails on an unsupported directive" smp_fails directive 'unsupported directive \$retainKeys'
smp_check "fails if the gvk isn't a string" smp_fails gvk "the gvk must be a string"
smp_check "fails if the schema isn't a dict" smp_fails schema "the schema must be a dict"
rm -rf "${smp_chart}"

# linker: the closure of the needs of the script in the order of the
# dependencies, the environment, the errors

echo "[linker] symbols linked by their dependencies"
linker_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] linker: ${msg}"
  else
    echo "  ❌ [FAIL] linker: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
linker_chart=$(mktemp -d)
mkdir -p "${linker_chart}/templates"
cp kubeadm/templates/lib/_linker.tpl "${linker_chart}/templates/"
printf 'apiVersion: v2\nname: linker-test\nversion: 0.1.0\n' > "${linker_chart}/Chart.yaml"
cat > "${linker_chart}/templates/configmap.yaml" << 'EOF'
{{- $error := .Values.error | default "" -}}
{{- $nameNeeds := get (dict "undefined" (list "missing") "cycle" (list "greet")) $error | default list -}}
{{- $symbols := dict -}}
{{- $_ := set $symbols "GREETING" (dict "body" `GREETING=hello`) -}}
{{- $_ := set $symbols "greet" (dict
  "needs" (list "GREETING" "name")
  "body" `
# prints the greeting
#
# to the name $1
greet() {
  echo "${GREETING} $(name "$1")"
}
`) -}}
{{- $_ := set $symbols "name" (dict "needs" $nameNeeds "body" `name() { echo "$1"; }`) -}}
{{- $_ := set $symbols "unused" (dict "body" `unused() { :; }`) -}}
{{- if eq $error "body" -}}
{{- $_ := set $symbols "nobody" (dict) -}}
{{- $_ := set $symbols "greet" (merge (dict "needs" (list "GREETING" "name" "nobody")) $symbols.greet) -}}
{{- else if eq $error "environment" -}}
{{- $_ := set $symbols "" (dict "needs" (list "name") "body" "") -}}
{{- end -}}
{{- if .Values.environment -}}
{{- $_ := set $symbols "" (dict "body" "\n# the environment\nset -e\n") -}}
{{- end -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: linker-test
data:
  script: |
{{- include "linker" (dict "symbols" $symbols "needs" (.Values.needs | default (list "greet"))) | nindent 4 }}
EOF
# the linked script, the arguments go to helm
linker_script() {
  "${HELM:-helm}" template linker-test "${linker_chart}" "$@" | "${YQ:-yq}" '.data.script'
}
linker_expected='GREETING=hello

name() { echo "$1"; }

# prints the greeting
#
# to the name $1
greet() {
  echo "${GREETING} $(name "$1")"
}'
linker_check "the closure of the needs, the dependencies first, by name in each step" \
  test "$(linker_script)" = "${linker_expected}"
linker_check "the script runs" test "$(bash -c "$(linker_script); greet world")" = "hello world"
linker_check "the environment always first" \
  test "$(linker_script --set environment=true --set-json 'needs=["name"]')" = "$(printf '# the environment\nset -e\n\nname() { echo "$1"; }')"
linker_check "the output is stable" test "$(linker_script)" = "$(linker_script)"
# the rendering fails with the message
linker_fails() {
  local out
  out=$("${HELM:-helm}" template linker-test "${linker_chart}" "${@:2}" 2>&1) && return 1
  grep -q "$1" <<< "${out}"
}
linker_check "fails on a symbol without a body" linker_fails "symbol nobody needs a body" --set error=body
linker_check "fails on an environment with needs" linker_fails 'the environment (symbol "") has no needs' --set error=environment
linker_check "fails on an undefined need" linker_fails "undefined symbol missing (needed by the script)" --set-json 'needs=["missing"]'
linker_check "fails on an undefined dependency" linker_fails "undefined symbol missing (needed by name)" --set error=undefined
linker_check "fails on a cycle" linker_fails "a cycle among the symbols greet, name" --set error=cycle
rm -rf "${linker_chart}"

# tools: gen-pki.sh extracted from the chart (manifests.secret_tools) generates
# the CAs and the service account key as a values override the chart takes,
# the errors of openssl are shown

echo "[tools] gen-pki.sh"
tools_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] tools: ${msg}"
  else
    echo "  ❌ [FAIL] tools: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
tools_dir=$(mktemp -d)
"${HELM:-helm}" template kubeadm kubeadm --set manifests.secret_tools=true \
  | sed -n 's/^ *gen-pki.sh: *\(.*\)/\1/p' | base64 -d > "${tools_dir}/gen-pki.sh"
tools_values="${tools_dir}/out/values-pki.yaml"
tools_check "generates the values" bash "${tools_dir}/gen-pki.sh" --out-file "${tools_values}" --days 30
tools_check "the values aren't readable by others" test "$(stat -c %a "${tools_values}" 2>/dev/null || stat -f %Lp "${tools_values}")" = 600
tools_check "the certs" test "$("${YQ:-yq}" '.certs | keys | join(" ")' "${tools_values}")" = "ca etcd_ca front_proxy_ca sa"
# the pem of the values to a file
tools_pem() {
  "${YQ:-yq}" ".certs.$1" "${tools_values}" > "${tools_dir}/$2"
}
tools_ca() {
  local name="$1" cn="$2"
  tools_pem "${name}.crt" "${name}.crt" && tools_pem "${name}.key" "${name}.key" &&
    openssl verify -CAfile "${tools_dir}/${name}.crt" "${tools_dir}/${name}.crt" > /dev/null &&
    openssl x509 -in "${tools_dir}/${name}.crt" -noout -subject | grep -q "CN *= *${cn}$" &&
    openssl x509 -in "${tools_dir}/${name}.crt" -noout -text | grep -q "CA:TRUE" &&
    # --days 30: valid in 29 days, not in 31
    openssl x509 -in "${tools_dir}/${name}.crt" -noout -checkend $((29 * 86400)) > /dev/null &&
    ! openssl x509 -in "${tools_dir}/${name}.crt" -noout -checkend $((31 * 86400)) > /dev/null &&
    test "$(openssl x509 -in "${tools_dir}/${name}.crt" -noout -pubkey)" = \
      "$(openssl pkey -in "${tools_dir}/${name}.key" -pubout)"
}
tools_check "ca: self-signed CA with its key" tools_ca ca kubernetes
tools_check "etcd_ca: self-signed CA with its key" tools_ca etcd_ca etcd-ca
tools_check "front_proxy_ca: self-signed CA with its key" tools_ca front_proxy_ca front-proxy-ca
tools_sa() {
  tools_pem sa.key sa.key && tools_pem sa.pub sa.pub &&
    test "$(openssl pkey -in "${tools_dir}/sa.key" -pubout)" = "$(cat "${tools_dir}/sa.pub")"
}
tools_check "sa: the key pair" tools_sa
# the chart with the generated values: the CA goes to the control plane nodes
# (fingerprints: yq adds a newline to the pem)
tools_chart() {
  local crt
  crt=$("${HELM:-helm}" template kubeadm kubeadm -f "${tools_values}" \
    | "${YQ:-yq}" 'select(.kind == "Secret" and .metadata.name == "kubeadm-service-fs-ctrl") | .data["ctrl.tar"]' \
    | base64 -d | tar -xO -f - _pkipub/ca.crt) || return 1
  test "$(openssl x509 -noout -fingerprint <<< "${crt}")" = \
    "$(openssl x509 -in "${tools_dir}/ca.crt" -noout -fingerprint)"
}
tools_check "the chart takes the values" tools_chart
tools_error() {
  local out
  out=$(bash "${tools_dir}/gen-pki.sh" --out-file "${tools_dir}/error.yaml" --days invalid 2>&1) && return 1
  grep -q "openssl req failed" <<< "${out}"
}
tools_check "the error of openssl is shown" tools_error
rm -rf "${tools_dir}"

# for a parent cluster: the CA as a tls Secret and the secrets builder, which
# builds the kubeconfig of the cluster with an admin certificate issued with it

echo "[parent] the CA secret, the secrets builder"
parent_check() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ [OK] parent: ${msg}"
  else
    echo "  ❌ [FAIL] parent: ${msg}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
parent_dir=$(mktemp -d)
parent_values=(-f kubeadm/overrides/test/pki-ca.yaml --set cluster_config.kubernetesVersion=v1.37.0
  --set kubeconfig.controlPlaneEndpoint=10.0.0.10:6443 --set manifests.secret_ca_tls=true
  --set manifests.secret_kubeconfig=true --set manifests.deployment_secrets_builder=true
  --set manifests.rbac_secrets_builder=true)
"${HELM:-helm}" template kubeadm kubeadm > "${parent_dir}/default.yaml"
"${HELM:-helm}" template kubeadm kubeadm "${parent_values[@]}" > "${parent_dir}/parent.yaml"
# the value of the yq expression on the object of the file is the expected one
parent_eq() {
  [ "$("${YQ:-yq}" "select(.kind == \"$2\" and .metadata.name == \"$3\") | $4" "${parent_dir}/$1")" = "$5" ]
}
parent_absent() {
  [ -z "$("${YQ:-yq}" 'select(.metadata.name == "kubeadm-service-ca" or .metadata.name == "kubeadm-service-kubeconfig" or .metadata.name == "kubeadm-service-secrets-builder") | .kind' "${parent_dir}/default.yaml")" ]
}
# the script of the secrets builder is valid Python
parent_script() {
  "${YQ:-yq}" 'select(.kind == "ConfigMap" and .metadata.name == "kubeadm-service-bin") | .data.build_secrets' \
    "${parent_dir}/parent.yaml" > "${parent_dir}/build_secrets.py"
  python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "${parent_dir}/build_secrets.py"
}
parent_check "nothing by default" parent_absent
parent_check "no script by default" parent_eq default.yaml ConfigMap kubeadm-service-bin '.data | has("build_secrets")' false
parent_check "ca: tls secret" parent_eq parent.yaml Secret kubeadm-service-ca .type kubernetes.io/tls
parent_check "ca: certificate" parent_eq parent.yaml Secret kubeadm-service-ca '.data["tls.crt"] | @base64d' ca-crt-placeholder
parent_check "ca: key" parent_eq parent.yaml Secret kubeadm-service-ca '.data["tls.key"] | @base64d' ca-key-placeholder
parent_check "the kubeconfig secret without data" parent_eq parent.yaml Secret kubeadm-service-kubeconfig 'has("data")' false
parent_check "secrets builder: the script" parent_script
parent_check "secrets builder: the endpoint" parent_eq parent.yaml ConfigMap kubeadm-service-bin \
  '.data.build_secrets | test("ENDPOINT = \"10.0.0.10:6443\"")' true
parent_check "secrets builder: the admin of admin_credentials" parent_eq parent.yaml ConfigMap kubeadm-service-bin \
  '.data.build_secrets | test("ORGANIZATIONS = \\[\"kubeadm:cluster-admins\"\\]")' true
parent_check "secrets builder: the kubeadm of the cluster" parent_eq parent.yaml ConfigMap kubeadm-service-bin \
  '.data.build_secrets | test("KUBEADM_URL = \"https://dl.k8s.io/release/v1.37.0/bin/linux/\\$\\{arch\\}/\\$\\{name\\}\"")' true
parent_check "secrets builder: unprivileged" parent_eq parent.yaml Deployment kubeadm-service-secrets-builder \
  '(.spec.template.spec.securityContext.runAsNonRoot | tostring) + " " + .spec.template.spec.containers[0].securityContext.capabilities.drop[0] + " " + (.spec.template.spec.volumes | map(has("hostPath")) | any | tostring)' \
  "true ALL false"
parent_check "secrets builder: reads only the ca secret" parent_eq parent.yaml Role kubeadm-service-secrets-builder \
  '.rules[0].resourceNames | join(",")' kubeadm-service-ca
parent_check "secrets builder: writes only the kubeconfig secret" parent_eq parent.yaml Role kubeadm-service-secrets-builder \
  '(.rules[1].resourceNames | join(",")) + " " + (.rules[1].verbs | join(","))' "kubeadm-service-kubeconfig get,patch"
# the rendering fails with the message
parent_fails() {
  local msg="$1" out
  shift
  out=$("${HELM:-helm}" template kubeadm kubeadm "$@" 2>&1) && return 1
  grep -q "${msg}" <<< "${out}"
}
parent_check "ca without certs fails" parent_fails "needs certs.ca.crt and certs.ca.key" \
  --set manifests.secret_ca_tls=true
parent_check "secrets builder without the version fails" parent_fails "needs cluster_config.kubernetesVersion" \
  --set manifests.deployment_secrets_builder=true
rm -rf "${parent_dir}"

echo "[appVersion] the version the upgrade gate ends with"
app_version=$("${YQ:-yq}" .appVersion kubeadm/Chart.yaml)
upgrade_version=$("${YQ:-yq}" .cluster_config.kubernetesVersion ../tools/deployment/kubeadm/day2/upgrade.yaml)
if [ -n "${app_version}" ] && [ "${app_version}" = "${upgrade_version}" ]; then
  echo "  ✅ [OK] appVersion ${app_version}"
else
  echo "  ❌ [FAIL] Release mgmt: appVersion ${app_version} isn't the upgrade target ${upgrade_version}. Please align kubeadm/Chart.yaml with the day 2 target (tools/deployment/kubeadm/day2/upgrade.yaml)" >&2
  FAILURES=$((FAILURES + 1))
fi

echo
if [[ "${FAILURES}" -gt 0 ]]; then
  echo "❌ ${FAILURES} check(s) failed" >&2
  exit 1
fi
echo "✅ All checks passed"
