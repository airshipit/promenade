{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}

{{- $controlPlaneNodes := get (get $mainDict "fs") "ctrl" -}}
{{/* the kube-vip implementation of the VIP: a static pod on the control plane
     nodes, the leader (a Lease) announces the address (ARP, or BGP by the
     patch of the env), the workers reach the apiservers through it */}}
{{/* NOTE: the static pod can be patched with
     bundle.tpl."templates/phases/modules/vip/_pod-kube-vip.yaml.patch"
     (strategic merge patch) */}}
{{- $staticPod := tuple $envAll "templates/phases/modules/vip/_pod-kube-vip.yaml" $envAll (tuple $envAll $mainDict) | include "kubeadm.bundle.patched_template" -}}
{{- $_ := set $controlPlaneNodes "_kubevip/kube-vip.yaml" (dict "content" $staticPod "dest_path" "etc/kubernetes/manifests/kube-vip.yaml" "file_mode" 0600 ) -}}

{{/* the argument (vip_setup kube_vip <arg>, vip.init_val):
     "<address>|<interface>", e.g. "10.248.0.10|brvxlan". Without the
     interface kube-vip takes the one of the default route */}}

#!define: vip_kube_vip_sync
#!needs: ensure_dir, compare_copy_file
{{- $manifestDirMode := tuple $envAll "/etc/kubernetes/manifests" | include "kubeadm.fs.dir_mode" }}
{{- $manifestDirOwner := tuple $envAll "/etc/kubernetes/manifests" | include "kubeadm.fs.dir_owner" }}
{{- $manifestMode := tuple $envAll "vip" "manifests" | include "kubeadm.fs.file_mode" }}
{{- $manifestOwner := tuple $envAll "vip" "manifests" | include "kubeadm.fs.file_owner" }}
# puts the kube-vip static pod with the address and the interface of the
# argument $1 on a control plane node. kube-vip reads admin.conf only at the start: it is
# restarted if admin.conf changed after it started (e.g. renewed by kubeadm
# upgrade), then the new container is waited for. One started after kubeadm
# wrote admin.conf, as on the bootstrap, is left alone: it can't start before
# (hostPath type File)
vip_kube_vip_sync() {
  local arg="$1"
  local address interface id started end
  local manifest="${ROOTFS}/etc/kubernetes/manifests/kube-vip.yaml"
  local admin_conf="${ROOTFS}/etc/kubernetes/admin.conf"

  if [ "${NODE_ROLE}" != "master" ]; then
    echo "vip(kube_vip) runs on the control plane nodes only"
    return 0
  fi
  IFS='|' read -r address interface <<< "${arg}"
  if [ -z "${address}" ]; then
    echo "vip(kube_vip) needs the argument \"<address>|<interface>\"" >&2
    return 1
  fi
  ensure_dir "${manifest%/*}" "{{ $manifestDirMode }}" "{{ $manifestDirOwner }}"
  sed -e "s|\${VIP_ADDRESS}|${address}|g" -e "s|\${VIP_INTERFACE}|${interface}|g" \
    "${ROOTFS}/run/kubeadm/ctrl/_kubevip/kube-vip.yaml" |
    compare_copy_file - "${manifest}" "{{ $manifestMode }}" "{{ $manifestOwner }}" || true
  echo "vip(kube_vip) is synced"

  # the bootstrap syncs before the runtime and crictl are there
  [ -f "${admin_conf}" ] && command -v crictl > /dev/null 2>&1 || return 0
  id=$(crictl ps --name kube-vip --state running -q | head -n 1)
  [ -n "${id}" ] || return 0
  started=$(crictl inspect "${id}" | sed -n 's/^ *"startedAt": *"\(.*\)".*/\1/p' | head -n 1)
  [ -n "${started}" ] && [ "$(date -d "${started}" +%s)" -lt "$(stat -c %Y "${admin_conf}")" ] || return 0
  echo "admin.conf changed after kube-vip started (${started}), restarting it"
  # the default RPC timeout of crictl is 2s, kube-vip releases the VIP on
  # SIGTERM
  crictl --timeout 30s stop --timeout 10 "${id}"
  end=$((SECONDS + 300))
  until crictl ps --name kube-vip --state running -q | grep -qv "^${id}"; do
    if [ "${SECONDS}" -ge "${end}" ]; then
      echo "kube-vip didn't start again"
      exit 1
    fi
    sleep 2
  done
}

#!define: vip_kube_vip_endpoint_check
#!needs: check_result
# warns if kube-vip of the argument $1 announces another address than the one
# of the endpoint $2
vip_kube_vip_endpoint_check() {
  local address="${1%%|*}"
  if [ "${address}" = "${2%:*}" ]; then
    check_result OK vip-endpoint "$2"
  else
    check_result WARN vip-endpoint "kube-vip announces ${address}, the control plane endpoint is $2"
  fi
}

#!define: vip_kube_vip_reconcile
# nothing: the address follows the apiservers by the leader election of
# kube-vip, the pass of the reconcile syncs the static pod (vip_sync)
vip_kube_vip_reconcile() {
  return 0
}
