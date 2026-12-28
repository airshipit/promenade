# The kubeadm Chart, for Coding Agents

What isn't visible from the code at once.

* Before you change the templates, read [DESIGN.md](DESIGN.md): how the chart is made and how its parts are replaced.
* Before you change what the user sees (values, tools, steps), read its case in [USECASES.md](USECASES.md) and the configuration in DESIGN.md, and update them with the change.

## Tests

* `make test-kubeadm-chart` in the root of the repository runs the mock tests, `test.sh`. They need `helm` and `yq` (mikefarah) and take several minutes. They run the scripts against a fake root file system, no cluster is needed.
* The gates deploy real clusters, their steps are in `tools/deployment/kubeadm*`. They can't be run locally.

## Where Mistakes Are Easy

* `#!needs:` is written by hand. The linker fails on a name that doesn't exist, but it doesn't see a call that isn't declared: the script breaks on the node. Check the needs of every function you change, the calls under `{{ if }}` too.
* A function ending with `_rc` returns a result: 0 is "changed" or "yes", 1 is "unchanged" or "no" and not a failure. It is called in `&&`, `||` and `if`, where `errexit` doesn't work, so it has to `exit` on errors itself.
* The functions run both in the script of a node, maybe without a cluster, and in the anchor. The ones only the reconcile uses may need the API, the phases of the bootstrap may not.
* Any change of the scripts or of the files restarts the anchors of all the nodes: their hashes are in the annotations of the pods. The output of the templates has to be stable.
* The files the scripts need on a node are delivered to `/run/kubeadm`. The ones with private keys of the control plane go to the `ctrl` archives, not to `all`.
* `bundle` of a deployed cluster isn't changed by an upgrade, so don't write migrations for it.
* A gate runs the bash blocks of the Quick Start in `README.md` as they are written.
* `appVersion` in `Chart.yaml` has to be the version in `tools/deployment/kubeadm/day2/upgrade.yaml`, a test checks it.
