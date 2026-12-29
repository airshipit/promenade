{{- $envAll := . -}}
{{- $fullname := include "kubeadm.fullname" $envAll -}}
{{- $admin := $envAll.Values.admin_credentials -}}
#!/usr/bin/env python3
# Copyright 2025 AT&T Intellectual Property.  All other rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#    http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# The child lifecycle manager (manifests.deployment_child_lifecycle_manager):
# on a parent cluster, builds the kubeconfig of the cluster into the key value of the
# Secret <fullname>-kubeconfig with an admin client certificate issued with
# the CA <fullname>-ca (admin_credentials), again before it expires and when
# the CA or the endpoint change. The openssl of the image issues it, the rest
# is the standard library of Python: no client of Kubernetes, nothing is
# downloaded. Exits on errors, the restarts of the container retry.
#
# With phase_runner.built_by manager it first builds the phase-runner scripts of
# the nodes into their Secrets, which the release has without data: a release
# with the scripts of many nodes goes beyond the size limit of the Secret Helm
# keeps it in.
#
# Then it applies the objects of the Secret <fullname>-child-manifests to the
# child with that kubeconfig, in each pass, which reverts the changes made
# there, and deletes the ones that aren't in the Secret anymore. Ready once the
# DaemonSets of the child are up to date and available, or while the child
# doesn't exist yet: its nodes may need this release to be bootstrapped. Not
# ready and nothing is applied while a Helm release in the child has the same
# objects: only one release may manage the child.
# Without the Secret (manifests.secret_child_manifests) it only keeps the
# kubeconfig, and without manifests.secret_kubeconfig it only builds the
# scripts.
#
# A new kubeconfig replaces the one in the Secret once the child accepts it,
# e.g. after the VIP moves to the new endpoint. A new CA of the values with
# manifests.job_cert_rotation is rotated without losing the access:
# 1. the CA is added to the kubeconfig, which has the old client certificate,
# 2. the job of the rotation runs until pass 3: the apiservers have
#    certificates of the new CA and trust both,
# 3. the kubeconfig is built with the new CA only,
# 4. the job runs again and does the rest: the old CA isn't trusted anymore.

import base64
import gzip
import hashlib
import io
import json
import os
import re
import shutil
import signal
import ssl
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
WORK = "/tmp/manage-child-lifecycle"
PERIOD = 30
MANIFESTS = "/run/child-manifests/manifests.json"
# the Secrets with the archives (_secret-daemonset-fs.yaml)
FS = "/run/fs"
ARCHIVES = ("all", "ctrl", "all-pernode", "ctrl-pernode")
# only with phase_runner.built_by manager
PHASE_RUNNER_TEMPLATE = "/run/phase-runner-template"
# only with manifests.job_cert_rotation
ROTATION_JOB = "/run/child-manifests/cert-rotation-orchestrator.json"

CA_SECRET = {{ printf "%s-ca" $fullname | toJson }}
COMPRESS_FS = {{ $envAll.Values.phase_runner.compress_fs | toJson }}
KUBECONFIG_SECRET = {{ printf "%s-kubeconfig" $fullname | toJson }}
KEEPS_KUBECONFIG = {{ ternary "True" "False" $envAll.Values.manifests.secret_kubeconfig }}
CHILD_NAMESPACE = {{ $envAll.Values.child_lifecycle_manager.namespace | toJson }}
# the label of the objects the manager applies
MANAGER_LABEL = "kubeadm-child-lifecycle-manager"
FULLNAME = {{ $fullname | toJson }}
# the kinds child_items may have, to find the ones it has no more
PRUNED_KINDS = {("v1", "ServiceAccount"), ("v1", "ConfigMap"), ("v1", "Secret"), ("v1", "Service"),
                ("apps/v1", "DaemonSet"), ("batch/v1", "CronJob"), ("batch/v1", "Job"),
                ("rbac.authorization.k8s.io/v1", "ClusterRole"),
                ("rbac.authorization.k8s.io/v1", "ClusterRoleBinding")}
