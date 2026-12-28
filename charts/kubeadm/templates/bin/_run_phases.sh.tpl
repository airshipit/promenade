{{/*
  the template of the script of the phase-runner Secrets: it runs the phases of
  phase_runner.profile on the node. @NODE_NAME@ is replaced with the name of the
  node (empty without per-node files), @ARCHIVE@ with the base64 of the archive
  with its files
*/}}
{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}
{{- $profile := $envAll.Values.phase_runner.profile -}}
{{- if not (hasKey $envAll.Values.phase_runner.profiles $profile) -}}
{{- fail (printf "phase_runner.profile %s isn't one of phase_runner.profiles" $profile) -}}
{{- end -}}
#!/bin/bash
# Copyright 2025 AT&T Intellectual Property.  All other rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#    http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

# rootfs path (used to run mock tests. must be "" in real life)
ROOTFS="${ROOTFS:-}"

# for heredoc and subst_node_env, compatible with reconcile, where all this is set on daemonsets
export NODE_ROLE="${NODE_ROLE:-master}"
export NODE_NAME="${NODE_NAME:-$(hostname -s)}"
export NODE_IP="${NODE_IP:-$(hostname -I 2>/dev/null | awk '{print $1}')}"

echo Called with $# args: $@

# not empty if the script was generated for one node, i.e. there are per-node
# files
expected_node_name="@NODE_NAME@"
if [ -n "${expected_node_name}" ]; then
  [ "${NODE_NAME}" != "${expected_node_name}" ] && echo "WARNING: Config for ${expected_node_name} is getting applied to ${NODE_NAME}"
fi
# unpacks the files of the chart to /run/kubeadm, where the reconcile has them
# too
ensure_fs() {
  local teepath=/dev/null # for debug
  [ -n "${ROOTFS}" ] && teepath="${ROOTFS}/tmp/fs.{{ $envAll.Values.phase_runner.compress_fs }}"
  mkdir -p -m 0700 "${ROOTFS}/run/kubeadm"
{{ if eq $envAll.Values.phase_runner.compress_fs "tar" -}}
  base64 -d << 'EOF_ARCHIVE_DATA' | tee "${teepath}" | tar -x -C "${ROOTFS}/run/kubeadm"
{{ else if eq $envAll.Values.phase_runner.compress_fs "tgz" -}}
  base64 -d << 'EOF_ARCHIVE_DATA' | tee "${teepath}" | tar -xz -C "${ROOTFS}/run/kubeadm"
{{ else -}}{{- fail (printf "Unsupported format %s" $envAll.Values.phase_runner.compress_fs ) -}}{{ end -}}
@ARCHIVE@
EOF_ARCHIVE_DATA
}
cleanup_fs() {
{{- range $archive := list "all" "ctrl" "all-pernode" "ctrl-pernode" }}
{{- if include "kubeadm.fs.hasFiles" (tuple (get $mainDict "fs") $archive) }}
  rm -rf "${ROOTFS}/run/kubeadm/{{ $archive }}" || true
{{- end }}
{{- end }}
  echo "cleanup_fs is done"
}

{{/* links the runner and the functions of the phases of the profile, the
     "+<phase>" ones too */}}
{{- $phases := index $envAll.Values.phase_runner.profiles $profile -}}
{{- $needs := list "run_phases" -}}
{{- range $phase := $phases -}}
  {{- $needs = append $needs (trimPrefix "+" $phase) -}}
{{- end }}
{{ include "linker" (dict "symbols" (get $mainDict "symbols") "needs" $needs) }}
PHASES=(
{{- range $phase := $phases }}
  {{ $phase | squote }}
{{- end }}
)
# end of common functions

ensure_fs
run_phases "$@"
cleanup_fs
