# Reference Orchestrations

Clusters deployed over ssh from the first control plane node, tested by the gates. The header of each file describes it in full.

| Override | PKI in the values | Workers | Runtime | `labels` of `nodes` | Gates |
|---|---|---|---|---|---|
| `orchestration-ssh-ca.yaml` | the CAs only, kubeadm generates the rest | `kubeadm join` | CRI-O | not used | haproxy-ca, kubevip-ca (Calico) |
| `orchestration-ssh-full.yaml` | everything, kubeadm generates nothing | without kubeadm | containerd | required | haproxy-full (Cilium) |
