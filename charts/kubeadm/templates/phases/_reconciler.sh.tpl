{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}

# The steps of the reconcile pass. reconcile decides what the pass does, the
# steps do it; each one can be replaced in _overrides.sh.tpl. The steps aren't
# called in conditions: errexit doesn't work inside a function called there.

{{- if not $envAll.Values.deprecated.airship_migration.enabled }}

#!define: reconcile_wait_node_bootstrapped
#!needs: RECONCILE_DIR, node_info_load, node_info_field
# waits for the end of the bootstrap of the node: kubelet registers it with the
# labels of the anchor while kubeadm still runs. The bootstrap records the
# kubelet files last. It fails when the anchor stops
reconcile_wait_node_bootstrapped() {
  until [ -n "$(node_info_field "$(node_info_load)" kubelet_applied)" ]; do
    echo "waiting for the end of the bootstrap: the node has no annotation last-applied-kubelet-cfg-sha256. If the bootstrap is over without it, set it to any value: the reconcile applies the configuration again"
    [ ! -e "${RECONCILE_DIR}/stop" ] || return 1
    sleep 10
  done
}
{{- end }}

#!define: reconcile_preconditions
#!needs: reconcile_wait_rebootstrap
# waits or stops before the pass touches the node
reconcile_preconditions() {
  # waits while a rebootstrap is in progress
  reconcile_wait_rebootstrap
{{- if $envAll.Values.deprecated.wait_airship_join.enabled }}
  # on a new worker the join script of Airship removes kubectl when it ends
  [ "${NODE_ROLE}" == "master" ] || wait_airship_join #!needs: wait_airship_join
{{- end }}
{{- if not $envAll.Values.deprecated.airship_migration.enabled }}
  #!needs: reconcile_wait_node_bootstrapped
  {{- if $envAll.Values.deprecated.wait_airship_join.enabled }}
  # the workers Airship joins have no annotations of the chart
  [ "${NODE_ROLE}" != "master" ] || reconcile_wait_node_bootstrapped
  {{- else }}
  reconcile_wait_node_bootstrapped
  {{- end }}
{{- end }}

{{- if $envAll.Values.manifests.job_cert_rotation }}
  # waits until the rotation or the rebootstrap puts the CAs and the service
  # account keys of the values on the node. The wait-rebootstrap file lets
  # their reconcile_guard lock the node meanwhile. It fails when the anchor
  # stops: the anchor of the new values can't start until this one ends
  #!needs: RECONCILE_DIR, certs_ca_guard
  until certs_ca_guard; do
    [ ! -e "${RECONCILE_DIR}/stop" ] || return 1
    touch "${RECONCILE_DIR}/wait-rebootstrap"
    sleep 30
    reconcile_wait_rebootstrap
  done
{{- else if $envAll.Values.anchor.reconcile.ca_guard }}
  # don't go further if the new CA is different, because the reconcile isn't
  # designed to change the CAs
  certs_ca_guard #!needs: certs_ca_guard
{{- end }}
}

#!define: reconcile_sync_binaries
#!needs: binaries_sync_rc
# syncs the binaries the pass runs and fails if kubeadm isn't the one of the
# version $1, because it couldn't upgrade to it. An empty $1 is the version of
# kubeadm
reconcile_sync_binaries() {
  local target_k8s_version="$1"
  binaries_sync_rc kubeadm kubectl crictl || true
  if [[ -n "${target_k8s_version}" && $(kubeadm version -o short) != "${target_k8s_version}" ]]; then
    echo "kubeadm $(kubeadm version -o short) on the node doesn't match kubernetesVersion ${target_k8s_version}, check binaries in values"
    exit 1
  fi
}

#!define: reconcile_airship_takeover
#!needs: RECONCILE_DIR, node_info_field
# the reconcile may run on a cluster bootstrapped by the previous Airship,
# whose nodes have no configurations of the chart marked as applied. The
# anchors of all such nodes may start together, so each one sleeps up to 30
# seconds. $1 is the state of the node from node_info_load
reconcile_airship_takeover() {
  if [[ -z $(node_info_field "$1" kubeadm_applied) && -z $(node_info_field "$1" kubelet_applied) ]]; then
    sleep $(shuf -i 1-30 -n 1)
{{- if $envAll.Values.deprecated.airship_migration.enabled }}
    # MIGRATION from Airship. Marks the node for airship_migration_cleanup at
    # the end of the pass
    touch "${RECONCILE_DIR}/airship-migration"
{{- end }}
  fi
{{- if $envAll.Values.deprecated.airship_migration.enabled }}
  # for reconcile_wait_node_bootstrapped: only a restart of kubelet sets it
  [ -n "$(node_info_field "$1" kubelet_applied)" ] || node_info_update kubelet_applied unknown #!needs: node_info_update
{{- end }}
}

