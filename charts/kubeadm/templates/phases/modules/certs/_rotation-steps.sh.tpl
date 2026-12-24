{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}

# The steps of the CA rotation without downtime (manifests.job_cert_rotation)
# and of the renewal of the certificates kubeadm generates on a node.
# certs_rotation_nodes_run runs them by jobs pinned to the nodes, a pass on all
# the nodes before the next one.

#!define: certs_rotation_run_step
#!needs: reconcile_guard, backup, CERTS_CA_FILES, certs_sync
#!needs: kubeconfig_sync, kubelet_kubeconfig_sync_rc
#!needs: compare_copy_file, node_files_match_fsgroup_source_rc
#!needs: static_pods_stop, kubelet_restart_by_job
#!needs: check_run, certs_served_check, certs_kubelet_served_check, check_static_pods, check_api
#!needs: kubelet_mark_applied, kubeapiserver_mark_applied
#!needs: kubeadm_cluster_info, certs_refresh_sa_in_selected_pods
#!needs: kubeapiserver_wait_ready
#!needs: backup_exists_rc, certs_renewal_due_rc, certs_renew
{{- $pkipubMode := tuple $envAll "certs" "pkipub" | include "kubeadm.fs.file_mode" }}
{{- $pkipubOwner := tuple $envAll "certs" "pkipub" | include "kubeadm.fs.file_owner" }}
{{- $pkiprivMode := tuple $envAll "certs" "pkipriv" | include "kubeadm.fs.file_mode" }}
{{- $pkiprivOwner := tuple $envAll "certs" "pkipriv" | include "kubeadm.fs.file_owner" }}

# prints the PEM blocks of the files, each one once
_pem_merge() {
  awk '/^-----BEGIN /{b=""} {b=b $0 "\n"} /^-----END / && !(b in seen){seen[b]=1; printf "%s", b}' "$@"
}

