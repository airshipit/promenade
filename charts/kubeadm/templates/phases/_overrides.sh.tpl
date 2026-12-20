# Empty in the chart. A deployment redefines this file in
# bundle.tpl."templates/phases/_overrides.sh.tpl" to replace single functions
# or variables of the modules: it is the last module, so its #!define: of a
# symbol wins over the ones before. A nested "_" function goes only together
# with its owner. E.g.
#   #!define: kubelet_restart_by_job
#   kubelet_restart_by_job() { echo "the kubelet restarts with the reboot"; }
