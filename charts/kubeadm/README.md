# Kubeadm Day0 Chart

> *Take the Helm at Day 0*

This is not just a standard Helm chart — it is a **0-fat Day 0 chart**, designed to operate before Kubernetes even exists. It is a declarative tool that wraps, extends, and overrides [kubeadm](https://kubernetes.io/docs/reference/setup-tools/kubeadm/) phases for cluster bootstrapping and upgrading.

## How It Works

The bootstrap uses `helm template`, which generates a bash wrapper for `kubeadm init/join`: there is no cluster yet. The upgrades use the live cluster instead: the chart installed into it runs the actions the nodes need, `kubeadm upgrade` among them.

## Key Capabilities

* **bootstrap** a cluster, by hand or by a provisioner (e.g. cloud-init);
* **reconfigure** the nodes from `values.yaml`;
* **upgrade** the versions of Kubernetes, the container runtime and the tools;
* **rotate** the CAs (abruptly), the API alive or not, and roll them back;
* **restore** a lost control plane from an etcd snapshot;
* provide the **VIP** of the control plane endpoint, haproxy or kube-vip;
* **check** the nodes and the whole cluster.

See the [reference orchestrations](overrides/reference/README.md).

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

1. Make a working directory and get the chart into it:

   ```bash
   mkdir cluster && cd cluster
   # TODO: download the archive of the chart instead, once it's published
   git clone https://opendev.org/airship/promenade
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
   ARGS="kubeadm ./promenade/charts/kubeadm -f nodes.yaml -f ./promenade/charts/kubeadm/overrides/reference/orchestration-ssh-ca.yaml"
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

   then apply them on top of the values of the release: `helm upgrade kubeadm ./promenade/charts/kubeadm --namespace kube-system --reuse-values -f values.yaml`.

## Roadmap

The chart has been in production for a year, and its core is stable. Below are the next steps and the wishlist, subject to change.

### Planned
- **No-Pivot Mode:** management remains on the parent cluster instead of pivoting to self-hosted child management. The parent keeps the CA of the child in a Secret, cert-manager issues an admin certificate from it, and a CronJob of the chart builds the kubeconfig Secret of the child, again after every renewal; `secret_admin_tls` goes away. A gate: a single-node parent deploys a 4-node child, with a cloud-init simulation as the provisioner. Optionally, the certificates of the values as references to Secrets of the parent (behind a flag): the chart renders intermediate Secrets, and a Job or a small controller assembles the final ones from them, again when the referenced Secrets change.
- **Phase Validation & Cross-Alignment:** Validate CLI arguments against `kubeadm` phase configurations to warn if parameters contradict each other across phases.

### Backlog
- **Expiry Warnings:** The reconcile loop checks the certificates (`kubeadm certs check-expiration` on control plane nodes, `openssl` for the kubelet certificates) and logs a warning in a stable one-line format (e.g. `WARNING cert-expiry file=... not_after=... days_left=...`) when one expires sooner than a threshold from `values.yaml`, so a log collector such as fluentd can pick it up. A warning, not a failure: it doesn't block the reconcile.
- **Automated & Manual Cert Rotation:** Support certificate rotation using the existing CA via scheduled `CronJob` instances or manual `Job` triggers.
- **Seamless CA Migration:** an intermittent dual-CA trust period with dual-signed / fallback verification. The abrupt one is the rebootstrap.

### Triage
- **Hosted control plane:** a big question whether to do it at all; if so, a big override and a gate. A hosted control plane cluster: the control plane runs as pods on the parent cluster, the target cluster has worker nodes only. A moderate amount of work assembled from standard pieces, without changes to the core of the chart:
  - **Profile, not core code:** the control plane templates ship as files in the chart, disabled by default, and a profile values file (e.g. `profiles/hosted-control-plane.yaml`) wires them in through `bundle.manifests` and disables what isn't needed (masters anchor, VIP).
  - **Control plane on the parent:** `kube-apiserver`, `kube-controller-manager` and `kube-scheduler` Deployments, the API exposed through a LoadBalancer, NodePort or Ingress with SNI passthrough. Upgrades become rollouts on the parent instead of `kubeadm upgrade node`.
  - **Datastore:** `kine` (SQL backend, lighter, fits small and edge clusters) or an etcd StatefulSet for bigger ones.
  - **Konnectivity:** the server as a sidecar of the apiserver (`EgressSelectorConfiguration`), the agents as static pods on the workers, like the HAProxy one, authenticated with mTLS certificates delivered by the chart. Needed for `logs`, `exec`, webhooks and metrics from the parent to the nodes.
  - **PKI:** all certificates pregenerated or issued by cert-manager (CA `Issuer`), the apiserver certificate covering the external endpoint.
  - **Cluster-side kubeadm phases:** `upload-config`, `bootstrap-token` and the `coredns`/`kube-proxy` addons run by a Job on the parent against the hosted API, so the workers join with the usual `kubeadm join` and are reconciled by the workers anchor.
  - **Checks:** the profile replaces the control plane test (Deployments on the parent cluster, kubeconfig from a Secret, datastore and konnectivity checks), the worker checks stay as is.
