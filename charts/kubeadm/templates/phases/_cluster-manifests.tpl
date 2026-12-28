{{/* what the cluster of the release runs for its nodes. The release has it, or
     the child lifecycle manager applies it (_secret-child-manifests.yaml). The
     archives with the files are apart: _main.tpl */}}
{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}

{{ tuple $envAll "templates/_rbac-anchor.yaml" | include "kubeadm.bundle.template" }}
{{ tuple $envAll "templates/_etcd-service.yaml" | include "kubeadm.bundle.template" }}
{{ tuple $envAll "templates/_configmap-bin.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.template" }}

{{/* these support patching: bundle.tpl."<template>.patch" (strategic merge patch).
     The --- stays here because kubeadm.bundle.patched_template renders them
     again with fromYaml and toYaml, which drops the --- of the file */}}
{{- if $envAll.Values.manifests.daemonset_masters }}
---
{{ tuple $envAll "templates/_daemonset-masters.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.patched_template" }}
{{ end -}}

{{- if $envAll.Values.manifests.daemonset_workers }}
---
{{ tuple $envAll "templates/_daemonset-workers.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.patched_template" }}
{{ end -}}

{{- if and $envAll.Values.manifests.cronjob_cert_renewal (not (($envAll.Values.certs).apiserver_kubelet_client).crt) }}
---
{{ tuple $envAll "templates/_cronjob-cert-renewal.yaml" (tuple $envAll $mainDict) | include "kubeadm.bundle.patched_template" }}
{{ end -}}
