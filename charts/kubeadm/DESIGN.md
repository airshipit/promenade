# Design and Configuration

How the chart is made and what can be changed in it. The steps are in the [README](README.md) and in the [use cases](USECASES.md).

* [The Idea](#the-idea)
* [What Helm Does](#what-helm-does)
* [The Layers](#the-layers)
* [The Building Blocks](#the-building-blocks)
* [Configuration](#configuration): [values](#1-values), [functions](#2-functions), [templates](#3-templates), [entrypoint](#4-entrypoint), [the cost](#the-cost), [see the result](#see-the-result)
* [The Reconcile](#the-reconcile)
* [No-Pivot](#no-pivot)

## The Idea

kubeadm bootstraps and upgrades a Kubernetes (k8s) cluster. It does its work in phases, and it can run them one by one. It leaves the rest to the one who runs it: the runtime, the binaries, the settings of the operating system, the configuration files, the VIP, the order of the nodes, the certificates in the course of years.

The chart adds this rest as phases of its own and puts them together with the ones of kubeadm. kubeadm still does everything it can do.

The phases are bash functions. The same functions run in two ways:

```
                                 values.yaml
                                      |
                       functions + files of the nodes
                    /                                   \
           NO k8s cluster yet                 a RUNNING k8s cluster
          (or its API is down)
                    |                                   |
              helm template                   helm install / upgrade
                    |                                   |
          a script of the node                  anchors and Jobs
                    |                                   |
     ssh, cloud-init, a provisioner                Kubernetes
                    |                                   |
                    +------------ the node -------------+
```

* **Without a k8s cluster**, at the bootstrap or when the API is down: `helm template` gives one script with everything in it. It doesn't matter what brings it to the node.
* **With a k8s cluster**: a DaemonSet keeps a pod on every node, the anchor. It runs the functions on the host with `chroot`.

Both get the same files in the same place, `/run/kubeadm`, so a function doesn't know which way it was started.

## What Helm Does

Helm renders the templates and delivers the result. There are no hooks except the pod of `helm test`, no `lookup`, and no logic that depends on the way of delivery. So `helm upgrade`, `helm template` with `kubectl apply`, and Flux deliver the same thing.

## The Layers

From the bottom to the top, each one uses only the ones below:

| Layer | What it is | Where |
|---|---|---|
| Tools of the node | kubeadm, kubelet, crictl, systemctl, openssl | the node |
| Files | functions that compare, copy and set the permissions | `phases/modules/fs` |
| Modules | functions of one area: certificates, kubelet, runtime, etcd, VIP | `phases/modules/*` |
| Compositions | the reconcile, the change of the CAs, the profiles of the phases | `phases/_reconciler.sh.tpl`, `phases/_cert_orchestrator.sh.tpl`, `phase_runner.profiles` |
| Ways to run | the script of a node, the wrapper of the pods | `bin/_run_phases.sh.tpl`, `bin/_run_in_pod_wrapper.sh.tpl` |
| Orchestration | the order of the nodes | the rollout of the DaemonSets, the Job of the CAs, `ssh-bootstrap.sh` |

The paths are in `templates/`.

## The Building Blocks

**The linker** (`lib/_linker.tpl`). A script takes only the functions it needs. Every function says which ones it uses, with `#!define:` and `#!needs:` comments, and the linker collects them in the right order. The model is the linker of compiled languages with its object files and symbols. A missing function fails the render, not the node. A function defined again later replaces the first one, and [the overrides of the functions](#2-functions) are based on this.

**The archives** (`lib`, `phases/modules/fs`). The files of a node are packed into a tar right in the templates. There are separate archives for all the nodes and for the control plane nodes, so the anchors of the workers don't get the keys of the CAs, and the same two for the files of a single node. The script of a node has all of them, one script fits every role.

**The patches** (`lib/_smp_lt.tpl`). A strategic merge patch, as in kubectl and kustomize, written in templates. It makes it possible to change a part of a manifest without copying it, see [Templates](#3-templates).

**The bundle** (`lib/bundle`). The files of the chart, except the library itself, are rendered through one function, which first looks for a replacement in the values. So they can all be replaced, and a cluster is described by the values only, see [Templates](#3-templates) too.

## Configuration

Everything the chart does on the nodes is configured from the values, without a fork. There are four levels, from a plain setting to what the chart renders at all. Start with the first one: the higher the level, the more of the chart you maintain yourself. The first one needs nothing of the above, the others change the building blocks.

| Level | What it changes | Where |
|---|---|---|
| [Values](#1-values) | settings, versions, files, the list of the phases | `values.yaml` of the chart |
| [Functions](#2-functions) | one function or variable of the scripts | `bundle.tpl."templates/phases/_overrides.sh.tpl"` |
| [Templates](#3-templates) | a patch of a manifest, a whole file, an extra manifest | `bundle.tpl`, `bundle.manifests` |
| [Entrypoint](#4-entrypoint) | what the chart renders at all | `entrypoint` |

The [reference overrides](overrides/reference/README.md) use all of them and are the examples to start from.

The values change during the life of the cluster. The other levels are its design: choose them before the cluster is deployed. To change `bundle` of a deployed cluster, uninstall the release and install it again, the nodes and the control plane go on running.

### 1. Values

Every option is described in [values.yaml](values.yaml). Besides the plain settings there are three kinds worth knowing.

**Files on the nodes.** The lists `os.fsgroup` and `cri.fsgroup` are the files the chart keeps on the nodes. An item is a directory, a file with content, a template of the chart, a copy of a file of the node or a removed file:

```yaml
os:
  fsgroup:
    - path: /etc/modules-load.d/k8s.conf
      state: content
      from: |
        overlay
        br_netfilter
      owner: "root:root"
      mode: "0644"
    - path: /etc/sysctl.d/k8s.conf
      state: content
      from: |
        net.ipv4.ip_forward = 1
        net.bridge.bridge-nf-call-iptables = 1
        fs.inotify.max_user_instances = 8192
      owner: "root:root"
      mode: "0644"
```

Helm replaces lists as a whole, so keep the items you need. The configurations of kubeadm are in `kubeadm.templates`, a map from the name of the file on the node to the path of its template.

**Values that are templates.** Some strings are rendered by the chart, so they can use other values. `binaries.<kind>.url` are such strings, `${arch}` in them is substituted on the node. This is how a local mirror is set:

```yaml
binaries:
  kubernetes:
    url: "https://mirror.example.com/kubernetes/{{ .Values.cluster_config.kubernetesVersion }}/${arch}/${name}"
```

`orchestration-ssh-ca.yaml` takes the binaries from one archive, there it is `archive_url` instead of `url`.

`binaries.<kind>.sync` is a whole function that installs the binaries. The reference overrides install CRI-O or containerd with it.

**The phases.** `phase_runner.profiles` lists the phases the script of a node runs, in their order. A phase is a function of the scripts, so a profile can drop a phase, move it or name a function of yours. A list given in the values replaces the one of the chart.

### 2. Functions

The scripts of the chart are assembled from functions. `templates/phases/_overrides.sh.tpl` is empty in the chart and is read after all the others, so a function defined there replaces the one with the same name in every script:

```yaml
bundle:
  tpl:
    "templates/phases/_overrides.sh.tpl": |
      #!define: node_drain
      #!needs: node_info_update
      # evicts the pods without a controller too
      node_drain() {
        node_info_update kubelet_restarting true
        kubectl drain "${NODE_NAME}" --pod-selector '!service-restart' --ignore-daemonsets --delete-emptydir-data --force
      }
```

* `#!define: <name>` starts a function or a variable, its text goes on till the next `#!define:`.
* `#!needs: <name>, ...` names the functions and variables it uses, they are added to the script with it. A name that doesn't exist fails the render.
* A function whose name starts with `_` and that has no `#!define:` of its own belongs to the function next to it. To replace it, replace its owner.
* The text is a template, so it can use the values: `(index . 0).Values`.

The functions are in `templates/phases`, with their arguments described above each one. The most useful ones to replace are the steps of the anchor, `reconcile_*` in [_reconciler.sh.tpl](templates/phases/_reconciler.sh.tpl). E.g. a distribution with an image based operating system replaces `reconcile_sync_binaries`, because the binaries come with the image, and `reconcile_restart`, because the node reboots.

### 3. Templates

`bundle.tpl` is a map from the path of a file of the chart to its replacement. `bundle.manifests` adds manifests.

**A patch** changes a part of a manifest and keeps the rest from the chart. Its key is the path with `.patch` at the end:

```yaml
bundle:
  tpl:
    "templates/_daemonset-masters.yaml.patch": |
      spec:
        template:
          spec:
            containers:
              - name: anchor
                resources:
                  requests:
                    cpu: 50m
                    memory: 64Mi
```

It is a strategic merge patch, as in `kubectl patch` and kustomize: the containers, the variables and the volumes are merged by their names, `null` removes a field, `$patch: replace` and `$patch: delete` work too. The patch is a template too: the values are `(index . 0).Values` in it, and `.Values` in the one of `_job-service-restart.yaml`. The files that can be patched:

| File in `templates/` | What it is |
|---|---|
| `_daemonset-masters.yaml`, `_daemonset-workers.yaml` | the anchors |
| `_job-cert-rotation-orchestrator.yaml` | the Job that changes the CAs |
| `_cronjob-cert-renewal.yaml` | the renewal of the certificates |
| `_deployment-child-lifecycle-manager.yaml` | the manager in the parent cluster |
| `_pod-test.yaml` | the pod of `helm test` |
| `phases/modules/certs/_job-rotation-step.yaml` | the Jobs of one node of the change of the CAs and of the renewal |
| `phases/modules/reconcile/_job-service-restart.yaml` | the Job that restarts kubelet or the runtime |
| `phases/modules/vip/_pod-haproxy.yaml`, `phases/modules/vip/_pod-kube-vip.yaml` | the static pods of the VIP |

**A whole file** is replaced by its path. The usual ones are the configurations, which the reference overrides define too:

```yaml
bundle:
  tpl:
    "templates/phases/modules/kubelet/_kubelet-config.yaml": |
      apiVersion: kubelet.config.k8s.io/v1beta1
      kind: KubeletConfiguration
      cgroupDriver: systemd
      clusterDomain: {{ .Values.network.dns.cluster_domain }}
      staticPodPath: /etc/kubernetes/manifests
      maxPods: 200
```

The replacement gets the same argument as the original, so take the values the way the original does. A new version of the chart doesn't change a replaced file, so compare it with the one of the chart when you upgrade. The list of the modules of the scripts is a file too, [_modules.tpl](templates/phases/_modules.tpl): a deployment can remove a module or add one.

A VIP of your own is a new file: add its name to `vip.modules` and define `vip_<name>_sync`, `vip_<name>_reconcile` and `vip_<name>_endpoint_check` in `bundle.tpl."templates/phases/modules/vip/_<name>.sh.tpl"`.

**An extra manifest** is a template in `bundle.tpl` and its path in `bundle.manifests`:

```yaml
bundle:
  tpl:
    "manifests/priority-class.yaml": |
      ---
      apiVersion: scheduling.k8s.io/v1
      kind: PriorityClass
      metadata:
        name: {{ .Values.kubeconfig.clusterName }}-critical
      value: 1000000
  manifests:
    priority_class: "manifests/priority-class.yaml"
```

`manifests.priority_class: false` switches it off, as the manifests of the chart. In [No-Pivot](USECASES.md#manage-the-cluster-from-a-parent-no-pivot) the extra manifests go to the parent cluster.

### 4. Entrypoint

`entrypoint` is a map of templates, and the chart renders all of them. There are two:

* `default` renders the chart;
* `tools` renders the Secret with the tools, if `manifests.secret_tools` is true.

Replace `tools` to add tools of your own next to `gen-pki.sh`. This is how the reference overrides add `ssh-bootstrap.sh`, and how a distribution adds its own way to run the scripts of the nodes:

```yaml
entrypoint:
  "tools": |
    {{ if .Values.manifests.secret_tools }}
    ---
    apiVersion: v1
    kind: Secret
    metadata:
      name: {{ include "kubeadm.fullname" . }}-tools
    type: Opaque
    data:
      gen-pki.sh: {{ tuple . "templates/phases/modules/certs/_gen-pki.sh.tpl" | include "kubeadm.bundle.template" | b64enc }}
      my-bootstrap.sh: {{ tuple . "tools/my-bootstrap.sh" | include "kubeadm.bundle.template" | b64enc }}
    {{ end }}
bundle:
  tpl:
    "tools/my-bootstrap.sh": |
      #!/bin/bash
      echo "bootstrap {{ len .Values.nodes }} nodes"
```

`--set entrypoint.default=null` renders only the tools. They can be rendered before the values are complete, e.g. to generate the CAs.

### The Cost

* To change the chart one has to read both bash and Go templates, often in one file.
* `#!needs:` is written by hand. The linker finds a name that doesn't exist, but not a call that isn't declared.
* The functions run as root on the node and there is no compiler to check them. The mock tests in `test.sh` run them against a fake root file system, and the gates run them on real clusters.

### See the Result

`helm template` shows what a change does before it gets to a cluster, `ARGS` are the values of the cluster as in [Before You Start](USECASES.md#before-you-start):

```bash
(umask 077; helm template ${ARGS} -f values-pki.yaml --namespace kube-system > all.yaml)
```

The scripts of the anchors are in the ConfigMap `kubeadm-service-bin`. The script of a node is rendered as in [Bootstrap by Hand](USECASES.md#bootstrap-by-hand-or-by-a-provisioner). `bundle.debug: true` marks the extra manifests in the output.

## The Reconcile

The anchor works as a controller of Kubernetes, but it doesn't check everything all the time: it does the difference between the values and what was applied to the node before. A file changed on the node by hand isn't noticed. The next pass puts the files of the chart back, but restarts nothing because of that, and the manifests kubeadm has generated stay as they are until kubeadm runs again. Between the passes only the VIP and the expiry of the certificates are watched.

```
   the anchor starts  <----------------------------------+
        |                                                |
   wait: the bootstrap, a change of the CAs              |
        |                                                |
   binaries, runtime, files     what differs             |
        |                                                |
   kubeadm upgrade              if it is needed          |
        |                                                |
   drain, restart, uncordon     if it is needed          |
        |                                                |
   VIP, checks  -- failed ------------------------------>+
        |                                                |
   ready: the rollout goes to the next node              |
        |                                                |
   watch: the VIP, the expiry of the certificates        |
        |                                                |
   new values: the anchor is replaced ------------------>+
```

A pass goes in this order: the binaries, the settings of the system, the runtime, the files, `kubeadm upgrade` if its configuration or the version has changed, the restarts, the VIP, the checks. After the checks the anchor becomes ready and waits for the next change.

* **What has been applied** is kept on the Node object as checksums of the files. A pass that was interrupted leaves its work to the next one.
* **The order of the nodes** is the rollout of the DaemonSet. An anchor that isn't ready stops it, so a mistake stays on one control plane node or on one group of the workers.
* **The restarts** of kubelet and of the runtime go through a Job, because the anchor itself runs under them.

The reconcile doesn't change the CAs. A node with a new CA can't talk to a node with the old one, so this needs an order of steps over all the nodes. The Job `cert-rotation-orchestrator` does it in passes: every node trusts both CAs, then gets the new certificates, then stops trusting the old CA. The finished steps are in a ConfigMap, and a new Job goes on from there.

## No-Pivot

One release in the parent cluster manages the child. The child lifecycle manager is a small Deployment on the standard library of Python. It applies to the child the same manifests the release would have there, so the nodes don't notice the difference, and a cluster can move between the two ways.

```
   parent k8s cluster                            child k8s cluster

   values.yaml
        |
   helm install / upgrade
        |
   Secrets: the CA, the files, the manifests
        |
   child lifecycle manager
        |
        +-- the kubeconfig (Secret) ---------->  the CNI and the rest,
        |                                        deployed by others
        |
        +-- the scripts of the nodes (Secrets)
        |        |
        |   cloud-init, a provisioner -------->  the bootstrap of the nodes
        |
        +-- the manifests, by the API -------->  the anchors, one on every node
        |                                             |
        |                                        the reconcile: files, upgrade,
        |                                        restarts, checks
        |                                             |
        +<- ready when all the anchors are ----------+
```

The parent only delivers. The reconcile runs in the child, on its nodes, so the child goes on without the parent, and the parent needs only the API of the child, no access to the nodes.

The manager builds the scripts of the nodes too, because Helm keeps a release in one Secret with a limit of 1 MiB, and the scripts of many nodes don't fit there.
