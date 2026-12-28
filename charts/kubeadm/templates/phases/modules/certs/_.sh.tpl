{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}

{{- $controlPlaneNodes := get (get $mainDict "fs") "ctrl" -}}
{{- $perNode := get (get $mainDict "fs") "ctrl-pernode" -}}

{{/* steps were taken from https://kubernetes.io/docs/reference/setup-tools/kubeadm/kubeadm-init/ certs part*/}}
{{- if $envAll.Values.certs -}}

  {{- if $envAll.Values.certs.ca -}}
    {{/* Populate pregenerated Kubernetes CA to provision identities for other Kubernetes components */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/ca.crt" (dict "content" $envAll.Values.certs.ca.crt "dest_path" "/etc/kubernetes/pki/ca.crt" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_adminpkipub/cluster-ca.pem" (dict "content" $envAll.Values.certs.ca.crt "dest_path" "/etc/kubernetes/admin/pki/cluster-ca.pem" "file_mode" 0600 ) -}}
    {{- if $envAll.Values.certs.ca.key -}}
      {{- $_ := set $controlPlaneNodes "_pkipriv/ca.key" (dict "content" $envAll.Values.certs.ca.key "dest_path" "/etc/kubernetes/pki/ca.key" "file_mode" 0600 ) -}}
    {{- end -}}
  {{- end -}}

  {{- if $envAll.Values.certs.admin -}}
    {{- $_ := set $controlPlaneNodes "_adminpkipub/admin.pem" (dict "content" $envAll.Values.certs.admin.crt "dest_path" "/etc/kubernetes/admin/pki/admin.pem" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_adminpkipriv/admin-key.pem" (dict "content" $envAll.Values.certs.admin.key "dest_path" "/etc/kubernetes/admin/pki/admin-key.pem" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.scheduler -}}
    {{/* Populate pregenerated client certificate of the scheduler */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/scheduler.pem" (dict "content" $envAll.Values.certs.scheduler.crt "dest_path" "/etc/kubernetes/pki/scheduler.pem" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_pkipriv/scheduler-key.pem" (dict "content" $envAll.Values.certs.scheduler.key "dest_path" "/etc/kubernetes/pki/scheduler-key.pem" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.controller_manager -}}
    {{/* Populate pregenerated client certificate of the controller-manager */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/controller-manager.pem" (dict "content" $envAll.Values.certs.controller_manager.crt "dest_path" "/etc/kubernetes/pki/controller-manager.pem" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_pkipriv/controller-manager-key.pem" (dict "content" $envAll.Values.certs.controller_manager.key "dest_path" "/etc/kubernetes/pki/controller-manager-key.pem" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.apiserver -}}
    {{/* Populate pregenerated certificate for serving the Kubernetes API */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/apiserver.crt" (dict "content" $envAll.Values.certs.apiserver.crt "dest_path" "/etc/kubernetes/pki/apiserver.crt" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_pkipriv/apiserver.key" (dict "content" $envAll.Values.certs.apiserver.key "dest_path" "/etc/kubernetes/pki/apiserver.key" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.apiserver_kubelet_client -}}
    {{/* Populate pregenerated certificate for the API server to connect to kubelet */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/apiserver-kubelet-client.crt" (dict "content" $envAll.Values.certs.apiserver_kubelet_client.crt "dest_path" "/etc/kubernetes/pki/apiserver-kubelet-client.crt" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_pkipriv/apiserver-kubelet-client.key" (dict "content" $envAll.Values.certs.apiserver_kubelet_client.key "dest_path" "/etc/kubernetes/pki/apiserver-kubelet-client.key" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.apiserver_etcd_client -}}
    {{/* Populate pregenerated certificate for the API server to connect to etcd */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/apiserver-etcd-client.crt" (dict "content" $envAll.Values.certs.apiserver_etcd_client.crt "dest_path" "/etc/kubernetes/pki/apiserver-etcd-client.crt" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_pkipriv/apiserver-etcd-client.key" (dict "content" $envAll.Values.certs.apiserver_etcd_client.key "dest_path" "/etc/kubernetes/pki/apiserver-etcd-client.key" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.front_proxy_ca -}}
    {{/* Populate pregenerated self-signed CA to provision identities for front proxy */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/front-proxy-ca.crt" (dict "content" $envAll.Values.certs.front_proxy_ca.crt "dest_path" "/etc/kubernetes/pki/front-proxy-ca.crt" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_pkipriv/front-proxy-ca.key" (dict "content" $envAll.Values.certs.front_proxy_ca.key "dest_path" "/etc/kubernetes/pki/front-proxy-ca.key" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.front_proxy_client -}}
    {{/* Populate pregenerated certificate for the front proxy client */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/front-proxy-client.crt" (dict "content" $envAll.Values.certs.front_proxy_client.crt "dest_path" "/etc/kubernetes/pki/front-proxy-client.crt" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_pkipriv/front-proxy-client.key" (dict "content" $envAll.Values.certs.front_proxy_client.key "dest_path" "/etc/kubernetes/pki/front-proxy-client.key" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.etcd_ca -}}
    {{/* Populate pregenerated self-signed CA to provision identities for etcd */}}
    {{- $_ := set $controlPlaneNodes "_etcdpub/ca.crt" (dict "content" $envAll.Values.certs.etcd_ca.crt "dest_path" "/etc/kubernetes/pki/etcd/ca.crt" "file_mode" 0600 ) -}}
    {{- if $envAll.Values.certs.etcd_ca.key -}}
      {{- $_ := set $controlPlaneNodes "_etcdpriv/ca.key" (dict "content" $envAll.Values.certs.etcd_ca.key "dest_path" "/etc/kubernetes/pki/etcd/ca.key" "file_mode" 0600 ) -}}
    {{- end -}}
  {{- end -}}
  {{- if $envAll.Values.certs.etcd_ca_peer -}}
    {{/* Populate pregenerated self-signed CA to provision identities for etcd (for peers) */}}
    {{- $_ := set $controlPlaneNodes "_etcdpub/ca-peer.crt" (dict "content" $envAll.Values.certs.etcd_ca_peer.crt "dest_path" "/etc/kubernetes/pki/etcd/ca-peer.crt" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.etcd_healthcheck_client -}}
    {{/* Populate pregenerated certificate for liveness probes to healthcheck etcd */}}
    {{- $_ := set $controlPlaneNodes "_etcdpub/healthcheck-client.crt" (dict "content" $envAll.Values.certs.etcd_healthcheck_client.crt "dest_path" "/etc/kubernetes/pki/etcd/healthcheck-client.crt" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_etcdpriv/healthcheck-client.key" (dict "content" $envAll.Values.certs.etcd_healthcheck_client.key  "dest_path" "/etc/kubernetes/pki/etcd/healthcheck-client.key" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- if $envAll.Values.certs.sa -}}
    {{/* Populate private key for signing service account tokens along with its public key */}}
    {{- $_ := set $controlPlaneNodes "_pkipub/sa.pub" (dict "content" $envAll.Values.certs.sa.pub "dest_path" "/etc/kubernetes/pki/sa.pub" "file_mode" 0600 ) -}}
    {{- $_ := set $controlPlaneNodes "_pkipriv/sa.key" (dict "content" $envAll.Values.certs.sa.key "dest_path" "/etc/kubernetes/pki/sa.key" "file_mode" 0600 ) -}}
  {{- end -}}

  {{- range $k,$v := $envAll.Values.certs.nodes -}}

    {{- $perNodeEntry := get $perNode $k | default (dict) -}}
    {{- $_ := set $perNode $k $perNodeEntry -}}
    {{/* Populate certificates for serving etcd and for its peers */}}
    {{- if $v.etcd_server -}}
      {{- $_ := set $perNodeEntry "_etcdpub/server.crt" (dict "content" $v.etcd_server.crt "dest_path" "/etc/kubernetes/pki/etcd/server.crt" "file_mode" 0600) -}}
      {{- $_ := set $perNodeEntry "_etcdpriv/server.key" (dict "content" $v.etcd_server.key "dest_path" "/etc/kubernetes/pki/etcd/server.key" "file_mode" 0600) -}}
    {{- end -}}
    {{- if $v.etcd_peer -}}
      {{- $_ := set $perNodeEntry "_etcdpub/peer.crt" (dict "content" $v.etcd_peer.crt "dest_path" "/etc/kubernetes/pki/etcd/peer.crt" "file_mode" 0600) -}}
      {{- $_ := set $perNodeEntry "_etcdpriv/peer.key" (dict "content" $v.etcd_peer.key "dest_path" "/etc/kubernetes/pki/etcd/peer.key" "file_mode" 0600) -}}
    {{- end -}}
    {{/* Populate pregenerated certificate for serving the Kubernetes API with
         the SANs of the node, as kubeadm issues it. It replaces certs.apiserver
         shared by all the control plane nodes */}}
    {{- if $v.apiserver -}}
      {{- $_ := set $perNodeEntry "_pkipub/apiserver.crt" (dict "content" $v.apiserver.crt "dest_path" "/etc/kubernetes/pki/apiserver.crt" "file_mode" 0600) -}}
      {{- $_ := set $perNodeEntry "_pkipriv/apiserver.key" (dict "content" $v.apiserver.key "dest_path" "/etc/kubernetes/pki/apiserver.key" "file_mode" 0600) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

#!define: certs_sync
#!needs: ensure_dir, group_dir_sync
{{- $kubernetesPkiDirMode := tuple $envAll "/etc/kubernetes/pki" | include "kubeadm.fs.dir_mode" }}
{{- $kubernetesPkiDirOwner := tuple $envAll "/etc/kubernetes/pki" | include "kubeadm.fs.dir_owner" }}
{{- $pkipubMode := tuple $envAll "certs" "pkipub" | include "kubeadm.fs.file_mode" }}
{{- $pkipubOwner := tuple $envAll "certs" "pkipub" | include "kubeadm.fs.file_owner" }}
{{- $pkiprivMode := tuple $envAll "certs" "pkipriv" | include "kubeadm.fs.file_mode" }}
{{- $pkiprivOwner := tuple $envAll "certs" "pkipriv" | include "kubeadm.fs.file_owner" }}
{{- $kubernetesPkiEtcdDirMode := tuple $envAll "/etc/kubernetes/pki/etcd" | include "kubeadm.fs.dir_mode" }}
{{- $kubernetesPkiEtcdDirOwner := tuple $envAll "/etc/kubernetes/pki/etcd" | include "kubeadm.fs.dir_owner" }}
{{- $etcdpubMode := tuple $envAll "certs" "etcdpub" | include "kubeadm.fs.file_mode" }}
{{- $etcdpubOwner := tuple $envAll "certs" "etcdpub" | include "kubeadm.fs.file_owner" }}
{{- $etcdprivMode := tuple $envAll "certs" "etcdpriv" | include "kubeadm.fs.file_mode" }}
{{- $etcdprivOwner := tuple $envAll "certs" "etcdpriv" | include "kubeadm.fs.file_owner" }}
{{- $kubernetesAdminPkiDirMode := tuple $envAll "/etc/kubernetes/admin/pki" | include "kubeadm.fs.dir_mode" }}
{{- $kubernetesAdminPkiDirOwner := tuple $envAll "/etc/kubernetes/admin/pki" | include "kubeadm.fs.dir_owner" }}
{{- $adminpkipubMode := tuple $envAll "certs" "adminpkipub" | include "kubeadm.fs.file_mode" }}
{{- $adminpkipubOwner := tuple $envAll "certs" "adminpkipub" | include "kubeadm.fs.file_owner" }}
{{- $adminpkiprivMode := tuple $envAll "certs" "adminpkipriv" | include "kubeadm.fs.file_mode" }}
{{- $adminpkiprivOwner := tuple $envAll "certs" "adminpkipriv" | include "kubeadm.fs.file_owner" }}
certs_sync() {
  local pki_dir="/etc/kubernetes/pki"
  local etcd_dir="${pki_dir}/etcd"
  local admin_dir="/etc/kubernetes/admin/pki"

  ensure_dir "${ROOTFS}${pki_dir}" "{{ $kubernetesPkiDirMode }}" "{{ $kubernetesPkiDirOwner }}"
  group_dir_sync "${ROOTFS}" "_pkipub" "${pki_dir}" "${NODE_ROLE}" false "{{ $pkipubMode }}" "{{ $pkipubOwner }}"
  group_dir_sync "${ROOTFS}" "_pkipriv" "${pki_dir}" "${NODE_ROLE}" false "{{ $pkiprivMode }}" "{{ $pkiprivOwner }}"
  if [ "${NODE_ROLE}" == "master" ]; then
    ensure_dir "${ROOTFS}${etcd_dir}" "{{ $kubernetesPkiEtcdDirMode }}" "{{ $kubernetesPkiEtcdDirOwner }}"
    group_dir_sync "${ROOTFS}" "_etcdpub" "${etcd_dir}" "${NODE_ROLE}" false "{{ $etcdpubMode }}" "{{ $etcdpubOwner }}"
    group_dir_sync "${ROOTFS}" "_etcdpriv" "${etcd_dir}" "${NODE_ROLE}" false "{{ $etcdprivMode }}" "{{ $etcdprivOwner }}"

    ensure_dir "${ROOTFS}${admin_dir}" "{{ $kubernetesAdminPkiDirMode }}" "{{ $kubernetesAdminPkiDirOwner }}"
    group_dir_sync "${ROOTFS}" "_adminpkipub" "${admin_dir}" "${NODE_ROLE}" false "{{ $adminpkipubMode }}" "{{ $adminpkipubOwner }}"
    group_dir_sync "${ROOTFS}" "_adminpkipriv" "${admin_dir}" "${NODE_ROLE}" false "{{ $adminpkiprivMode }}" "{{ $adminpkiprivOwner }}"

  fi
  echo "certs are synced"
}

#!define: certs_backup
#!needs: group_dir_backup
# copies the certificates of the node to the backup $1
certs_backup() {
  local pki_dir="/etc/kubernetes/pki"
  local etcd_dir="${pki_dir}/etcd"
  local admin_dir="/etc/kubernetes/admin/pki"

  group_dir_backup "${ROOTFS}" "_pkipub" "${pki_dir}" "${NODE_ROLE}" "$1"
  group_dir_backup "${ROOTFS}" "_pkipriv" "${pki_dir}" "${NODE_ROLE}" "$1"
  if [ "${NODE_ROLE}" == "master" ]; then
    group_dir_backup "${ROOTFS}" "_etcdpub" "${etcd_dir}" "${NODE_ROLE}" "$1"
    group_dir_backup "${ROOTFS}" "_etcdpriv" "${etcd_dir}" "${NODE_ROLE}" "$1"
    group_dir_backup "${ROOTFS}" "_adminpkipub" "${admin_dir}" "${NODE_ROLE}" "$1"
    group_dir_backup "${ROOTFS}" "_adminpkipriv" "${admin_dir}" "${NODE_ROLE}" "$1"
  fi
}

#!define: certs_restore
#!needs: group_dir_restore
# puts the certificates of the backup $1 back
certs_restore() {
  local pki_dir="/etc/kubernetes/pki"
  local etcd_dir="${pki_dir}/etcd"
  local admin_dir="/etc/kubernetes/admin/pki"

  group_dir_restore "${ROOTFS}" "_pkipub" "${pki_dir}" "${NODE_ROLE}" "$1"
  group_dir_restore "${ROOTFS}" "_pkipriv" "${pki_dir}" "${NODE_ROLE}" "$1"
  if [ "${NODE_ROLE}" == "master" ]; then
    group_dir_restore "${ROOTFS}" "_etcdpub" "${etcd_dir}" "${NODE_ROLE}" "$1"
    group_dir_restore "${ROOTFS}" "_etcdpriv" "${etcd_dir}" "${NODE_ROLE}" "$1"
    group_dir_restore "${ROOTFS}" "_adminpkipub" "${admin_dir}" "${NODE_ROLE}" "$1"
    group_dir_restore "${ROOTFS}" "_adminpkipriv" "${admin_dir}" "${NODE_ROLE}" "$1"
  fi
}

#!define: certs_generate_with_kubeadm
#!needs: kubeadm_generated_files, kubeadm_node_config, kubelet_kubeconfig_sync_rc, kubelet_tls_bootstrap

# use kubeadm to generate certs from the new CAs
_kubeadm_init_certs() {
  local file dir super_admin=false
  # kubeadm init generates it on the first control plane node only
  [ -f "${ROOTFS}/etc/kubernetes/super-admin.conf" ] && super_admin=true
  # kubeadm would use the existing files, so the ones it generated from the old
  # CAs and the client certificate of kubelet are removed and generated again
  for file in $(kubeadm_generated_files); do
    rm -f "${ROOTFS}${file}"
  done
  rm -f "${ROOTFS}"/var/lib/kubelet/pki/kubelet-client-*.pem
  # the config only, kubeadm writes the files where kubeadm init does
  dir=$(mktemp -d)
  kubeadm_node_config > "${dir}/config.yaml"
  kubeadm init phase certs all --config "${dir}/config.yaml"
  kubeadm init phase kubeconfig admin --config "${dir}/config.yaml"
  kubeadm init phase kubeconfig controller-manager --config "${dir}/config.yaml"
  kubeadm init phase kubeconfig scheduler --config "${dir}/config.yaml"
  kubeadm init phase kubeconfig kubelet --config "${dir}/config.yaml"
  if [ "${super_admin}" == "true" ]; then
    kubeadm init phase kubeconfig super-admin --config "${dir}/config.yaml"
  fi
  rm -rf "${dir}"
  # kubeadm wrote its own kubelet.conf, need to re-sync with the values again
  kubelet_kubeconfig_sync_rc || true
}

# generates from the new CAs what kubeadm generated from the old ones. A worker
# gets a new client certificate of kubelet by the TLS bootstrap
certs_generate_with_kubeadm() {
  if [ "${NODE_ROLE}" == "master" ]; then
    _kubeadm_init_certs
  else
    kubelet_tls_bootstrap
  fi
}

#!define: CERTS_CA_FILES
# the CA files and the public key of the service accounts, each one as
# <the file of the values in /run/kubeadm>:<the file of the node>
CERTS_CA_FILES=(
  ctrl/_pkipub/ca.crt:/etc/kubernetes/pki/ca.crt
  ctrl/_adminpkipub/cluster-ca.pem:/etc/kubernetes/admin/pki/cluster-ca.pem
  all/_kubeletpkipub/kubelet-client-ca.pem:/etc/kubernetes/pki/kubelet-client-ca.pem
  ctrl/_pkipub/front-proxy-ca.crt:/etc/kubernetes/pki/front-proxy-ca.crt
  ctrl/_etcdpub/ca.crt:/etc/kubernetes/pki/etcd/ca.crt
  ctrl/_etcdpub/ca-peer.crt:/etc/kubernetes/pki/etcd/ca-peer.crt
  ctrl/_pkipub/sa.pub:/etc/kubernetes/pki/sa.pub
)

#!define: _certs_ca_changed

# prints the public key of a certificate or a public key file, or the content
# of any other file
_public_key() {
  openssl x509 -noout -pubkey -in "$1" 2>/dev/null || openssl pkey -pubin -in "$1" 2>/dev/null || cat "$1"
}

# prints the ones of the files $@ (as in CERTS_CA_FILES) of the node whose keys
# differ from the ones of the values. A CA certificate renewed with the same
# key is the same
_certs_ca_changed() {
  local file src dst
  for file in "$@"; do
    src="${ROOTFS}/run/kubeadm/${file%%:*}"
    dst="${ROOTFS}${file#*:}"
    # a copy of ca.crt
    [ "${dst##*/}" != cluster-ca.pem ] || continue
    [ -f "${src}" ] && [ -f "${dst}" ] || continue
    [ "$(_public_key "${src}")" = "$(_public_key "${dst}")" ] || echo "${file#*:}"
  done
}

#!define: certs_ca_guard
#!needs: CERTS_CA_FILES, _certs_ca_changed
# fails if the values deliver other CA or service account keys than the ones
# of the node. A CA certificate renewed with the same key passes
certs_ca_guard() {
  local changed
  changed=$(_certs_ca_changed "${CERTS_CA_FILES[@]}")
  if [ -n "${changed}" ]; then
    echo "certs_ca_guard: the values deliver other keys than the ones of the node: $(echo ${changed})" >&2
    echo "certs_ca_guard: the CAs are changed by the rotation (manifests.job_cert_rotation) or the rebootstrap, or revert certs in the values" >&2
    return 1
  fi
  echo "certs_ca_guard: the keys of the node match the values"
}

#!define: _certs_served_rc
# 0 if the server $1 (host:port) serves the certificate file $2
_certs_served_rc() {
  local served file
  # the server may refuse the handshake without a client certificate, but its
  # certificate is printed anyway
  served=$(openssl s_client -connect "$1" < /dev/null 2> /dev/null | openssl x509 -noout -fingerprint -sha256) || true
  file=$(openssl x509 -noout -fingerprint -sha256 -in "${ROOTFS}$2")
  [ -n "${served}" ] && [ "${served}" = "${file}" ]
}

#!define: certs_served_check
#!needs: _certs_served_rc, check_attempts, check_result, static_pod_flag
# checks that the apiserver and etcd of the node serve the certificates of
# their files, which means they reloaded them after the sync. The endpoints and
# the files come from the static pod manifests
certs_served_check() {
  local apiserver=/etc/kubernetes/manifests/kube-apiserver.yaml
  local etcd=/etc/kubernetes/manifests/etcd.yaml
  local etcd_url endpoint file
  # the first client url of etcd, kubeadm puts 127.0.0.1 first
  etcd_url=$(static_pod_flag "${etcd}" listen-client-urls)
  etcd_url="${etcd_url%%,*}"
  while read -r endpoint file; do
    # the node doesn't run the component or it has no certificate file
    [ -n "${file}" ] || continue
    if check_attempts _certs_served_rc "${endpoint}" "${file}"; then
      check_result OK certs "${endpoint} serves ${file}"
    else
      check_result FAIL certs "${endpoint} doesn't serve ${file}"
    fi
  done << EOF_CERTS_CHECK
127.0.0.1:$(static_pod_flag "${apiserver}" secure-port) $(static_pod_flag "${apiserver}" tls-cert-file)
${etcd_url#*://} $(static_pod_flag "${etcd}" cert-file)
EOF_CERTS_CHECK
  return 0
}

#!define: _certs_kubelet_endpoint
# prints the endpoint of kubelet and its certificate file if it has one, from
# the kubelet configuration
_certs_kubelet_endpoint() {
  local config="${ROOTFS}/var/lib/kubelet/config.yaml" port crt
  # 10250 is the default port of kubelet
  port=$(sed -n 's/^port: *//p' "${config}")
  crt=$(sed -n 's/^tlsCertFile: *//p' "${config}" | tr -d '"')
  [ -z "${crt}" ] || echo "127.0.0.1:${port:-10250} ${crt}"
}

#!define: certs_kubelet_served_check
#!needs: _certs_kubelet_endpoint, _certs_served_rc, check_attempts, check_result
# checks that kubelet serves the certificate of its file
certs_kubelet_served_check() {
  local endpoint file
  read -r endpoint file <<< "$(_certs_kubelet_endpoint)"
  [ -n "${file}" ] || return 0
  if check_attempts _certs_served_rc "${endpoint}" "${file}"; then
    check_result OK certs "${endpoint} serves ${file}"
  else
    check_result FAIL certs "${endpoint} doesn't serve ${file}"
  fi
}

#!define: certs_kubelet_served_warn
#!needs: _certs_kubelet_endpoint, _certs_served_rc, check_result
# warns if kubelet doesn't serve the certificate of its file, for the
# reconcile that doesn't restart kubelet
certs_kubelet_served_warn() {
  local endpoint file
  read -r endpoint file <<< "$(_certs_kubelet_endpoint)"
  [ -n "${file}" ] || return 0
  if _certs_served_rc "${endpoint}" "${file}"; then
    check_result OK certs "${endpoint} serves ${file}"
  else
    check_result WARN certs "${endpoint} doesn't serve ${file}, restart kubelet: anchor.reconcile.kubelet_restart is false"
  fi
}

#!define: certs_expiry_check
#!needs: check_result

# warns if the certificate on stdin expires in less than $2 days, $1 names it
_certs_expiry_warn() {
  local end end_s left
  # not a certificate, e.g. a key
  end=$(openssl x509 -noout -enddate 2> /dev/null) || return 0
  end="${end#notAfter=}"
  # GNU date on the nodes, BSD date where the mocks run
  end_s=$(date -u -d "${end}" +%s 2> /dev/null || date -u -j -f '%b %e %T %Y %Z' "${end}" +%s) || return 0
  left=$(( (end_s - $(date +%s)) / 86400 ))
  if [ "${left}" -lt "$2" ]; then
    check_result WARN cert-expiry "file=$1 not_after=$(date -u -r "${end_s}" +%FT%TZ 2> /dev/null || date -u -d "@${end_s}" +%FT%TZ) days_left=${left}"
  fi
}

# warns about the certificates of the node that expire in less than
# checks.certs_expiry_days days: the files of /etc/kubernetes/pki, the client
# certificate of kubelet and the client certificates of /etc/kubernetes/*.conf.
# A warning doesn't fail the checks
certs_expiry_check() {
  local days={{ $envAll.Values.checks.certs_expiry_days | int }} file pem
  if [ "${days}" -le 0 ]; then
    check_result SKIP cert-expiry "checks.certs_expiry_days is 0"
    return 0
  fi
  # kubelet-client-current.pem is the current one of the rotated client
  # certificates. The serving certificate next to it is left out: kubelet
  # signs it itself, never renews it, and the apiserver doesn't check it
  for file in $(find "${ROOTFS}/etc/kubernetes/pki" -name '*.crt' 2> /dev/null | sort) \
    "${ROOTFS}/var/lib/kubelet/pki/kubelet-client-current.pem"; do
    [ -f "${file}" ] || continue
    _certs_expiry_warn "${file#"${ROOTFS}"}" "${days}" < "${file}"
  done
  for file in "${ROOTFS}"/etc/kubernetes/*.conf; do
    [ -f "${file}" ] || continue
    pem=$(sed -n 's/^ *client-certificate-data: *//p' "${file}" | base64 -d 2> /dev/null) || continue
    _certs_expiry_warn "${file#"${ROOTFS}"}" "${days}" <<< "${pem}"
  done
  return 0
}

#!define: _certs_renewable
#!needs: _kubeadm_certs
# prints the certificates of the node kubeadm certs renew renews, by its names
# and their files. A kubeconfig only if its certificate is embedded: the ones
# of the values point to their files, kubeadm refuses them
_certs_renewable() {
  local name file
  while read -r name file; do
    [ -f "${ROOTFS}${file}" ] || continue
    case "${name}" in
      *.conf) grep -q '^ *client-certificate-data:' "${ROOTFS}${file}" || continue ;;
    esac
    echo "${name} ${file}"
  done < <(_kubeadm_certs)
}

#!define: certs_renewal_due_rc
#!needs: _certs_renewable
# 0 if one of the certificates kubeadm renews on the node expires in less than
# certs.renewal_cronjob.days days
certs_renewal_due_rc() {
  local seconds=$(({{ $envAll.Values.certs.renewal_cronjob.days | int }} * 86400)) name file pem
  while read -r name file; do
    case "${name}" in
      *.conf) pem=$(sed -n 's/^ *client-certificate-data: *//p' "${ROOTFS}${file}" | base64 -d 2> /dev/null) || continue ;;
      *) pem=$(cat "${ROOTFS}${file}") ;;
    esac
    openssl x509 -noout -checkend "${seconds}" <<< "${pem}" > /dev/null || return 0
  done < <(_certs_renewable)
  return 1
}

#!define: certs_renew
#!needs: kubeadm_node_config, _certs_renewable
# renews the certificates kubeadm generated on a control plane node by the CAs
# of the node, with new keys. kubelet renews its client certificate itself.
# The failures are returned: it runs in a condition, where errexit doesn't work
certs_renew() {
  local dir name file rc=0
  dir=$(mktemp -d)
  kubeadm_node_config > "${dir}/config.yaml" || rc=1
  while [ "${rc}" -eq 0 ] && read -r name file; do
    kubeadm certs renew "${name}" --config "${dir}/config.yaml" || rc=1
  done < <(_certs_renewable)
  rm -rf "${dir}"
  return "${rc}"
}

#!define: certs_refresh_sa_in_selected_pods
{{- $fullname := include "kubeadm.fullname" $envAll }}

# waits until kube-root-ca.crt of all the namespaces has the new CA. The
# controller-manager publishes it, the pods started before that keep the old one
_wait_root_ca() {
  local kubectl=(kubectl --kubeconfig "${ROOTFS}/etc/kubernetes/admin.conf")
  local ca namespaces ns stale="" i
  ca=$(cat "${ROOTFS}/etc/kubernetes/pki/ca.crt") || return 1
  for i in $(seq 60); do
    if namespaces=$("${kubectl[@]}" get namespaces -o name) && [ -n "${namespaces}" ]; then
      stale=""
      for ns in ${namespaces}; do
        ns="${ns#namespace/}"
        [ "$("${kubectl[@]}" -n "${ns}" get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}')" = "${ca}" ] ||
          stale="${stale} ${ns}"
      done
      [ -n "${stale}" ] || return 0
    fi
    sleep 2
  done
  echo "kube-root-ca.crt without the new CA:${stale:- (no namespaces)}" >&2
  return 1
}

# deletes the pods of the selector $1, retrying because the API of the
# restarted control plane may be unavailable for a while
_delete_pods() {
  local kubectl=(kubectl --kubeconfig "${ROOTFS}/etc/kubernetes/admin.conf")
  local delay
  for delay in 0 1 2 4 8; do
    sleep "${delay}"
    "${kubectl[@]}" delete pods --all-namespaces -l "$1" --grace-period=0 --force && return 0
  done
  return 1
}

# restarts the Deployments, DaemonSets and StatefulSets of the pods of the
# selector $1 one after another and waits for each rollout, deletes the pods
# without an owner one by one. The anchors of the chart are left alone: their
# kubectl reads the CA of the pod on each call, and they aren't ready while
# the rotation locks them
_restart_pods_rolling() {
  local kubectl=(kubectl --kubeconfig "${ROOTFS}/etc/kubernetes/admin.conf")
  local ns kind name pod owner owners=""
  while IFS='|' read -r ns kind name pod; do
    case "${kind}" in
      "")
        "${kubectl[@]}" -n "${ns}" delete pod "${pod}" --wait
        continue
        ;;
      ReplicaSet)
        owner=$("${kubectl[@]}" -n "${ns}" get replicaset "${name}" \
          -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}')
        ;;
      *)
        owner="${kind}/${name}"
        ;;
    esac
    case "${owner}" in
      DaemonSet/{{ $fullname }}-masters-anchor | DaemonSet/{{ $fullname }}-workers-anchor) ;;
      Deployment/* | DaemonSet/* | StatefulSet/*)
        case " ${owners} " in
          *" ${ns}/${owner} "*) ;;
          *) owners="${owners} ${ns}/${owner}" ;;
        esac
        ;;
    esac
  done < <("${kubectl[@]}" get pods --all-namespaces -l "$1" \
    -o jsonpath='{range .items[*]}{.metadata.namespace}|{.metadata.ownerReferences[0].kind}|{.metadata.ownerReferences[0].name}|{.metadata.name}{"\n"}{end}')
  for owner in ${owners}; do
    "${kubectl[@]}" -n "${owner%%/*}" rollout restart "${owner#*/}"
    "${kubectl[@]}" -n "${owner%%/*}" rollout status "${owner#*/}" --timeout={{ mul 2 ($envAll.Values.checks.attempts | int) }}s
  done
}

# restarts the pods of certs.sa_refresh_selectors in this order, because
# they keep the CA and the service account tokens they started with: all at
# once after the abrupt rotation, one after another with $1 rolling during the
# rotation without downtime
certs_refresh_sa_in_selected_pods() {
  local restart=_delete_pods
  [ "${1:-}" != rolling ] || restart=_restart_pods_rolling
  _wait_root_ca || return 1
{{- range $selector := $envAll.Values.certs.sa_refresh_selectors }}
  "${restart}" {{ $selector | quote }}
{{- end }}
  return 0
}
