# Multiarch

The scripts take the architecture of every node from `uname -m` (`binary_arch`): x86_64 is amd64, aarch64 is arm64, ppc64le and s390x as is, any other one fails. The binaries are downloaded for it, the images are multiarch. A cluster can mix the architectures.

The artifacts below were checked to exist for these architectures (2026-11-29, the versions of the chart then).

> **Warning:** the versions and the sources change with the values, and the gates test nothing but amd64 as their resources are limited. Check the artifacts of your own combination of versions, sources and architectures before you rely on it.

## Helm

Not installed by the chart, it's needed to use the chart.

| Binary | Version | Source | amd64 | arm64 | ppc64le | s390x |
|---|---|---|---|---|---|---|
| helm | v4.1.1 | get.helm.sh | ✓ | ✓ | ✓ | ✓ |

## Binaries

| Binary | Version | Source | amd64 | arm64 | ppc64le | s390x |
|---|---|---|---|---|---|---|
| kubeadm, kubelet, kubectl | v1.37.0 | `binaries.kubernetes.url` (dl.k8s.io) | ✓ | ✓ | ✓ | ✓ |
| crictl | v1.37.0 | `binaries.crictl.url` (cri-tools) | ✓ | ✓ | ✓ | ✓ |
| etcdctl, etcdutl | v3.6.8 | `binaries.etcd.url` (etcd) | ✓ | ✓ | ✓ | ✓ |
| kubernetes-node archive | v1.37.0 | `orchestration-ssh-ca.yaml` (dl.k8s.io) | ✓ | ✓ | ✓ | ✓ |
| CRI-O bundle | v1.36.7 | `orchestration-ssh-ca.yaml` (cri-o artifacts) | ✓ | ✓ | ✓ | ✓ |
| containerd (static) | v2.4.2 | `orchestration-ssh-full.yaml` (containerd) | ✓ | ✓ | ✓ | ✓ |
| runc | v1.5.2 | `orchestration-ssh-full.yaml` (runc) | ✓ | ✓ | ✓ | ✓ |

## Images

| Image | Tag | Used by | amd64 | arm64 | ppc64le | s390x |
|---|---|---|---|---|---|---|
| `docker.io/library/busybox` | 1.37 | the anchors | ✓ | ✓ | ✓ | ✓ |
| `registry.k8s.io/pause` | 3.10 | the anchors | ✓ | ✓ | ✓ | ✓ |
| `docker.io/library/haproxy` | 3.4.7 | the haproxy VIP | ✓ | ✓ | ✓ | ✓ |
| `ghcr.io/kube-vip/kube-vip` | v1.3.2 | the kube-vip VIP | ✓ | ✓ | ✓ | ✓ |
| `registry.k8s.io/kube-apiserver`, `kube-controller-manager`, `kube-scheduler`, `kube-proxy` | v1.37.0 | kubeadm | ✓ | ✓ | ✓ | ✓ |
| `registry.k8s.io/etcd` | 3.7.0-0 | kubeadm | ✓ | ✓ | ✓ | ✓ |
| `registry.k8s.io/coredns/coredns` | v1.14.6 | kubeadm | ✓ | ✓ | ✓ | ✓ |

The CNI isn't part of the chart.
