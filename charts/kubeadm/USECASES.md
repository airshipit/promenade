# Use Cases

The steps for every capability listed in the [README](README.md). They continue its [Quick Start](README.md#quick-start), so the examples use the cluster of `orchestration-ssh-ca.yaml`. What differs with `orchestration-ssh-full.yaml` is said in each case.

* [Before You Start](#before-you-start)
* [Bootstrap by Hand or by a Provisioner](#bootstrap-by-hand-or-by-a-provisioner)
* [Join a Node](#join-a-node)
* [Remove a Node](#remove-a-node)
* [Reconfigure the Cluster](#reconfigure-the-cluster)
* [Upgrade the Cluster](#upgrade-the-cluster)
* [Check the Cluster](#check-the-cluster)
* [Change the CAs Without Downtime](#change-the-cas-without-downtime)
* [Change the CAs Abruptly](#change-the-cas-abruptly)
* [Renew the Certificates](#renew-the-certificates)
* [Restore the Control Plane From an etcd Snapshot](#restore-the-control-plane-from-an-etcd-snapshot)
* [Choose the VIP](#choose-the-vip)
* [Manage the Cluster From a Parent (No-Pivot)](#manage-the-cluster-from-a-parent-no-pivot)
* [Pivot and Return](#pivot-and-return)
* [Lose the Parent](#lose-the-parent)

## Before You Start

The commands run on the first control plane node, in the directory of the Quick Start:

| File | What it is |
|---|---|
| `kubeadm.tgz` | the chart |
| `orchestration-ssh-ca.yaml` | the reference override |
| `nodes.yaml` | the nodes of the cluster |
| `values.yaml` | your changes, it may be empty |
| `values-pki.yaml` | the CAs and the service account key |

`values-pki.yaml` has the private keys of the CAs. Keep the directory private and keep a copy of it outside the cluster: a lost control plane is restored with these files.

The examples use one variable and one function:

```bash
touch values.yaml
ARGS="kubeadm ./kubeadm.tgz -f nodes.yaml -f ./orchestration-ssh-ca.yaml -f values.yaml"

# prints the tool $1 of the chart, the rest are arguments of helm template
tool() {
  helm template ${ARGS} "${@:2}" --set manifests.secret_tools=true --set entrypoint.default=null \
    | sed -n "s/^ *$1: *\(.*\)/\1/p" | base64 -d
}
```

The tools are bash scripts:

| Tool | What it does |
|---|---|
| `gen-pki.sh` | generates the CAs and the service account key |
| `gen-pki-full.sh` | the same and all the other certificates (`orchestration-ssh-full.yaml` only) |
| `ssh-bootstrap.sh` | bootstraps the cluster, joins nodes, restores the control plane |
| `ssh-rebootstrap.sh` | changes the CAs abruptly |

The ssh tools read `CHART_ARGS` (the release, the chart and the values), `SSH` (the ssh command), `SUDO` (empty for root) and `HELM` from the environment.

Two actions are repeated in many cases:

* **apply the values** to the cluster:

  ```bash
  helm upgrade ${ARGS} -f values-pki.yaml --namespace kube-system
  ```

* **take the admin kubeconfig**, because its certificate is issued by the CA of the cluster:

  ```bash
  (umask 077; sudo kubectl --kubeconfig /etc/kubernetes/admin.conf config view --raw --flatten > ~/.kube/config)
  ```

## Bootstrap by Hand or by a Provisioner

`ssh-bootstrap.sh` is one way to run the script of a node. The script itself needs no ssh and no cluster: it is one file with everything the chart puts on the node, and anything that can run a file as root can run it.

1. Generate the CAs, if there are none yet:

   ```bash
   tool gen-pki.sh | bash -s -- --out-file values-pki.yaml
   ```

2. Render the script of every node, `phase_runner.nodename` is the name of the node:

   ```bash
   for node in cp-1 cp-2 cp-3 worker-1 worker-2; do
     (umask 077; helm template ${ARGS} -f values-pki.yaml \
       --set phase_runner.nodename=${node} \
       | sed -n 's/^ *script: *\(.*\)/\1/p' | base64 -d > ${node}.sh)
   done
   ```

   The script has the keys of the CAs, so treat it as a secret. It is about 100 KiB, `phase_runner.compress_fs=tgz` makes it smaller.

3. Copy `cp-1.sh` to the first control plane node and run it there as root:

   ```bash
   export NODE_NAME=cp-1 NODE_IP=10.0.0.11 NODE_ROLE=master
   bash cp-1.sh -- kubeadm_run init --config /etc/kubernetes/kubeadm/init_config.yaml
   ```

   `NODE_NAME` is the hostname by default, `NODE_IP` the first address of the node, `NODE_ROLE` is `master` or `worker`, `master` by default.

4. Create a token for the other nodes there:

   ```bash
   kubeadm token create --ttl 2h
   ```

5. Run the scripts of the other nodes, each one on its node:

   ```bash
   # a control plane node
   export NODE_NAME=cp-2 NODE_IP=10.0.0.12 NODE_ROLE=master KUBEADM_TOKEN=<token>
   bash cp-2.sh -- kubeadm_run join --config /etc/kubernetes/kubeadm/join_config.yaml

   # a worker
   export NODE_NAME=worker-1 NODE_IP=10.0.0.21 NODE_ROLE=worker KUBEADM_TOKEN=<token>
   bash worker-1.sh -- kubeadm_run join --config /etc/kubernetes/kubeadm/join_worker_config.yaml
   ```

6. Continue with step 4 of the Quick Start: the kubeconfig, the CNI, the chart in the cluster.

**A provisioner** does the same. With cloud-init the value of `script` goes to the user data as it is in the rendered Secret, in base64:

```yaml
#cloud-config
write_files:
  - path: /root/bootstrap.sh
    permissions: "0700"
    encoding: b64
    content: <the value of script>
runcmd:
  - NODE_ROLE=worker KUBEADM_TOKEN=<token> bash /root/bootstrap.sh -- kubeadm_run join --config /etc/kubernetes/kubeadm/join_worker_config.yaml
```

**The phases.** The script runs the phases of `phase_runner.profiles.bootstrap` in their order. The command line changes that:

| Command line | What runs |
|---|---|
| `bash node.sh` | all the phases, `kubeadm init` without arguments |
| `bash node.sh -- kubeadm_run join ...` | all the phases, `kubeadm_run` with these arguments |
| `bash node.sh --run -- check_run` | only the named phases, in the order of the command line |

A phase with `+` in the profile runs only if the command line names it.

## Join a Node

1. Add the node to `nodes.yaml`, not in the first place: the first control plane node of the file is the one the others join. With `orchestration-ssh-full.yaml` a node needs its `labels`, see the header of the file.

2. With `orchestration-ssh-full.yaml` only: issue the certificates of the new node, the existing ones are kept:

   ```bash
   tool gen-pki-full.sh | bash -s -- --out-file values-pki.yaml
   ```

3. Apply the values, so that the chart in the cluster knows the node:

   ```bash
   helm upgrade ${ARGS} -f values-pki.yaml --namespace kube-system
   ```

4. Join it, several names are possible:

   ```bash
   tool ssh-bootstrap.sh > ssh-bootstrap.sh
   CHART_ARGS="${ARGS}" PKI_VALUES=values-pki.yaml bash ssh-bootstrap.sh --join worker-3
   ```

By hand it is the script of the node with `kubeadm_run join`, as [above](#bootstrap-by-hand-or-by-a-provisioner).

## Remove a Node

1. Remove the node as [kubeadm describes](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/create-cluster-kubeadm/#remove-the-node). On a control plane node `kubeadm reset` [removes its etcd member too](https://kubernetes.io/docs/reference/setup-tools/kubeadm/kubeadm-reset/#reset-workflow), so remove these nodes one at a time.

2. Remove it from `nodes.yaml`, with `orchestration-ssh-full.yaml` also its certificates from `certs.nodes` of `values-pki.yaml`, then apply the values:

   ```bash
   helm upgrade ${ARGS} -f values-pki.yaml --namespace kube-system
   ```

3. Check the cluster, the test finds an etcd member left without its node:

   ```bash
   helm test kubeadm --namespace kube-system --logs --timeout 30m
   ```

Before you remove the first control plane node, move the directory with the values to another one and go on there.

**A dead node** can't be reset, only `kubectl delete node` is left of step 1. If it was a control plane node, remove its etcd member too, `etcd-cp-1` is the etcd of a living node:

```bash
etcdctl() {
  kubectl -n kube-system exec etcd-cp-1 -- etcdctl \
    --endpoints https://127.0.0.1:2379 \
    --cacert /etc/kubernetes/pki/etcd/ca.crt \
    --cert /etc/kubernetes/pki/etcd/healthcheck-client.crt \
    --key /etc/kubernetes/pki/etcd/healthcheck-client.key "$@"
}
etcdctl member list
etcdctl member remove <the id of the member>
```

Install the operating system again before the machine joins any cluster: `kubeadm reset` leaves the files of the chart and of the CNI there.

## Reconfigure the Cluster

1. Put the change into `values.yaml`, e.g. another range of the node ports:

   ```yaml
   network:
     service_node_port_range: 30000-32700
   ```

2. Apply the values:

   ```bash
   helm upgrade ${ARGS} -f values-pki.yaml --namespace kube-system
   ```

3. Wait until the anchors, the pods of the chart on the nodes, are ready:

   ```bash
   kubectl -n kube-system rollout status daemonset/kubeadm-service-masters-anchor --timeout 60m
   kubectl -n kube-system rollout status daemonset/kubeadm-service-workers-anchor --timeout 60m
   ```

What happens on the nodes:

* the control plane nodes go one by one, the workers in groups of 25%;
* the anchor compares the files of the values with the ones applied to the node and does only what the difference needs: `kubeadm upgrade`, a restart of the apiserver, of the runtime or of kubelet;
* before a restart of the runtime or of kubelet the node is drained (`anchor.reconcile.kubelet_drain`);
* the anchor is ready once the checks of the node pass. If they don't, the rollout stops there and the next nodes aren't changed.

The log of an anchor is in `kubectl logs` and on the node, in `/var/log/kubeadm_output_*.log`.

## Upgrade the Cluster

1. Put the new versions into `values.yaml`. Kubernetes goes one minor version at a time, CRI-O follows its minor version:

   ```yaml
   cluster_config:
     kubernetesVersion: vX.Y.Z
   binaries:
     cri:
       version: vX.Y.Z
   ```

   With `orchestration-ssh-full.yaml` the runtime is `binaries.cri.containerd.version` and `binaries.cri.runc.url`. The images of the static pods and of the anchors are in `images.tags`.

2. Apply the values and wait for the anchors, as in [Reconfigure the Cluster](#reconfigure-the-cluster).

3. Check the versions:

   ```bash
   helm test kubeadm --namespace kube-system --logs --timeout 30m
   ```

The binaries are downloaded and replaced by the anchors. The workers wait until all the apiservers have the new version. The upgrade and a reconfiguration can go in the same change.

To upgrade the chart itself, put its new version in place of `kubeadm.tgz`, then apply the same values.

## Check the Cluster

* **The nodes.** A ready anchor means that the checks of its node passed: the static pods run, the certificates of the files are the ones served, the VIP follows the apiservers.

* **The whole cluster.** `helm test` waits for the anchors, then checks the nodes, the control plane, the versions and the etcd members:

  ```bash
  helm test kubeadm --namespace kube-system --logs --timeout 30m
  ```

* **The certificates.** The anchors warn about the certificates that expire in less than `checks.certs_expiry_days`, once an hour:

  ```bash
  for ds in masters workers; do
    kubectl -n kube-system logs daemonset/kubeadm-service-${ds}-anchor --all-pods --prefix | grep 'WARN cert-expiry'
  done
  ```

* **A node without the API.** The script of the node runs the checks too: `bash cp-1.sh --run -- check_run`.

## Change the CAs Without Downtime

A Job of the chart changes the CAs and the service account key while the cluster works. The nodes first trust both the old and the new CAs, then get certificates of the new ones, then the old CAs are removed.

1. Enable the Job in `values.yaml`. It can stay enabled, without a change of the CAs it ends at once:

   ```yaml
   manifests:
     job_cert_rotation: true
   ```

2. Add the pods that use the API to `certs.sa_refresh_selectors`, e.g. the CNI and the operators. The Job restarts them one by one, so they get tokens of the new key. The list replaces the one of the reference override, so keep its items.

3. Generate the new CAs into a new file and keep the old one:

   ```bash
   tool gen-pki.sh | bash -s -- --out-file values-pki-new.yaml
   # with orchestration-ssh-full.yaml only
   # tool gen-pki-full.sh | bash -s -- --out-file values-pki-new.yaml
   mv values-pki.yaml values-pki-old.yaml
   mv values-pki-new.yaml values-pki.yaml
   ```

4. Apply the values:

   ```bash
   helm upgrade ${ARGS} -f values-pki.yaml --namespace kube-system
   ```

5. Wait for the Job. The kubeconfig of the old CA stops working on the way, the one of the node works all the time:

   ```bash
   sudo kubectl --kubeconfig /etc/kubernetes/admin.conf -n kube-system get jobs -l kubeadm-cert-rotation=true
   sudo kubectl --kubeconfig /etc/kubernetes/admin.conf -n kube-system logs job/<the orchestrator job>
   ```

   The log ends with `the CAs are rotated`.

6. Take the admin kubeconfig again and give new ones to everyone who had a kubeconfig with the old CA.

If the Job fails, fix the cause and create it again: `kubectl delete` the Job, then apply the same values. It continues from the step it stopped at. Don't change the CAs of the values until it ends.

Other changes, an upgrade too, can go with the new CAs: the anchors apply them after the rotation. The control plane nodes go one by one, the workers in groups of `certs.rotation.workers_percent`.

With Flux set `disableWaitForJobs: true` in the HelmRelease, the Job runs longer than the timeout of an upgrade.

## Change the CAs Abruptly

`ssh-rebootstrap.sh` changes the CAs on all the nodes at once. It doesn't need the API, so it also works when the certificates have expired and the API is down. The control plane restarts, and the API is unavailable meanwhile.

1. Generate the new CAs. Skip this step if only the certificates have expired and the CAs are good: use `values-pki.yaml` below, and kubeadm issues the certificates again.

   ```bash
   tool gen-pki.sh | bash -s -- --out-file values-pki-new.yaml
   # with orchestration-ssh-full.yaml only
   # tool gen-pki-full.sh | bash -s -- --out-file values-pki-new.yaml
   ```

2. Run the tool. It stops the anchors from changing the nodes, backs up the certificates to `/var/lib/kubeadm-backup` of every node, then puts the new ones there. The option restarts the pods of `certs.sa_refresh_selectors`:

   ```bash
   tool ssh-rebootstrap.sh -f values-pki-new.yaml > ssh-rebootstrap.sh
   export CHART_ARGS="${ARGS} -f values-pki-new.yaml"
   bash ssh-rebootstrap.sh --refresh-sa-in-selected-pods
   ```

3. Take the admin kubeconfig again.

4. Give the new CAs to the chart in the cluster. Skip it if the CAs are the same:

   ```bash
   mv values-pki.yaml values-pki-old.yaml
   mv values-pki-new.yaml values-pki.yaml
   helm upgrade ${ARGS} -f values-pki.yaml --namespace kube-system
   ```

5. Remove the backups. The anchors go on after that:

   ```bash
   export CHART_ARGS="${ARGS} -f values-pki.yaml"
   bash ssh-rebootstrap.sh -- backup remove
   ```

**Roll back.** If step 2 fails, put the old certificates back and restart the components, the tool prints this command too:

```bash
bash ssh-rebootstrap.sh -- backup restore -- kubelet_stop -- static_pods_stop -- cri_restart -- kubelet_start
```

The release still has the old CAs then, so only remove the backups, as in step 5.

## Renew the Certificates

**The CAs only in the values** (`orchestration-ssh-ca.yaml`): kubeadm issues the certificates for a year, and a CronJob of the chart renews them. Nothing has to be done.

* It runs every night and renews the certificates of a control plane node if one of them expires in less than 60 days: `certs.renewal_cronjob.schedule` and `days`.
* The nodes go one by one. If a node fails, its old certificates are put back.
* The certificate of the admin kubeconfig is renewed too, so take the kubeconfig again at least once a year.
* To run it now:

  ```bash
  kubectl -n kube-system create job cert-renewal-now --from=cronjob/kubeadm-service-cert-renewal
  ```

* To switch it off: `manifests.cronjob_cert_renewal: false`.

**All the certificates in the values** (`orchestration-ssh-full.yaml`): the certificates are renewed by new ones in the values.

1. Keep only `ca`, `etcd_ca`, `etcd_ca_peer`, `front_proxy_ca` and `sa` of `certs` in `values-pki.yaml`.
2. Issue the rest again: `tool gen-pki-full.sh | bash -s -- --out-file values-pki.yaml`.
3. Apply the values and wait for the anchors, as in [Reconfigure the Cluster](#reconfigure-the-cluster).

## Restore the Control Plane From an etcd Snapshot

The control plane is lost, the workers still run. The control plane nodes are bootstrapped again with the etcd of the snapshot and the same CAs, so the workers reconnect by themselves. `ssh-bootstrap.sh` of `orchestration-ssh-ca.yaml` has the option for it.

**Before**, make snapshots regularly and keep them outside the cluster, with a copy of the directory with the values:

```bash
kubectl -n kube-system exec etcd-cp-1 -- etcdctl \
  --endpoints https://127.0.0.1:2379 \
  --cacert /etc/kubernetes/pki/etcd/ca.crt \
  --cert /etc/kubernetes/pki/etcd/healthcheck-client.crt \
  --key /etc/kubernetes/pki/etcd/healthcheck-client.key \
  snapshot save /var/lib/etcd/snapshot.db
sudo mv /var/lib/etcd/snapshot.db /root/snapshot.db
```

**To restore:**

1. Clean every control plane node. New nodes with the same names and addresses don't need it:

   ```bash
   sudo kubeadm reset -f --skip-phases=remove-etcd-member
   sudo find /var/lib/etcd -mindepth 1 -delete
   ```

2. Copy the snapshot to the first control plane node, outside `/var/lib/etcd`. The commands run there, so the directory with the values has to be there too.

3. Bootstrap the control plane with it. The values are the ones the cluster had, `values-pki.yaml` too:

   ```bash
   tool ssh-bootstrap.sh > ssh-bootstrap.sh
   CHART_ARGS="${ARGS}" PKI_VALUES=values-pki.yaml bash ssh-bootstrap.sh --restore /root/snapshot.db
   ```

4. Take the admin kubeconfig again and check the cluster:

   ```bash
   helm test kubeadm --namespace kube-system --logs --timeout 30m
   ```

The cluster is in the state of the snapshot, what was changed after it is lost.

By hand, the first control plane node takes the snapshot with the phase `etcd_restore`, which goes before `kubeadm_run`; the data directory isn't empty after it, and kubeadm has to accept that:

```bash
bash cp-1.sh --run -- etcd_restore /root/snapshot.db -- kubeadm_run init --config /etc/kubernetes/kubeadm/init_config.yaml --ignore-preflight-errors=DirAvailable--var-lib-etcd
```

This is only the part with the snapshot. `ssh-bootstrap.sh` shows the phases before and after it, and removes the Node objects of the other control plane nodes before they join.

## Choose the VIP

The control plane endpoint is served by a static pod of the chart:

| | haproxy | kube-vip |
|---|---|---|
| Where it runs | on every node | on the control plane nodes |
| The endpoint | an address of the node itself, e.g. `127.0.0.1:6553` | an address of the network of the nodes |
| One address for the clients outside | no | yes |
| What the network has to give | nothing | a free address and ARP between the control plane nodes |

`orchestration-ssh-ca.yaml` uses haproxy. For kube-vip put the address and the interface of the nodes into `values.yaml` before the bootstrap. The port is the one of the apiserver:

```yaml
kubeconfig:
  controlPlaneEndpoint: "10.0.0.10:6443"
vip:
  init_argname: kube_vip
  init_val: "10.0.0.10|eth0"
```

A node keeps the VIP it was bootstrapped with, a later change of these values doesn't switch it. Without a VIP of the chart, e.g. behind a load balancer of your own, set `init_val: ""` and the endpoint.

If the interfaces of the nodes have different names, give the VIP to the script of the node: `-- vip_setup kube_vip "10.0.0.10|ens3"`.

The anchors keep the configuration of haproxy in sync with the control plane nodes.

## Manage the Cluster From a Parent (No-Pivot)

The release is installed in another cluster, the parent, and the cluster it manages, the child, has no release of its own. In the parent runs one Deployment, the child lifecycle manager. It issues the admin kubeconfig of the child, builds the scripts of its nodes and applies the anchors to it.

The parent has to reach the control plane endpoint of the child, so the child needs [kube-vip](#choose-the-vip) or a load balancer.

1. Prepare the values of the child as for any cluster: `nodes.yaml`, `values.yaml` with the VIP, `values-pki.yaml` by `gen-pki.sh`.

2. Add `on-parent.yaml`, the part for the parent:

   ```yaml
   phase_runner:
     # the manager builds the scripts of the nodes, not Helm
     built_by: manager
     compress_fs: tgz
   manifests:
     # remove it if you do not run ssh-bootstrap.sh in step 4
     secret_tools: true
     job_cert_rotation: true
     deployment_child_lifecycle_manager: true
     rbac_child_lifecycle_manager: true
     secret_kubeconfig: true
     secret_ca_tls: true
     # the main switch to No-Pivot: the anchors go to the child, not to the
     # parent. Needs the four gates of the manager above
     secret_child_manifests: true
   ```

3. Install the release in the parent, in a namespace of the child:

   ```bash
   helm upgrade --install ${ARGS} -f values-pki.yaml -f on-parent.yaml \
     --namespace child --create-namespace
   kubectl -n child rollout status deployment/kubeadm-service-child-lifecycle-manager --timeout 10m
   ```

   The Deployment is ready though the child doesn't exist yet: its nodes need the Secrets of this release.

4. Bootstrap the nodes. This is the task of an external tool, the one that provisions the machines: the chart only gives it the scripts, as Secrets in the namespace of the child. The tool can make them a part of the cloud-init data of the nodes, [as above](#bootstrap-by-hand-or-by-a-provisioner): `kubeadm init` on the first control plane node, then `kubeadm join` with a token on the others.

   | Secret, the key is `script` | When |
   |---|---|
   | `kubeadm-service-phase-runner` | one for all the nodes, if the values have the CAs only |
   | `kubeadm-service-phase-runner-<node>` | one for every node, if the nodes have certificates of their own in the values |

   Without such a tool do its work by hand: take the scripts from the Secrets and run them with `ssh-bootstrap.sh`, which reads them from a directory:

   ```bash
   umask 077
   mkdir -p scripts/bootstrap
   kubectl -n child get secret kubeadm-service-phase-runner \
     -o jsonpath='{.data.script}' | base64 -d > scripts/bootstrap/script
   # the scripts of the nodes instead: scripts/bootstrap/<node>
   kubectl -n child get secret kubeadm-service-tools \
     -o jsonpath='{.data.ssh-bootstrap\.sh}' | base64 -d > ssh-bootstrap.sh
   SCRIPTS_DIR=scripts bash ssh-bootstrap.sh
   ```

   The same can run in a Job of the parent, with the Secrets mounted.

5. Take the kubeconfig of the child:

   ```bash
   (umask 077; kubectl -n child get secret kubeadm-service-kubeconfig \
     -o jsonpath='{.data.value}' | base64 -d > child.conf)
   ```

6. Deploy the CNI to the child with this kubeconfig. Flux and similar tools can use the Secret itself, the key is `value`.

7. Nothing has to be started in the child: the release in the parent tries to reach it all the time. As soon as the API of the child answers, the manager applies the anchors there and starts to manage it, it doesn't wait for the CNI or for the rest of the nodes. The Deployment isn't ready from then on, until all the anchors of the child are. Wait for it:

   ```bash
   kubectl -n child rollout status deployment/kubeadm-service-child-lifecycle-manager --timeout 60m
   ```

**Later** everything is done with the release in the parent. To reconfigure or upgrade the child, or to change its CAs without downtime, change the values as in the cases above and apply them there:

```bash
helm upgrade ${ARGS} -f values-pki.yaml -f on-parent.yaml --namespace child
kubectl -n child rollout status deployment/kubeadm-service-child-lifecycle-manager --timeout 60m
```

* The manager renews the certificate of the kubeconfig (`admin_credentials`) and changes the kubeconfig with the CAs. A copy of the kubeconfig has to be taken again then.
* The manager reverts the changes made to its objects in the child.
* The Job that changes the CAs runs in the child, its log is there. If it fails, delete it, and the manager starts it again from the step it stopped at.
* With Flux set the `timeout` of the HelmRelease to an hour, the release waits for the child. The gate does all of this [with Flux](../../tools/deployment/kubeadm-nopivot).

**The size of the release.** Helm keeps a release in a Secret, 1 MiB at most. With the CAs only in the values the number of the nodes doesn't matter. With the certificates of every node in the values, `built_by: helm` isn't enough for 5 nodes, `built_by: manager` is enough for about 100.

## Pivot and Return

Pivot gives the cluster its own release, so it doesn't need the parent anymore. The nodes and the control plane aren't restarted. The options of step 2 are the ones of Helm 4.

Only one release may manage the cluster. The manager checks it: while the cluster has a release of its own with the anchors, the manager applies nothing.

**Pivot:**

1. Leave only the kubeconfig to the release in the parent. Write `kubeconfig-only.yaml`:

   ```yaml
   manifests:
     # the manager doesn't apply the anchors to the child
     secret_child_manifests: false
     # and the release doesn't install them in the parent
     daemonset_masters: false
     daemonset_workers: false
     configmap_bin: false
     rbac_anchor: false
     etcd_service: false
     cronjob_cert_renewal: false
     job_cert_rotation: false
     helm_test: false
   ```

   then apply it after `on-parent.yaml`:

   ```bash
   helm upgrade ${ARGS} -f values-pki.yaml -f on-parent.yaml -f kubeconfig-only.yaml \
     --namespace child
   ```

   The anchors stay in the child as they are.

2. Install the release in the child, with the same values except `on-parent.yaml` and `kubeconfig-only.yaml`. It takes over the objects the manager has created:

   ```bash
   helm --kubeconfig child.conf upgrade --install ${ARGS} -f values-pki.yaml \
     --set manifests.job_cert_rotation=true \
     --namespace kube-system --take-ownership --force-conflicts
   ```

   Optional: let the cluster keep the bootstrap scripts of its own nodes, to redeploy a node without the parent. Add to the values of this release:

   ```yaml
   phase_runner:
     # none, the default: no scripts
     built_by: manager
   manifests:
     deployment_child_lifecycle_manager: true
     rbac_child_lifecycle_manager: true
   ```

   The scripts are in the same Secrets as in the parent, in `kube-system`.

3. Check it:

   ```bash
   helm --kubeconfig child.conf test kubeadm --namespace kube-system --logs --timeout 30m
   ```

From here the child is an ordinary cluster of this chart. The release in the parent may stay and keep the kubeconfig, or go. If it goes, take the kubeconfig first; nobody renews that copy.

If the release stays, new CAs go to both releases, to the one in the child first.

**Return** to the parent:

1. Uninstall the release in the child and wait until the anchors are gone. The nodes and the control plane go on:

   ```bash
   helm --kubeconfig child.conf uninstall kubeadm --namespace kube-system \
     --cascade foreground --wait --timeout 15m
   ```

2. Apply the release in the parent without `kubeconfig-only.yaml`, with the values the child has now:

   ```bash
   helm upgrade ${ARGS} -f values-pki.yaml -f on-parent.yaml --namespace child
   kubectl -n child rollout status deployment/kubeadm-service-child-lifecycle-manager --timeout 60m
   ```

## Lose the Parent

The child works without the parent. Its anchors go on, and so does the renewal of its certificates. What stops is the changes: a new configuration, an upgrade, new CAs, the renewal of the kubeconfig.

**Before**, keep outside the parent:

* the values of the child with `values-pki.yaml`, they are enough to get everything back;
* the Secret `kubeadm-service-kubeconfig`. It is needed if the parent is lost in the middle of a change of the CAs: the child may still trust only the old ones.

**To recover**, install the same release with the same values in a new parent, step 3 of [No-Pivot](#manage-the-cluster-from-a-parent-no-pivot). The manager issues a new kubeconfig with the CA of the values and finds the anchors in place, nothing restarts in the child. Without a new parent, [pivot](#pivot-and-return) from step 2.

Don't let two parents manage the same child: remove the release of the old one before it comes back. Uninstalling it changes nothing in the child.