CLUSTER = {{ $envAll.Values.kubeconfig.clusterName | toJson }}
ENDPOINT = {{ $envAll.Values.kubeconfig.controlPlaneEndpoint | toJson }}
CLIENT = {{ $admin.common_name | toJson }}
ORGANIZATIONS = {{ $admin.organizations | toJson }}
DURATION = {{ $admin.duration | toJson }}
RENEW_BEFORE = {{ $admin.renew_before | toJson }}
# openssl ca with the extensions of a client certificate of kubeadm. The paths
# are in the directory openssl runs in
OPENSSL_CONFIG = b"""[req]
distinguished_name = subject
[subject]
[ca]
default_ca = issuer
[issuer]
database = index.txt
serial = serial
new_certs_dir = .
certificate = ca.crt
private_key = ca.key
default_md = sha256
policy = policy
# the subject of the request as it is, the organizations before the name
preserve = yes
unique_subject = no
x509_extensions = client
[policy]
organizationName = optional
commonName = supplied
[client]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = clientAuth
authorityKeyIdentifier = keyid
"""


def seconds(duration):
    """the seconds of a duration in hours, minutes and seconds, e.g. 8760h"""
    match = re.fullmatch(r"(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?", duration)
    if not duration or not match:
        raise ValueError(f"not a duration in h, m and s: {duration!r}")
    hours, minutes, secs = (int(part or 0) for part in match.groups())
    return hours * 3600 + minutes * 60 + secs


def api(method, path, body=None):
    """a request to the API of the cluster the pod runs in"""
    with open(f"{SA}/token") as token:
        headers = {"Authorization": f"Bearer {token.read()}", "Accept": "application/json",
                   "Content-Type": "application/merge-patch+json"}
    request = urllib.request.Request(
        f"https://{os.environ['KUBERNETES_SERVICE_HOST']}:{os.environ['KUBERNETES_SERVICE_PORT']}{path}",
        method=method, headers=headers, data=json.dumps(body).encode() if body else None)
    context = ssl.create_default_context(cafile=f"{SA}/ca.crt")
    with urllib.request.urlopen(request, context=context, timeout=30) as response:
        return json.load(response)


def secret_path(name):
    with open(f"{SA}/namespace") as namespace:
        return f"/api/v1/namespaces/{namespace.read()}/secrets/{name}"


def secret_data(name):
    data = api("GET", secret_path(name)).get("data") or {}
    return {key: base64.b64decode(value) for key, value in data.items()}


def secret_patch(name, data):
    api("PATCH", secret_path(name), {"data": {key: base64.b64encode(value).decode() for key, value in data.items()}})


def kubeconfig_patch(data):
    secret_patch(KUBECONFIG_SECRET, data)


def read_files(path):
    """the data of a mounted Secret"""
    files = {}
    for name in os.listdir(path):
        # ..data and the like are of kubelet
        if not name.startswith(".."):
            with open(f"{path}/{name}", "rb") as file:
                files[name] = file.read()
    return files


def node_archive(node):
    """the archive with the files of the node, as _secret-phase-runner.yaml has
    it. node is empty without per-node files"""
    archive = io.BytesIO()
    with tarfile.open(fileobj=archive, mode="w") as target:
        for name in ARCHIVES:
            path = f"{FS}/{name}/{node if name.endswith('-pernode') else name}.tar"
            # a node without files of its own has an empty one
            if not os.path.exists(path) or not os.path.getsize(path):
                continue
            with tarfile.open(path) as source:
                for member in source:
                    file = source.extractfile(member)
                    member.name = f"{name}/{member.name}"
                    target.addfile(member, file)
    data = archive.getvalue()
    # the same files give the same script
    return gzip.compress(data, mtime=0) if COMPRESS_FS == "tgz" else data


