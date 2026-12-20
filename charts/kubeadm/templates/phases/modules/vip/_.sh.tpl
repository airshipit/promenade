{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}

{{- $symbols := get $mainDict "symbols" -}}
{{/* the implementations */}}
{{- range $module := $envAll.Values.vip.modules -}}
{{- $_ := tuple $envAll (printf "templates/phases/modules/vip/_%s.sh.tpl" $module) (tuple $envAll $mainDict) | include "kubeadm.bundle.template" | tuple $symbols | include "linker_symbols_from_sh" -}}
{{- end -}}

# The VIP of the control plane endpoint. An implementation of vip.modules is
# _<module>.sh.tpl, it defines vip_<module>_sync and vip_<module>_reconcile,
# which vip_sync and vip_reconcile call with the argument of the node.
# vip_setup saves the implementation of the node and its argument to VIP_FILE,
# the others read them from there.

#!define: VIP_FILE
# the implementation and the argument of the VIP the node was bootstrapped with
VIP_FILE="${ROOTFS}/etc/kubernetes/kubeadm/addons/vip"

#!define: vip_save
#!needs: ensure_dir, VIP_FILE
{{- $addonsDirMode := tuple $envAll "/etc/kubernetes/kubeadm/addons" | include "kubeadm.fs.dir_mode" }}
{{- $addonsDirOwner := tuple $envAll "/etc/kubernetes/kubeadm/addons" | include "kubeadm.fs.dir_owner" }}
# saves the implementation $1 and its argument $2 to VIP_FILE
vip_save() {
  ensure_dir "${VIP_FILE%/*}" "{{ $addonsDirMode }}" "{{ $addonsDirOwner }}"
  printf '%s\n%s\n' "$1" "$2" > "${VIP_FILE}"
}

#!define: vip_setup
#!needs: vip_save, vip_sync
# saves the VIP of the node to VIP_FILE and syncs it, a VIP with an empty
# argument isn't saved. The arguments "<implementation> <argument>" replace
# vip.init_argname and vip.init_val
vip_setup() {
  local argname="{{ $envAll.Values.vip.init_argname | default "" }}"
  local arg="{{ tpl ($envAll.Values.vip.init_val | default "") $envAll }}"
  [ $# -eq 0 ] || { argname="$1"; arg="${2:-}"; }
  case " {{ join " " $envAll.Values.vip.modules }} " in
    *" ${argname} "*) ;;
    *) echo "unknown VIP implementation '${argname}' (vip.modules: {{ join " " $envAll.Values.vip.modules }})" >&2; return 1 ;;
  esac
  [ -z "${arg}" ] || vip_save "${argname}" "${arg}"
  vip_sync
}

#!define: vip_sync
#!needs: VIP_FILE, vip_configured
{{- range $module := $envAll.Values.vip.modules }}
#!needs: vip_{{ $module }}_sync
{{- end }}
# syncs the VIP the node was bootstrapped with, nothing if it has none: the
# static pod and its config, see the implementation
vip_sync() {
  local argname arg
  vip_configured > /dev/null || return 0
  { read -r argname; read -r arg; } < "${VIP_FILE}" || true
  case "${argname}" in
{{- range $module := $envAll.Values.vip.modules }}
    {{ $module }}) vip_{{ $module }}_sync "${arg}" ;;
{{- end }}
    *) echo "the node was bootstrapped with the VIP '${argname}', not in vip.modules ({{ join " " $envAll.Values.vip.modules }})" >&2; return 1 ;;
  esac
}

#!define: vip_configured
#!needs: VIP_FILE, vip_save
# prints the implementation of the VIP the node was bootstrapped with, fails if
# it has none
vip_configured() {
  local argname="{{ $envAll.Values.vip.init_argname | default "" }}"
  local arg="{{ tpl ($envAll.Values.vip.init_val | default "") $envAll }}"
  # a node bootstrapped before VIP_FILE existed gets the VIP of the values, an
  # empty one isn't saved so the values can set it later
  if [ ! -f "${VIP_FILE}" ]; then
    [ -n "${argname}" ] && [ -n "${arg}" ] || return 1
    vip_save "${argname}" "${arg}"
  fi
  read -r argname < "${VIP_FILE}" || true
  [ -n "${argname}" ] && echo "${argname}"
}

#!define: vip_reconcile
#!needs: VIP_FILE, vip_configured
{{- range $module := $envAll.Values.vip.modules }}
#!needs: vip_{{ $module }}_reconcile
{{- end }}
# keeps the VIP the node was bootstrapped with in sync with the control plane
# endpoints, nothing if it has none
vip_reconcile() {
  local argname arg
  vip_configured > /dev/null || return 0
  { read -r argname; read -r arg; } < "${VIP_FILE}" || true
  case "${argname}" in
{{- range $module := $envAll.Values.vip.modules }}
    {{ $module }}) vip_{{ $module }}_reconcile "${arg}" ;;
{{- end }}
    *) echo "the node was bootstrapped with the VIP '${argname}', not in vip.modules ({{ join " " $envAll.Values.vip.modules }})" >&2; return 1 ;;
  esac
}

#!define: vip_endpoint_check
#!needs: VIP_FILE, vip_configured
{{- range $module := $envAll.Values.vip.modules }}
#!needs: vip_{{ $module }}_endpoint_check
{{- end }}
# warns if the VIP of the node doesn't serve the control plane endpoint kubeadm
# gets with the arguments $@: the one of --control-plane-endpoint, of the
# --config file or kubeconfig.controlPlaneEndpoint. Nothing if the node has no
# VIP
vip_endpoint_check() {
  local endpoint="{{ $envAll.Values.kubeconfig.controlPlaneEndpoint }}"
  local argname arg next="" given="" config=""
  argname=$(vip_configured) || return 0
  for arg in "$@"; do
    case "${next}" in
      endpoint) given="${arg}" ;;
      config) config="${ROOTFS}${arg}" ;;
    esac
    [ -z "${next}" ] || { next=""; continue; }
    case "${arg}" in
      --control-plane-endpoint) next=endpoint ;;
      --control-plane-endpoint=*) given="${arg#*=}" ;;
      --config) next=config ;;
      --config=*) config="${ROOTFS}${arg#*=}" ;;
    esac
  done
  if [ -z "${given}" ] && [ -f "${config}" ]; then
    given=$(sed -n '/^ *controlPlaneEndpoint:/{s/^ *controlPlaneEndpoint: *//;s/["'"'"']//g;p;q;}' "${config}")
  fi
  endpoint="${given:-${endpoint}}"
  arg=$(sed -n 2p "${VIP_FILE}")
  case "${argname}" in
{{- range $module := $envAll.Values.vip.modules }}
    {{ $module }}) vip_{{ $module }}_endpoint_check "${arg}" "${endpoint}" ;;
{{- end }}
  esac
}

#!define: vip_check
#!needs: check_result, vip_configured, vip_reconcile
# checks that the VIP of the node follows the apiservers by running
# vip_reconcile once
vip_check() {
  local argname
  if ! argname=$(vip_configured); then
    check_result SKIP vip "the node has no VIP"
  elif vip_reconcile; then
    check_result OK vip "the ${argname} VIP follows the apiservers"
  else
    check_result FAIL vip "the ${argname} VIP can't follow the apiservers (see above)"
  fi
  return 0
}