# adds the CAs of the backup, the ones the node had before the rotation, to the
# CA files $2... (as in CERTS_CA_FILES) of the values unpacked to /run/kubeadm.
# The files of the node don't change, the syncs after it write both CAs there.
# The backup is the first one, taken with the lock. $1 is the order, kubeadm and
# the controller-manager take the first certificate of a file:
#   --from-backup-first, the CAs of the backup still sign;
#   --from-values-first, the CAs of the values sign.
# Runs once per unpacking: a second run doesn't change the order
_certs_ca_merge_in_archive_dir() {
  local order="$1" backup file src dst
  case "${order}" in
    --from-backup-first|--from-values-first) ;;
    *) echo "_certs_ca_merge_in_archive_dir: --from-backup-first or --from-values-first, not ${order}" >&2; return 1 ;;
  esac
  shift
  backup=$(ls -1d "${ROOTFS}{{ $envAll.Values.backup.dir }}"/*/ 2> /dev/null | head -n 1) || true
  if [ -z "${backup}" ]; then
    echo "_certs_ca_merge_in_archive_dir: no backup of the node with the old CAs" >&2
    return 1
  fi
  for file in "$@"; do
    src="${ROOTFS}/run/kubeadm/${file%%:*}"
    dst="${backup%/}${file#*:}"
    [ -f "${src}" ] && [ -f "${dst}" ] || continue
    case "${order}" in
      --from-backup-first) _pem_merge "${dst}" "${src}" | compare_copy_file - "${src}" || true ;;
      --from-values-first) _pem_merge "${src}" "${dst}" | compare_copy_file - "${src}" || true ;;
    esac
  done
}

# syncs only the files $@ (<file of the values>:<file of the node>, as in
# CERTS_CA_FILES), the ones the node has. certs_sync syncs all the certificates
# and the keys
_certs_sync_only_files() {
  local file src dst
  for file in "$@"; do
    src="${ROOTFS}/run/kubeadm/${file%%:*}"
    dst="${ROOTFS}${file#*:}"
    [ -f "${src}" ] && [ -f "${dst}" ] || continue
    compare_copy_file "${src}" "${dst}" || true
  done
}

# sets the CA the controller-manager issues the certificates of kubelet with. It
# refuses ca.crt with two CAs in it, so during the rotation its flags
# --cluster-signing-cert-file and --cluster-signing-key-file point at
# ca-signer.crt and ca-signer.key, which hold one CA. $1 is where it is from:
#   node, the first CA of ca.crt of the node: the old one in pass 1, the new one
#   in pass 2;
#   values, the CA of the values;
#   ca.crt, the flags point at ca.crt and ca.key again, as kubeadm wrote them,
#   and the ca-signer files are removed.
# kubelet restarts the controller-manager when its manifest changes. The
# manifest is written only if a flag changes: check_static_pods waits for a
# pod newer than the manifest
_point_controller_manager_ca_to() {
  local pki="/etc/kubernetes/pki"
  local manifest="${ROOTFS}/etc/kubernetes/manifests/kube-controller-manager.yaml"
  local crt key
  [ -f "${manifest}" ] || return 0
  case "$1" in
    node)
      crt="${ROOTFS}${pki}/ca.crt"
      key="${ROOTFS}${pki}/ca.key"
      ;;
    values)
      crt="${ROOTFS}/run/kubeadm/ctrl/_pkipub/ca.crt"
      key="${ROOTFS}/run/kubeadm/ctrl/_pkipriv/ca.key"
      ;;
    ca.crt)
      if grep -q "^ *- --cluster-signing-cert-file=${pki}/ca-signer.crt$" "${manifest}"; then
        sed "${SED_INPLACE[@]}" \
          -e "s|^\( *- --cluster-signing-cert-file=\)${pki}/ca-signer.crt$|\1${pki}/ca.crt|" \
          -e "s|^\( *- --cluster-signing-key-file=\)${pki}/ca-signer.key$|\1${pki}/ca.key|" "${manifest}"
      fi
      rm -f "${ROOTFS}${pki}/ca-signer.crt" "${ROOTFS}${pki}/ca-signer.key"
      return 0
      ;;
    *) echo "_point_controller_manager_ca_to: node, values or ca.crt, not $1" >&2; return 1 ;;
  esac
  # compare_copy_file reads stdin without its source file
  if [ ! -f "${key}" ]; then
    echo "_point_controller_manager_ca_to: no key of the CA ${key}" >&2
    return 1
  fi
  awk '{print} /^-----END /{exit}' "${crt}" |
    compare_copy_file - "${ROOTFS}${pki}/ca-signer.crt" "{{ $pkipubMode }}" "{{ $pkipubOwner }}" || true
  compare_copy_file "${key}" "${ROOTFS}${pki}/ca-signer.key" "{{ $pkiprivMode }}" "{{ $pkiprivOwner }}" || true
  if grep -q "^ *- --cluster-signing-cert-file=${pki}/ca.crt$" "${manifest}"; then
    sed "${SED_INPLACE[@]}" \
      -e "s|^\( *- --cluster-signing-cert-file=\)${pki}/ca.crt$|\1${pki}/ca-signer.crt|" \
      -e "s|^\( *- --cluster-signing-key-file=\)${pki}/ca.key$|\1${pki}/ca-signer.key|" "${manifest}"
  fi
}

# embeds the CA files of the node into the kubeconfigs /etc/kubernetes/$@.conf,
# the ones the node has: kubeadm embeds the first certificate of ca.crt only.
# The kubeconfigs of the values point to the files and stay as they are
_patch_kubeconfig_with_embedded_ca() {
  local conf ca
  for conf in "$@"; do
    ca="${ROOTFS}/etc/kubernetes/pki/ca.crt"
    [ "${conf}" != kubelet ] || ca="${ROOTFS}/etc/kubernetes/pki/kubelet-client-ca.pem"
    conf="${ROOTFS}/etc/kubernetes/${conf}.conf"
    [ -f "${conf}" ] && [ -f "${ca}" ] || continue
    sed "${SED_INPLACE[@]}" "s|^\( *certificate-authority-data:\).*|\1 $(base64 < "${ca}" | tr -d '\n')|" "${conf}"
  done
}

# 0 if the static pod $1 of the node runs since before the last write of one
# of the files $2... of /etc/kubernetes/pki, the ones it has to restart for.
# Seconds where the mocks run (BSD date): a write in the second it started
# counts as later
_rotate_stale_rc() {
  local component="$1" pods containers created file
  shift
  pods=$(crictl pods -q --namespace kube-system --label "component=${component}")
  [ -n "${pods}" ] || return 1
  containers=$(crictl ps --pod "${pods%%[[:space:]]*}" -o yaml)
  created=$(sed -n 's/^ *createdAt: *"\{0,1\}\([0-9]*\)"\{0,1\}$/\1/p' <<< "${containers}" | head -n 1)
  [ -n "${created}" ] || return 1
  for file in "$@"; do
    file="${ROOTFS}/etc/kubernetes/pki/${file}"
    [ -f "${file}" ] && [ "$(date -r "${file}" +%s)" -ge "$((created / 1000000000))" ] && return 0
  done
  return 1
}

# the checks after the restart of static pods: kubelet shows them not ready
# only after a while, until then their mirror pods are the ready ones of before.
# certs_served_check waits for the apiserver and etcd to serve the
# certificates of their files, which they reload by themselves.
# No vip_check: it syncs the VIP with the new values and restarts it
_rotate_check() {
  sleep {{ $envAll.Values.anchor.reconcile.kubelet_settle_delay | int }}
  check_run certs_served_check certs_kubelet_served_check check_static_pods check_api
}

# restarts the static pods $@ of the node in this order, then kubelet (see
# the table above certs_rotation_run_step). The apiserver and etcd restart only
# if they run since before the last write of one of their files of the table, so
# a rerun of the pass skips them; a CA file written again with the same CAs in
# another order counts too. The apiserver stops before etcd, the only one it
# reaches: it doesn't listen anymore by then. kubelet_restart_by_job waits until
# the node is back. The other apiservers serve meanwhile
_rotate_restart() {
  local component components=""
  for component in "$@"; do
    case "${component}" in
      kube-apiserver)
        _rotate_stale_rc kube-apiserver sa.pub sa.key etcd/ca.crt \
          apiserver-kubelet-client.crt || continue
        ;;
      etcd)
        _rotate_stale_rc etcd etcd/ca.crt etcd/ca-peer.crt || continue
        ;;
    esac
    components="${components} ${component}"
  done
  if [ -n "${components}" ]; then
    static_pods_stop --no-stopp ${components}
  fi
  kubelet_restart_by_job
  _rotate_check
}

# restarts what reads the renewed kubeconfigs only at its start and the
# apiserver for its client certificate for kubelet. etcd reloads the renewed
# certificates by itself, kubelet keeps its own one
_rotate_renew_restart() {
  static_pods_stop --no-stopp kube-apiserver kube-controller-manager kube-scheduler kube-vip
  kubeapiserver_wait_ready
}

# What a step restarts follows from what the components read only at their
# start (the sources of Kubernetes v1.36). The rest they reload by themselves
# within a minute: the apiserver its serving certificate, its client
# certificates for etcd and the front proxy, the CA of its clients and of the
# front proxy; etcd its own certificates; kubelet the CA of its clients; the
# controller-manager the CA it signs with. A kubeconfig kubeadm wrote embeds
# its CA and certificate. The apiserver reloads its client certificate for
# kubelet too, on the next new connection to a kubelet or within 5 minutes, but
# then closes all its connections to the kubelets: logs and exec in progress
# break, and the request that opened the new connection fails. So it restarts
# for this certificate as for the files it reads only at its start.
#
#   static pod / service     read only at its start
#   kube-apiserver           sa.pub, sa.key, etcd/ca.crt
#                            (and apiserver-kubelet-client.crt, see above)
#   etcd                     etcd/ca.crt, etcd/ca-peer.crt
#   kube-controller-manager  controller-manager.conf, ca.crt, sa.key
#   kube-scheduler           scheduler.conf
#   kube-vip                 admin.conf
#   kubelet                  kubelet.conf
#
#   step   restarted
#   1, 3   the apiserver if the service account key or the etcd CA changes,
#          etcd if the etcd CA changes, the controller-manager, the scheduler,
#          kube-vip and kubelet: the CAs of the kubeconfigs change
#   sign   the controller-manager: it reloads the CA it signs with by itself,
#          the restart makes sure it signs with the new one before pass 2
#   2      as in pass 1 but etcd: its CA files hold the same CAs, only the new
#          one goes first. The apiserver for the new service account key
#          or its new client certificate for kubelet
#   renew  the apiserver for its client certificate for kubelet, the
#          controller-manager, the scheduler and kube-vip for their renewed
#          kubeconfigs
#
# the step $1:
#   lock, the lock of the reconcile and the backup of the node, its CAs are
#   the old ones of the rotation;
#   1, the new CAs are trusted, the old ones still sign;
#   sign, on a control plane node when kubeadm generates the certificates:
#   the new CA signs the CSRs, so that the certificates kubelet requests in
#   pass 2 are of the new CA whichever controller-manager signs them. The
#   leader may be on a node before its pass 2: without this step it signs with
#   the old CA, and the apiserver refuses that kubelet after pass 3;
#   2, the keys of the new CAs and the certificates they issue;
#   3, the old CAs aren't trusted anymore;
#   publish, on a control plane node: the CAs of cluster-info and of
#   extension-apiserver-authentication;
#   refresh, on a control plane node: the pods keep the CA and the service
#   account token they started with, they restart one by one;
#   unlock, the backups go and the reconcile goes on;
#   renew, on a control plane node: the certificates kubeadm generates if
#   one of them is due, the lock and the backup around it, the backup back on
#   a failure
certs_rotation_run_step() {
  case "$1" in
    lock)
      reconcile_guard
      [ -n "$(ls -A "${ROOTFS}{{ $envAll.Values.backup.dir }}")" ] || backup
      ;;
    1)
      _point_controller_manager_ca_to node
      _certs_ca_merge_in_archive_dir --from-backup-first "${CERTS_CA_FILES[@]}"
      # both CAs go to the node, the certificates and the keys stay till pass 2
      _certs_sync_only_files "${CERTS_CA_FILES[@]}"
      _patch_kubeconfig_with_embedded_ca admin super-admin controller-manager scheduler kubelet
      _rotate_restart kube-apiserver etcd kube-controller-manager kube-scheduler kube-vip
      ;;
    sign)
      _point_controller_manager_ca_to values
      # the manifest doesn't change, kubelet doesn't restart it
      static_pods_stop --no-stopp kube-controller-manager
      _rotate_check
      ;;
    2)
      _certs_ca_merge_in_archive_dir --from-values-first "${CERTS_CA_FILES[@]}"
      certs_sync
      kubeconfig_sync
      kubelet_kubeconfig_sync_rc || true
{{- if not (($envAll.Values.certs).apiserver_kubelet_client).crt }}
      # kubeadm generates the rest from the new CAs, a worker gets the client
      # certificate of kubelet by the TLS bootstrap when kubelet restarts below
      if [ "${NODE_ROLE}" == "master" ]; then
        certs_generate_with_kubeadm #!needs: certs_generate_with_kubeadm
      else
        kubelet_tls_bootstrap_prepare #!needs: kubelet_tls_bootstrap_prepare
      fi
{{- end }}
      _point_controller_manager_ca_to node
      _patch_kubeconfig_with_embedded_ca admin super-admin controller-manager scheduler kubelet
      _rotate_restart kube-apiserver kube-controller-manager kube-scheduler kube-vip
{{- if not (($envAll.Values.certs).apiserver_kubelet_client).crt }}
      [ "${NODE_ROLE}" == "master" ] || kubelet_tls_bootstrap_wait #!needs: kubelet_tls_bootstrap_wait
{{- end }}
      ;;
    3)
      certs_sync
      kubelet_kubeconfig_sync_rc || true
      _point_controller_manager_ca_to ca.crt
      _patch_kubeconfig_with_embedded_ca admin super-admin controller-manager scheduler kubelet
      _rotate_restart kube-apiserver etcd kube-controller-manager kube-scheduler kube-vip
      # if the values change only the CAs, everything is applied: the reconcile
      # doesn't restart kubelet and the apiserver again. The other changes are
      # left to the reconcile: their files aren't written here, so a rerun of
      # the pass sees them too
      if node_files_match_fsgroup_source_rc all/_kubelet/kubelet:/etc/default/kubelet \
        all/_kubelet/kubelet.service:/etc/systemd/system/kubelet.service \
        all/_kubelet/kubelet_config.yaml:/var/lib/kubelet/config.yaml; then
        kubelet_mark_applied
      fi
      if node_files_match_fsgroup_source_rc "ctrl/_kubeadmapiserver/*:/etc/kubernetes/apiserver/"; then
        kubeapiserver_mark_applied
      fi
      ;;
    publish) kubeadm_cluster_info ;;
    refresh) certs_refresh_sa_in_selected_pods rolling ;;
    unlock) backup remove ;;
    renew)
      # a CA rotation or a rebootstrap holds the lock, its unlock is not ours
      if backup_exists_rc; then
        echo "the reconcile is locked, nothing is renewed"
      elif certs_renewal_due_rc; then
        reconcile_guard
        backup
        # on a failure the certificates of the backup come back and the
        # reconcile goes on with them. The subshell catches the exits of the
        # waits
        if ! (certs_renew && _rotate_renew_restart && _rotate_check); then
          backup restore
          _rotate_renew_restart
          backup remove
          echo "the renewal failed, the certificates of the backup are back" >&2
          return 1
        fi
        backup remove
      else
        echo "no certificate is due"
      fi
      ;;
    *)
      echo "certs_rotation_run_step: lock, 1, sign, 2, 3, publish, refresh, unlock or renew, not $1" >&2
      return 1
      ;;
  esac
}