def phase_runner_sync():
    """builds the phase-runner scripts into their Secrets"""
    files = read_files(PHASE_RUNNER_TEMPLATE)
    for name, node in json.loads(files["secrets.json"]).items():
        script = (files["template"].replace(b"@NODE_NAME@", node.encode())
                  .replace(b"@ARCHIVE@", base64.b64encode(node_archive(node))))
        if secret_data(name).get("script") != script:
            secret_patch(name, {"script": script})
            print(f"the script of the Secret {name} is built", flush=True)


def openssl(*args, cwd=None):
    """runs openssl, returns its output, shows its errors if it fails"""
    result = subprocess.run(["openssl", *args], capture_output=True, cwd=cwd)
    if result.returncode:
        sys.stderr.write(result.stderr.decode(errors="replace"))
        result.check_returncode()
    return result.stdout


def asn1_time(at):
    """the time in seconds for openssl"""
    return time.strftime("%Y%m%d%H%M%SZ", time.gmtime(at))


def pem_block(pem, kind):
    """the first block of the kind in the PEM text"""
    return re.search(rf"-----BEGIN {kind}-----.*?-----END {kind}-----\n?".encode(), pem, re.DOTALL)[0]


def subject():
    """the subject of the client certificate for openssl"""
    names = [f"O={org}" for org in ORGANIZATIONS] + [f"CN={CLIENT}"]
    return "".join("/" + re.sub(r"([\\/+])", r"\\\1", name) for name in names)