#!define: reconcile_align_kubeadm_etcd_configs
#!needs: KUBERNETES_DIR, node_info_field
# the node runs etcd (the kubernetes-etcd label): kubeadm join and upgrade
# must not skip its phases. $1 is the state of the node from node_info_load
reconcile_align_kubeadm_etcd_configs() {
  local join_config="${ROOTFS}${KUBERNETES_DIR}/kubeadm/join_config.yaml"
  local upgrade_config="${ROOTFS}${KUBERNETES_DIR}/kubeadm/upgrade_config.yaml"
  [[ $(node_info_field "$1" etcd) == "enabled" ]] || return 0
  if [ -f "${join_config}" ]; then
    sed "${SED_INPLACE[@]}" '/check-etcd\|etcd-join/d' "${join_config}"
  fi
  if [ -f "${upgrade_config}" ]; then
    sed "${SED_INPLACE[@]}" -e 's/etcdUpgrade: false/etcdUpgrade: true/g' "${upgrade_config}"
  fi
}

#!define: reconcile_upload_cluster_config
#!needs: KUBERNETES_DIR, RECONCILE_DIR, kubeadm_node_config
# the reconcile may run on a cluster bootstrapped by the previous Airship,
# which kubeadm didn't create, so on a control plane node the
# ClusterConfiguration is uploaded and cluster-info is created here
reconcile_upload_cluster_config() {
  local tmp_dir rc=0
  [ "${NODE_ROLE}" == "master" ] && [ -f "${ROOTFS}${KUBERNETES_DIR}/admin.conf" ] || return 0
  # kubeadm mutates the kubeconfig passed via --kubeconfig if it is a default one
  # (/etc/kubernetes/admin.conf). Operate on a throwaway copy of admin.conf so the
  # synced /etc/kubernetes/admin.conf on the host is not modified.
  tmp_dir="$(mktemp -d -p "${RECONCILE_DIR}")"
  cp "${ROOTFS}${KUBERNETES_DIR}/admin.conf" "${tmp_dir}/admin.conf"

  # kubeadm join and upgrade node take the ClusterConfiguration from the
  # kubeadm-config ConfigMap, this phase creates or updates it and
  # kubelet-config
  kubeadm_node_config > "${tmp_dir}/config.yaml"
  kubeadm init phase upload-config all --config "${tmp_dir}/config.yaml" --kubeconfig "${tmp_dir}/admin.conf" || rc=$?

  # kubeadm init creates cluster-info and the RBAC of the TLS bootstrap in its
  # bootstrap-token phase. They are missing on a cluster kubeadm didn't
  # create, e.g. taken over from Airship
  # (TODO) move this check prior to kubeadm join command, as well add a check if kubeconfig
  # has been modified due to cert rotation
  if [ "${rc}" -eq 0 ] && ! kubectl get cm -n kube-public cluster-info; then
    kubeadm init phase bootstrap-token --kubeconfig "${tmp_dir}/admin.conf" || rc=$?
  fi

  rm -rf "${tmp_dir}"
  [ "${rc}" -eq 0 ] || exit "${rc}"
}

#!define: reconcile_kubelet_restart_required_rc
#!needs: kubelet_restart_required_rc, node_info_field
# 0 if kubelet has to restart: its files of the values aren't applied yet or
# it runs another version than $2, so its binary was upgraded. $1 is the state
# of the node from node_info_load
reconcile_kubelet_restart_required_rc() {
  kubelet_restart_required_rc "$1" || [[ $(node_info_field "$1" kubelet_version) != "$2" ]]
}

#!define: reconcile_restart
#!needs: kubeapiserver_wait_ready, kubelet_mark_applied, kubelet_restart_by_job
#!needs: node_drain, node_info_update, node_uncordon, service_restart_by_job
# restarts the runtime ($1 true) and kubelet ($2 true) in one drain of the
# node. Both false: only the drain and the uncordon, e.g. the node a dead pass
# left drained
reconcile_restart() {
  node_drain
  if [[ "$1" == true ]]; then
    service_restart_by_job {{ $envAll.Values.cri.service | quote }}
    # the static pods of the control plane restart with the runtime
    kubeapiserver_wait_ready
    node_info_update cri_restart ""
  fi
  if [[ "$2" == true ]]; then
    kubelet_restart_by_job
    kubelet_mark_applied
  fi
  node_uncordon
}

