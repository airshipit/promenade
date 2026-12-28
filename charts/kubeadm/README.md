# Kubeadm Day0 Chart

> *Take the Helm at Day 0*

This is not just a standard Helm chart — it is a **0-fat Day 0 chart**, designed to operate before Kubernetes even exists. It is a declarative tool that wraps, extends, and overrides [kubeadm](https://kubernetes.io/docs/reference/setup-tools/kubeadm/) phases for cluster bootstrapping and upgrading.

## How It Works

The bootstrap uses `helm template`, which generates a bash wrapper for `kubeadm init/join`: there is no cluster yet. The upgrades use the live cluster instead: the chart installed into it runs the actions the nodes need, `kubeadm upgrade` among them.

## Key Capabilities

* **bootstrap** a cluster, by hand or by a provisioner (e.g. cloud-init);
* **reconfigure** the nodes to align with `values.yaml` (including the CAs: enable `manifests.job_cert_rotation` to orchestrate the change of the CAs without cluster downtime);\
  ***Note**: the job runs longer than the timeout of an upgrade: with Flux, set `disableWaitForJobs: true` in the HelmRelease.*
* **upgrade** the versions of Kubernetes, the container runtime and the tools;
* **check** the nodes and the whole cluster, warn about certificates that expire soon;
* **renew** the certificates kubeadm generates before they expire, without downtime (`certs.renewal_cronjob`);
* **rotate** the CAs abruptly via an external orchestrator (e.g. over ssh), whether the API is alive or not, and roll them back;
* **restore** a lost control plane from an etcd snapshot;
* provide the **VIP** of the control plane endpoint, haproxy or kube-vip;
* Optional: be **managed from a parent cluster** (No-Pivot) - the release there builds the kubeconfig of the cluster with an admin certificate issued with its CA, and applies the anchors to the cluster with it, so the cluster needs no release of its own (`manifests.deployment_child_lifecycle_manager`). It can build the bootstrap scripts of many nodes too, as Secrets for cloud-init (`phase_runner.built_by: manager`).

See the [reference orchestrations](overrides/reference/README.md).

## Documentation

* [Use cases](USECASES.md): the steps for every capability above;
* [Design and configuration](DESIGN.md): how the chart is made and how to change what it does, from a value to a whole file.

## Usage

### Requirements

The nodes run bash and systemd and have the tools the scripts call: `curl`, `tar`, `gzip`, `base64`, `sha256sum`, `sed`, `awk`, `openssl`, etc. (the standard tools of any base distribution image: coreutils, findutils, procps, iproute2).

All other artefacts and their sources are configured by the chart ([multiarch](MULTIARCH.md), e.g. amd64, arm64, and air-gapped installs from local mirrors are supported):

- kubeadm, kubelet and kubectl;
- crictl;
- the container runtime (containerd or CRI-O);

etc.

### Quick Start

***Note**: this is one of the [reference examples](overrides/reference/README.md). **It assumes the nodes are already deployed and runs on the first control plane node, which reaches all the nodes, itself included, over ssh**.*

The cluster of `overrides/reference/orchestration-ssh-ca.yaml`, the one the gates deploy: CRI-O, haproxy, the CAs only in the values. Its header lists what the host and the nodes need.

1. Make a working directory and get the chart into it, with the override of this example (the chart ships the reference overrides as examples):

   ```bash
   mkdir cluster && cd cluster
   # the latest version of the chart
   helm pull kubeadm --repo https://tarballs.opendev.org/airship/promenade
   mv kubeadm-*.tgz kubeadm.tgz
   tar -xzf kubeadm.tgz --strip-components=3 kubeadm/overrides/reference/orchestration-ssh-ca.yaml
   ```

2. Describe the nodes in `nodes.yaml`:

   ```yaml
   nodes:
     # the first control plane node, the one running these steps
     - name: cp-1
       ip: 10.0.0.11
       role: control-plane
     # the rest are optional, a single node is a cluster too, but the chart
     # bootstraps the whole cluster at once
     - name: cp-2
       ip: 10.0.0.12
       role: control-plane
     - name: cp-3
       ip: 10.0.0.13
       role: control-plane
     - name: worker-1
       ip: 10.0.0.21
       role: worker
     - name: worker-2
       ip: 10.0.0.22
       role: worker
   ```

3. Deploy the Kubernetes cluster:

   ```bash
   # the chart and its values
   ARGS="kubeadm ./kubeadm.tgz -f nodes.yaml -f ./orchestration-ssh-ca.yaml"
   # render the bootstrap tool
   helm template ${ARGS} --set manifests.secret_tools=true --set entrypoint.default=null \
     | sed -n 's/^ *ssh-bootstrap.sh: *\(.*\)/\1/p' | base64 -d > ssh-bootstrap.sh
   # bootstrap all the nodes, the CAs land in values-pki.yaml
   CHART_ARGS="${ARGS}" bash ssh-bootstrap.sh
   ```

4. Take the admin kubeconfig:

   ```bash
   mkdir -p ~/.kube
   (umask 077; sudo kubectl --kubeconfig /etc/kubernetes/admin.conf config view --raw --flatten > ~/.kube/config)
   ```

5. Deploy a CNI of `network.pod_cidr`, e.g. Calico:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/projectcalico/calico/v3.32.1/manifests/calico.yaml \
     | kubectl apply -f -
   ```

6. Install the chart, it keeps the nodes in sync with the values from now on (NOTE: it doesn't need the CNI and can go before step 5, checked by the gates):

   ```bash
   helm upgrade --install ${ARGS} -f values-pki.yaml --namespace kube-system
   ```

7. Check the cluster:

   ```bash
   helm test kubeadm --namespace kube-system --logs --timeout 30m
   ```

8. To reconfigure or upgrade the cluster, put the changes into `values.yaml`, e.g. a new Kubernetes version:

   ```yaml
   cluster_config:
     kubernetesVersion: vX.Y.Z
   ```

   then apply them on top of the values of the release: `helm upgrade kubeadm ./kubeadm.tgz --namespace kube-system --reuse-values -f values.yaml`.