def kubeconfig_build(ca, endpoint):
    """a kubeconfig with a new client certificate, returns the data for the
    Secret"""
    pki = f"{WORK}/pki"
    shutil.rmtree(pki, ignore_errors=True)
    os.makedirs(pki, mode=0o700)
    ca_crt = pem_block(ca["tls.crt"], "CERTIFICATE")
    for name, data in (("ca.crt", ca_crt), ("ca.key", ca["tls.key"]), ("openssl.cnf", OPENSSL_CONFIG),
                       ("index.txt", b""), ("serial", b"%032X\n" % (int.from_bytes(os.urandom(16), "big") >> 1))):
        with open(os.open(f"{pki}/{name}", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as file:
            file.write(data)
    expires = int(time.time()) + seconds(DURATION)
    try:
        # valid since the CA is, as kubeadm does: the clocks of the nodes may differ
        start = openssl("x509", "-in", "ca.crt", "-noout", "-startdate", cwd=pki).decode()
        openssl("req", "-new", "-config", "openssl.cnf", "-newkey", "rsa:2048", "-noenc", "-utf8",
                "-subj", subject(), "-keyout", "client.key", "-out", "client.csr", cwd=pki)
        # -startdate and -enddate of ca work with openssl 3.0, the ones of req need 3.4
        crt = openssl("ca", "-batch", "-config", "openssl.cnf", "-notext",
                      "-startdate", asn1_time(ssl.cert_time_to_seconds(start.strip().removeprefix("notBefore="))),
                      "-enddate", asn1_time(expires),
                      "-in", "client.csr", cwd=pki)
        with open(f"{pki}/client.key", "rb") as file:
            key = file.read()
    finally:
        shutil.rmtree(pki)
    ca_data, crt_data, key_data = (base64.b64encode(pem).decode() for pem in (
        ca_crt, pem_block(crt, "CERTIFICATE"), pem_block(key, "PRIVATE KEY")))
    # the strings of JSON are YAML
    cluster, user, context = (json.dumps(name) for name in (CLUSTER, CLIENT, f"{CLIENT}@{CLUSTER}"))
    kubeconfig = f"""apiVersion: v1
kind: Config
clusters:
- name: {cluster}
  cluster:
    certificate-authority-data: {ca_data}
    server: https://{endpoint}
contexts:
- name: {context}
  context:
    cluster: {cluster}
    user: {user}
current-context: {context}
users:
- name: {user}
  user:
    client-certificate-data: {crt_data}
    client-key-data: {key_data}
"""
    return {"value": kubeconfig.encode(), "expires": str(expires).encode()}


def kubeconfig_fields(kubeconfig):
    """Python has no YAML, the fields kubeconfig_build writes are on one line each"""
    return dict(re.findall(r"^[ -]*(server|[a-z-]+-data): *(\S+)$", kubeconfig.decode(), re.MULTILINE))


def certificates(pem):
    """the certificates of the PEM text without its comments and line breaks"""
    blocks = re.findall(r"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", pem.decode(), re.DOTALL)
    return ["".join(block.split()) for block in blocks]


def kubeconfig_sync(candidates):
    """puts a kubeconfig for the CA and the endpoint of the values to the
    Secret unless it is there (source-hash) and isn't due to renewal
    (expires). Returns the data of the Secret and whether the child has to
    rotate its CA until pass 3 first. candidates keeps the kubeconfig the child
    doesn't accept yet"""
    ca = secret_data(CA_SECRET)
    current = secret_data(KUBECONFIG_SECRET)
    reached = "child-reached" in current
    endpoint = ENDPOINT
    rotating = False
    if reached and os.path.exists(ROTATION_JOB):
        fields = kubeconfig_fields(current["value"])
        old = base64.b64decode(fields["certificate-authority-data"])
        # kubeconfig_build takes the first one
        new = certificates(ca["tls.crt"])[:1]
        if certificates(old) != new:
            if new[0] not in certificates(old):
                both = base64.b64encode(old.rstrip() + b"\n" + ca["tls.crt"])
                value = current["value"].replace(fields["certificate-authority-data"].encode(), both)
                kubeconfig_patch({"value": value})
                print("the CA of the values is added to the kubeconfig, the child rotates its CA", flush=True)
                return {**current, "value": value}, True
            if not rotated_until_pass_3(current):
                return current, True
            rotating = True
            # another endpoint of the values is applied after the rotation
            endpoint = fields["server"].removeprefix("https://")

    source = json.dumps([ca["tls.crt"].decode(), CLUSTER, endpoint, CLIENT, ORGANIZATIONS])
    source_hash = hashlib.sha256(source.encode()).hexdigest()
    if (current.get("source-hash", b"").decode() == source_hash
            and int(current["expires"]) - time.time() > seconds(RENEW_BEFORE)):
        return current, False

    if source_hash not in candidates:
        candidates.clear()
        candidates[source_hash] = {**kubeconfig_build(ca, endpoint), "source-hash": source_hash.encode()}
    data = candidates[source_hash]
    if reached and not accepted(data):
        print("the child doesn't accept the new kubeconfig yet, the current one stays", flush=True)
        return current, rotating
    kubeconfig_patch(data)
    candidates.clear()
    print(f"the kubeconfig is built, the certificate expires {time.ctime(int(data['expires']))}", flush=True)
    return {**current, **data}, False


def accepted(data):
    """whether the child is reachable with the kubeconfig"""
    try:
        Child(data["value"]).request("GET", "/api/v1/nodes", limit=1)
        return True
    except OSError as error:
        print(f"the new kubeconfig: {error}", flush=True)
        return False


def rotated_until_pass_3(current):
    try:
        child = Child(current["value"])
        job = rotation_job(until_pass_3=True)
        return any(completed(item) for item in child.jobs() if item["metadata"]["name"] == job["metadata"]["name"])
    except OSError as error:
        print(f"the job of the rotation: {error}", flush=True)
        return False


def rotation_job(until_pass_3):
    """the job of the CA rotation, or its first part"""
    with open(ROTATION_JOB) as file:
        job = json.load(file)
    # a finished job tells that the values are rotated
    del job["spec"]["ttlSecondsAfterFinished"]
    if until_pass_3:
        job["metadata"]["name"] += "-1"
        job["spec"]["template"]["spec"]["containers"][0]["command"].append("until-pass-3")
    return job


def completed(job):
    """whether the job is complete, a failed one is printed"""
    conditions = [condition["type"] for condition in (job.get("status") or {}).get("conditions") or []
                  if condition["status"] == "True"]
    if "Failed" in conditions:
        print(f"the job {job['metadata']['name']} of the child failed, see its log. Delete it to go on", flush=True)
    return "Complete" in conditions


class Child:
    """the API of the child, with the kubeconfig of kubeconfig_build"""

    def __init__(self, kubeconfig):
        fields = kubeconfig_fields(kubeconfig)
        self.server = fields["server"]
        ca = base64.b64decode(fields["certificate-authority-data"]).decode()
        self.context = ssl.create_default_context(cadata=ca)
        path = f"{WORK}/client.pem"
        with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as file:
            for name in ("client-certificate-data", "client-key-data"):
                file.write(base64.b64decode(fields[name]) + b"\n")
        self.context.load_cert_chain(path)
        os.remove(path)
        self.resources = {}

    def request(self, method, path, body=None, **query):
        headers = {"Accept": "application/json"}
        if body:
            # the server-side apply, JSON is YAML
            headers["Content-Type"] = "application/apply-patch+yaml"
        request = urllib.request.Request(
            f"{self.server}{path}?{urllib.parse.urlencode(query)}", method=method, headers=headers,
            data=json.dumps(body).encode() if body else None)
        with urllib.request.urlopen(request, context=self.context, timeout=30) as response:
            return json.load(response)

    def path(self, version, kind, namespace=None):
        """the path of the objects of the kind, in all the namespaces without one"""
        base = f"/api/{version}" if version == "v1" else f"/apis/{version}"
        if version not in self.resources:
            self.resources[version] = {
                resource["kind"]: resource for resource in self.request("GET", base)["resources"]
                if "/" not in resource["name"]}
        resource = self.resources[version][kind]
        if namespace and resource["namespaced"]:
            base += f"/namespaces/{namespace}"
        return f"{base}/{resource['name']}"

    def item_path(self, item):
        meta = item["metadata"]
        path = self.path(item["apiVersion"], item["kind"], meta.get("namespace", CHILD_NAMESPACE))
        return f"{path}/{meta['name']}"

    def helm_release(self, item):
        """the Helm release the object of the child belongs to, None without one"""
        try:
            meta = self.request("GET", self.item_path(item))["metadata"]
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return None
            raise
        return (meta.get("annotations") or {}).get("meta.helm.sh/release-name")

    def apply(self, item):
        """server-side apply, returns the object of the child"""
        meta = item["metadata"]
        meta["labels"] = {**(meta.get("labels") or {}), MANAGER_LABEL: FULLNAME}
        return self.request("PATCH", self.item_path(item), item, fieldManager=MANAGER_LABEL, force="true")

    def managed(self, version, kind):
        """the objects of the manager"""
        return self.request("GET", self.path(version, kind), labelSelector=f"{MANAGER_LABEL}={FULLNAME}")["items"]

    def jobs(self):
        return self.managed("batch/v1", "Job")

    def delete(self, version, kind, item):
        meta = item["metadata"]
        if "deletionTimestamp" not in meta:
            path = self.path(version, kind, meta.get("namespace"))
            self.request("DELETE", f"{path}/{meta['name']}", propagationPolicy="Background")
            print(f"{kind} {meta['name']} is deleted", flush=True)

    def prune(self, kept):
        """deletes the objects of the manager whose uids aren't in kept"""
        for version, kind in sorted(PRUNED_KINDS):
            for item in self.managed(version, kind):
                if item["metadata"]["uid"] not in kept:
                    self.delete(version, kind, item)

    def rotate(self, until_pass_3):
        """starts the job of the CA rotation unless it is there, returns it.
        The one of other values or of the other part goes first: one at a
        time, the new one goes on from its state in the child"""
        job = rotation_job(until_pass_3)
        found = {item["metadata"]["name"]: item for item in self.jobs()}
        current = found.pop(job["metadata"]["name"], None)
        for item in found.values():
            self.delete("batch/v1", "Job", item)
        if not current:
            current = self.apply(job)
            print(f"the job {job['metadata']['name']} is started in the child", flush=True)
        return current


def rolled_out(daemonset):
    """all the pods of the DaemonSet are up to date and available"""
    status = daemonset.get("status") or {}
    desired = status.get("desiredNumberScheduled", 0)
    updated, available = status.get("updatedNumberScheduled", 0), status.get("numberAvailable", 0)
    done = (status.get("observedGeneration") == daemonset["metadata"]["generation"]
            and updated == desired and available == desired)
    if not done:
        print(f"{daemonset['metadata']['name']}: {updated} of {desired} updated, {available} available", flush=True)
    return done


def child_items():
    """the objects for the child: the Secrets with the archives, then the
    manifests. None without manifests.secret_child_manifests"""
    if not os.path.exists(MANIFESTS):
        return []
    with open(MANIFESTS) as file:
        manifests = json.load(file)["items"]
    return [{"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
             "metadata": {"name": f"{FULLNAME}-fs-{name}"},
             "data": {key: base64.b64encode(value).decode() for key, value in read_files(f"{FS}/{name}").items()}}
            for name in ARCHIVES if os.path.exists(f"{FS}/{name}")] + manifests


def child_sync(items, current, until_pass_3):
    """applies the items to the child and runs the job of the CA rotation,
    its first part if until_pass_3, returns whether the manager is ready.
    current is the data of the kubeconfig Secret, its key child-reached tells a
    child that is down from one that doesn't exist yet"""
    if not items:
        return True
    try:
        child = Child(current["value"])
        child.request("GET", "/version")
        if "child-reached" not in current:
            kubeconfig_patch({"child-reached": b"true"})
        for item in items:
            release = child.helm_release(item)
            if release:
                print(f"{item['kind']} {item['metadata']['name']} of the child belongs to the Helm release {release}, "
                      "nothing is applied. Uninstall that release, or set manifests.secret_child_manifests to false "
                      "here", flush=True)
                return False
        applied = [child.apply(item) for item in items]
        # no generator: all the DaemonSets are printed
        ready = all([rolled_out(item) for item in applied if item["kind"] == "DaemonSet"])
        if os.path.exists(ROTATION_JOB):
            # the anchors wait for it if the CAs change
            job = child.rotate(until_pass_3)
            applied.append(job)
            ready = completed(job) and ready and not until_pass_3
        # the old pods may still need the objects that are gone
        if ready:
            child.prune({item["metadata"]["uid"] for item in applied})
        return ready
    except urllib.error.HTTPError as error:
        print(f"the child: {error.url}: {error.code} {error.read().decode(errors='replace')}", flush=True)
        return False
    except OSError as error:
        print(f"the child isn't reachable: {error}", flush=True)
        # an API with a certificate of another CA: the child exists
        if isinstance(getattr(error, "reason", None), ssl.SSLCertVerificationError):
            return False
        return "child-reached" not in current


def set_ready(ready):
    path = f"{WORK}/ready"
    if ready != os.path.exists(path):
        print("ready" if ready else "not ready", flush=True)
    if ready:
        open(path, "w").close()
    elif os.path.exists(path):
        os.remove(path)


def main():
    # the process 1 of a container ignores it by default
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    if seconds(RENEW_BEFORE) >= seconds(DURATION):
        raise ValueError(f"admin_credentials.renew_before {RENEW_BEFORE} isn't less than its duration {DURATION}")
    os.makedirs(WORK, exist_ok=True)
    # the emptyDir outlives a restart of the container
    set_ready(False)
    if os.path.exists(PHASE_RUNNER_TEMPLATE):
        phase_runner_sync()
    # read once: new files restart the pod, and it never mixes them with the old
    items = child_items()
    candidates = {}
    while True:
        set_ready(not KEEPS_KUBECONFIG or child_sync(items, *kubeconfig_sync(candidates)))
        time.sleep(PERIOD)


if __name__ == "__main__":
    main()
