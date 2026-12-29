{{- $envAll := . -}}
{{- $mainDict := dict -}}
{{/* the modules fill mainDict, the templates below render it */}}

{{/* the archives with the files of the chart: all and ctrl map
     "<group>/<file>" to a file, the *-pernode ones map a node to such a map */}}
{{- $_ := set $mainDict "fs" (dict "all" (dict) "ctrl" (dict) "all-pernode" (dict) "ctrl-pernode" (dict)) -}}

{{/* the functions and the globals of the scripts, see the linker */}}
{{- $_ := set $mainDict "symbols" (dict) -}}

{{/* we're making an alternative implementation for the phases: e.g.
https://kubernetes.io/docs/reference/setup-tools/kubeadm/kubeadm-init/  */}}

{{- $_ := tuple $envAll "templates/phases/_modules.tpl" (tuple $envAll $mainDict) | include "kubeadm.bundle.template" -}}

{{/* the nodes with their own files get their own phase-runner scripts */}}
{{- $perNode := dict -}}
{{- range $archive := list "all-pernode" "ctrl-pernode" -}}
  {{- range $nodeName,$nodeFs := get (get $mainDict "fs") $archive -}}
    {{- if $nodeFs -}}{{- $_ := set $perNode $nodeName true -}}{{- end -}}
  {{- end -}}
{{- end -}}
{{- if $perNode -}}
  {{- $_ := set $mainDict "perNode" $perNode -}}
{{- end -}}

{{/* choose who builds the scripts: nobody, Helm or the child lifecycle manager.
     Helm always builds the script of one node (phase_runner.nodename) */}}
{{- $nodenameFilter := $envAll.Values.phase_runner.nodename | default "" -}}
{{- $builtBy := $envAll.Values.phase_runner.built_by -}}
{{- if not (has $builtBy (list "none" "helm" "manager")) -}}
  {{- fail (printf "phase_runner.built_by %s isn't none, helm or manager" $builtBy) -}}
{{- end -}}
{{- if ne $nodenameFilter "" -}}
  {{- $builtBy = "helm" -}}
{{- end -}}

{{/* build the list of the phase-runner Secrets: one per node with per-node
     files, one for all the nodes without them */}}
{{- $phaseRunnerSecrets := dict -}}
{{- if and $envAll.Values.manifests.secret_phase_runner (ne $builtBy "none") -}}
  {{- $name := printf "%s-phase-runner" (include "kubeadm.fullname" $envAll) -}}
  {{- if not $perNode -}}
    {{- $_ := set $phaseRunnerSecrets $name "" -}}
  {{- else if eq $nodenameFilter "" -}}
    {{- range $nodeName,$_ := $perNode -}}
      {{- $_ := set $phaseRunnerSecrets (printf "%s-%s" $name $nodeName) $nodeName -}}
    {{- end -}}
  {{- else if hasKey $perNode $nodenameFilter -}}
    {{- $_ := set $phaseRunnerSecrets $name $nodenameFilter -}}
  {{- end -}}
{{- end -}}
{{- $_ := set $mainDict "phaseRunnerSecrets" $phaseRunnerSecrets -}}

{{- $managerBuildsScripts := and (gt (len $phaseRunnerSecrets) 0) (eq $builtBy "manager") -}}
{{- if and $managerBuildsScripts (not $envAll.Values.manifests.deployment_child_lifecycle_manager) -}}
  {{- fail "phase_runner.built_by manager needs manifests.deployment_child_lifecycle_manager" -}}
{{- end -}}
{{- $_ := set $mainDict "managerBuildsScripts" $managerBuildsScripts -}}

{{/* now generate everything with all this data */}}
{{ tuple $envAll "templates/_secret-phase-runner.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.template" }}
{{- if eq $nodenameFilter "" }}
  {{/* the anchors are in the release, or the child lifecycle manager applies
       them to the child */}}
  {{- $manager := $envAll.Values.manifests.deployment_child_lifecycle_manager }}
  {{- $managerSendsAnchors2Child := and $manager $envAll.Values.manifests.secret_child_manifests }}
  {{/* the archives with the files, for the anchors and for the manager */}}
  {{- $_ := set $mainDict "managerHasFs" (or $managerSendsAnchors2Child $managerBuildsScripts) }}
  {{ tuple $envAll "templates/_secret-daemonset-fs.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.template" }}

  {{/* for a parent cluster */}}
  {{ tuple $envAll "templates/_rbac-child-lifecycle-manager.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.template" }}
  {{/* source for a parent cluster: the CA as a tls Secret */}}
  {{ tuple $envAll "templates/_secret-ca-tls.yaml" | include "kubeadm.bundle.template" }}
  {{/* output for a parent cluster: the kubeconfig of the cluster with an admin client certificate issued with the CA */}}
  {{ tuple $envAll "templates/_secret-kubeconfig.yaml" | include "kubeadm.bundle.template" }}

  {{/* kubeadm.bundle.patched_template needs the --- before it, see
       _cluster-manifests.tpl. The other templates have their own */}}
  {{- if $manager }}
    {{ tuple $envAll "templates/_configmap-child-lifecycle-manager.yaml" | include "kubeadm.bundle.template" }}
---
{{ tuple $envAll "templates/_deployment-child-lifecycle-manager.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.patched_template" }}
  {{- end }}

  {{/* the anchors and their jobs: in the Secret for the child or in the release */}}
  {{- if $managerSendsAnchors2Child }}
    {{ tuple $envAll "templates/_secret-child-manifests.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.template" }}
  {{- else }}
    {{ tuple $envAll "templates/phases/_cluster-manifests.tpl" (tuple $envAll $mainDict) | include "kubeadm.bundle.template" }}

    {{- if $envAll.Values.manifests.job_cert_rotation }}
---
{{ tuple $envAll "templates/_job-cert-rotation-orchestrator.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.patched_template" }}
    {{ end -}}

    {{- if $envAll.Values.manifests.helm_test }}
---
{{ tuple $envAll "templates/_pod-test.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.patched_template" }}
    {{ end -}}
  {{- end }}
{{- end -}}
