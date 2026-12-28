{{/* the container of the anchor pods and of the rotation jobs without its
     command: privileged, with the host root and the files of the chart for
     the role (master or worker; the workers don't get the ctrl archives).
     The argument is (tuple $envAll $mainDict $role [<more env>]) */}}
{{- define "kubeadm.wrapper_pod.container" -}}
{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}
{{- $role := index . 2 -}}
{{- $env := list -}}
{{- if gt (len .) 3 -}}
{{- $env = index . 3 -}}
{{- end -}}
{{- $archives := list "all" "all-pernode" -}}
{{- if eq $role "master" -}}
{{- $archives = list "all" "ctrl" "all-pernode" "ctrl-pernode" -}}
{{- end -}}
image: {{ $envAll.Values.images.tags.anchor }}
imagePullPolicy: {{ $envAll.Values.images.pull_policy }}
securityContext:
  privileged: true
env:
- name: NODE_IP
  valueFrom:
    fieldRef:
      fieldPath: status.hostIP
- name: NODE_NAME
  valueFrom:
    fieldRef:
      fieldPath: spec.nodeName
- name: NODE_ROLE
  value: {{ $role | quote }}
- name: POD_NAME
  valueFrom:
    fieldRef:
      fieldPath: metadata.name
{{- with $env }}
{{ toYaml . }}
{{- end }}
volumeMounts:
  - name: host
    mountPath: /host
    mountPropagation: HostToContainer

  - name: bin
    mountPath: /tmp/bin

{{- range $archive := $archives }}
{{- if include "kubeadm.fs.hasFiles" (tuple (get $mainDict "fs") $archive) }}
  - name: fs-{{ $archive }}
    mountPath: /tmp/fs/{{ $archive }}.tar
{{- if hasSuffix "-pernode" $archive }}
    subPathExpr: $(NODE_NAME).tar
{{- else }}
    subPath: {{ $archive }}.tar
{{- end }}
{{- end }}
{{- end }}

  - name: pod-tmp
    mountPath: /tmp
{{- end -}}

{{/* the volumes of kubeadm.wrapper_pod.container, the same argument */}}
{{- define "kubeadm.wrapper_pod.volumes" -}}
{{- $envAll := index . 0 -}}
{{- $mainDict := index . 1 -}}
{{- $role := index . 2 -}}
{{- $archives := list "all" "all-pernode" -}}
{{- if eq $role "master" -}}
{{- $archives = list "all" "ctrl" "all-pernode" "ctrl-pernode" -}}
{{- end -}}
- name: host
  hostPath:
    path: /
- name: bin
  configMap:
    name: {{ include "kubeadm.fullname" $envAll }}-bin
    defaultMode: 0555
{{- range $archive := $archives }}
{{- if include "kubeadm.fs.hasFiles" (tuple (get $mainDict "fs") $archive) }}
- name: fs-{{ $archive }}
  secret:
    secretName: {{ include "kubeadm.fullname" $envAll }}-fs-{{ $archive }}
    defaultMode: 0600
{{- end }}
{{- end }}

- name: pod-tmp
  emptyDir: {}
{{- end -}}