#!define: reconcile_ready
#!needs: RECONCILE_DIR
# makes the anchor ready if the node checks pass; $1 true: the pass changed the
# static pods, so kubelet restarts them first
reconcile_ready() {
  if [[ "$1" == true ]]; then
    sleep {{ $envAll.Values.anchor.reconcile.kubelet_settle_delay | int }}
  fi
{{- if $envAll.Values.anchor.reconcile.checks }}
  {{- $checks := list "certs_served_check" "certs_expiry_check" "check_static_pods" }}
  {{- if $envAll.Values.anchor.reconcile.vip }}
    {{- $checks = prepend $checks "vip_check" }}
  {{- end }}
  {{- if $envAll.Values.anchor.reconcile.kubelet_restart }}
    {{- $checks = append $checks "certs_kubelet_served_check" }}
  {{- else }}
    {{- $checks = append $checks "certs_kubelet_served_warn" }}
  {{- end }}
  check_run {{ join " " $checks }} #!needs: check_run, {{ join ", " $checks }}
{{- end }}
  touch "${RECONCILE_DIR}/ready"
}

#!define: reconcile_watch
#!needs: RECONCILE_DIR, kubeadm_action_required_rc
{{- if $envAll.Values.anchor.reconcile.kubelet_restart }}
#!needs: reconcile_kubelet_restart_required_rc
{{- end }}
# waits for the next change and returns, the anchor restarts with a new pass.
# $1 is the state of the node from node_info_load, $2 the target version
reconcile_watch() {
{{- $expiryCheck := and $envAll.Values.anchor.reconcile.checks (gt ($envAll.Values.checks.certs_expiry_days | int) 0) }}
{{- if $expiryCheck }}
  # reconcile_ready has just run certs_expiry_check
  local expiry_check_at=$((SECONDS + {{ $envAll.Values.anchor.reconcile.certs_expiry_period | int }}))
{{- end }}
  while true; do
    if [ -e "${RECONCILE_DIR}/stop" ] || kubeadm_action_required_rc "$1" \
{{- if $envAll.Values.anchor.reconcile.kubelet_restart }}
      || reconcile_kubelet_restart_required_rc "$1" "$2" \
{{- end }}
      ; then
      echo "Stopping"
      break
    fi
{{- if $envAll.Values.anchor.reconcile.vip }}
    # the VIP the node was bootstrapped with follows the control plane endpoints
    vip_reconcile || true #!needs: vip_reconcile
{{- end }}
{{- if $expiryCheck }}
    if [ "${SECONDS}" -ge "${expiry_check_at}" ]; then
      # a failure of the check doesn't stop the reconcile
      certs_expiry_check || true #!needs: certs_expiry_check
      expiry_check_at=$((SECONDS + {{ $envAll.Values.anchor.reconcile.certs_expiry_period | int }}))
    fi
{{- end }}
    sleep {{ $envAll.Values.anchor.reconcile.period }}
  done
}

