{{/* populates the dict with the strategic merge patch schema of
     kubeadm.bundle.patched_template. It can be overridden with
     bundle.tpl."templates/lib/bundle/_smp_schema.tpl", e.g. to add a kind:
       {{- include "strategic_merge_patch_schema" . -}}
       {{- $_ := set . "example.com/v1/Foo" (dict "spec.items" (dict "strategy" "merge" "key" "name")) -}} */}}
{{- include "strategic_merge_patch_schema" . -}}