#!define: reconcile
#!needs: binaries_sync_rc
#!needs: certs_sync
#!needs: cri_sync_rc
#!needs: kubeadm_action
#!needs: kubeadm_action_required_rc
#!needs: kubeadm_cleanup_upgrade_backups
#!needs: kubeadm_mark_applied
#!needs: kubeadm_sync
#!needs: kubeapiserver_mark_applied
#!needs: kubeapiserver_restart_required_rc
#!needs: kubeapiserver_wait_ready
#!needs: kubeconfig_sync
#!needs: kubelet_sync_rc
#!needs: node_info_field
#!needs: node_info_load
#!needs: node_info_update
#!needs: reconcile_airship_takeover
#!needs: reconcile_align_kubeadm_etcd_configs
#!needs: reconcile_preconditions
#!needs: reconcile_ready
#!needs: reconcile_restart
#!needs: reconcile_sync_binaries
#!needs: reconcile_upload_cluster_config
#!needs: reconcile_watch
#!needs: static_pods_stop
#!needs: wait_apiservers_upgraded
# applies the chart to the node, upgrading Kubernetes on it when the version
# changes and repairing its control plane, then waits for the next change and
# returns, the anchor restarts with a new pass
reconcile() {
  local node_info
  local cri_restart_required=false
  local kubelet_restart_required=false
  local node_drained=false
  # the pass restarted or recreated the static pods
  local changed=false
  local target_k8s_version={{ ($envAll.Values.cluster_config).kubernetesVersion | default "" | quote }}

  reconcile_preconditions
  # before any work, because the backups of failed passes may have filled the disk
  kubeadm_cleanup_upgrade_backups

  reconcile_sync_binaries "${target_k8s_version}"
  # if it isn't specified - kubeadm uses the version which corresponds to the binary
  [ -n "${target_k8s_version}" ] || target_k8s_version=$(kubeadm version -o short)

  # read previously stored node state and annotations
  node_info=$(node_info_load)
  reconcile_airship_takeover "${node_info}"

{{- if $envAll.Values.anchor.reconcile.os }}
  os_setup #!needs: os_setup
{{- end }}
{{- if $envAll.Values.anchor.reconcile.kube_cgroup }}
  kube_cgroup_setup #!needs: kube_cgroup_setup
{{- end }}

  # CRI update
{{- if $envAll.Values.anchor.reconcile.cri_install }}
  binary_cri_sync_rc && cri_restart_required={{ $envAll.Values.anchor.reconcile.cri_restart }} #!needs: binary_cri_sync_rc
{{- end }}

  # the runtime restarts with kubelet below, in the same drain. The node keeps
  # the need of the restart: a pass that dies before it leaves it to the next
  cri_sync_rc && cri_restart_required={{ $envAll.Values.anchor.reconcile.cri_restart }}
  if [[ "${cri_restart_required}" == true ]]; then
    node_info_update cri_restart true
  elif [[ -n $(node_info_field "${node_info}" cri_restart) ]]; then
    cri_restart_required=true
  fi

  kubeconfig_sync

  # Kubelet update
  kubelet_sync_rc || true
  [ "${NODE_ROLE}" == "master" ] || wait_apiservers_upgraded "${target_k8s_version}"
  binaries_sync_rc kubelet && kubelet_restart_required={{ $envAll.Values.anchor.reconcile.kubelet_restart }}

  certs_sync
  kubeadm_sync

  # the apiserver restarts if the files the chart writes for it aren't applied
  # yet. The node keeps what is applied: a pass that dies before the restart
  # leaves it to the next
  if kubeapiserver_restart_required_rc "${node_info}"; then
    static_pods_stop --no-stopp kube-apiserver
    kubeapiserver_wait_ready
    kubeapiserver_mark_applied
    changed=true
  fi

  reconcile_align_kubeadm_etcd_configs "${node_info}"
  reconcile_upload_cluster_config

{{- if $envAll.Values.deprecated.airship_migration.enabled }}
  [ "${NODE_ROLE}" == "master" ] && rename_cp_pods #!needs: rename_cp_pods
{{- end }}

{{- if $envAll.Values.anchor.reconcile.kubelet_restart }}
  reconcile_kubelet_restart_required_rc "${node_info}" "${target_k8s_version}" && kubelet_restart_required=true #!needs: reconcile_kubelet_restart_required_rc
{{- end }}

  # the anchor was restarted while a pass drained the node, e.g. because the new
  # kubelet or a runtime upgrade removed its container: the restart below
  # uncordons the node
  [[ -n $(node_info_field "${node_info}" kubelet_restarting) ]] && node_drained=true

  if kubeadm_action_required_rc "${node_info}"; then
    kubeadm_action "${node_info}"
    # kubeadm join or upgrade recreates the static pods of the control plane
    kubeapiserver_wait_ready
    kubeadm_mark_applied
    node_info=$(node_info_load)
    changed=true
  fi

  if [[ "${cri_restart_required}" == true || "${kubelet_restart_required}" == true || "${node_drained}" == true ]]; then
    reconcile_restart "${cri_restart_required}" "${kubelet_restart_required}"
    node_info=$(node_info_load)
    changed=true
  fi

{{- if $envAll.Values.deprecated.airship_migration.enabled }}
  airship_migration_cleanup #!needs: airship_migration_cleanup
{{- end }}

{{- if $envAll.Values.anchor.reconcile.vip }}
  # the VIP of the node, after the kubeadm action: e.g. kube-vip takes the
  # admin.conf renewed by kubeadm upgrade
  vip_sync #!needs: vip_sync
{{- end }}

  reconcile_ready "${changed}"
  reconcile_watch "${node_info}" "${target_k8s_version}"
}
