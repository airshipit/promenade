{{- $envAll := . -}}
{{- $fullname := include "kubeadm.fullname" $envAll -}}
{{- $admin := $envAll.Values.admin_credentials -}}
{{- $version := ($envAll.Values.cluster_config).kubernetesVersion | default "" -}}
{{- if not $version -}}
{{- fail "manifests.deployment_secrets_builder needs cluster_config.kubernetesVersion: the kubeadm of that version issues the certificate" -}}
{{- end -}}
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

# The secrets builder (manifests.deployment_secrets_builder): on a parent
# cluster, builds the kubeconfig of the cluster into the key value of the
# Secret <fullname>-kubeconfig with an admin client certificate issued with
# the CA <fullname>-ca (admin_credentials), again before it expires and when
# the CA or the endpoint change. The kubeadm of the cluster issues it, the
# rest is the standard library of Python: no client of Kubernetes. Exits on
# errors, the restarts of the container retry; ready after the first pass.

import base64
import hashlib
import json
import os
import platform
import re
import ssl
import subprocess
import time
import urllib.request

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
WORK = "/tmp/build-secrets"
PERIOD = 60

CA_SECRET = {{ printf "%s-ca" $fullname | toJson }}
KUBECONFIG_SECRET = {{ printf "%s-kubeconfig" $fullname | toJson }}
VERSION = {{ $version | toJson }}
CLUSTER = {{ $envAll.Values.kubeconfig.clusterName | toJson }}
ENDPOINT = {{ $envAll.Values.kubeconfig.controlPlaneEndpoint | toJson }}
CLIENT = {{ $admin.common_name | toJson }}
ORGANIZATIONS = {{ $admin.organizations | toJson }}
DURATION = {{ $admin.duration | toJson }}
RENEW_BEFORE = {{ $admin.renew_before | toJson }}
# binaries.kubernetes.url, ${arch} and ${name} are substituted here
KUBEADM_URL = {{ tpl $envAll.Values.binaries.kubernetes.url $envAll | toJson }}
KUBEADM_SHA256 = {{ get ($envAll.Values.binaries.kubernetes.sha256 | default dict) "kubeadm" | default "" | toJson }}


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


def download_kubeadm():
    """the kubeadm of the cluster for the architecture of the node"""
    arch = {"x86_64": "amd64", "aarch64": "arm64"}.get(platform.machine(), platform.machine())
    url = KUBEADM_URL.replace("${arch}", arch).replace("${name}", "kubeadm")
    sha256 = KUBEADM_SHA256
    if not sha256:
        with urllib.request.urlopen(f"{url}.sha256", timeout=60) as response:
            sha256 = response.read().decode().split()[0]
    with urllib.request.urlopen(url, timeout=300) as response:
        binary = response.read()
    if hashlib.sha256(binary).hexdigest() != sha256:
        raise ValueError(f"the sha256 of {url} isn't {sha256}")
    path = f"{WORK}/kubeadm"
    with open(path, "wb") as file:
        file.write(binary)
    os.chmod(path, 0o755)
    print(f"kubeadm is downloaded from {url}", flush=True)
    return path


def kubeconfig_sync(kubeadm):
    """builds the kubeconfig unless the one in the Secret is for the current
    CA and endpoint (source-hash) and isn't due to renewal (expires)"""
    ca = secret_data(CA_SECRET)
    current = secret_data(KUBECONFIG_SECRET)
    source = json.dumps([ca["tls.crt"].decode(), CLUSTER, ENDPOINT, CLIENT, ORGANIZATIONS])
    source_hash = hashlib.sha256(source.encode()).hexdigest()
    expires = int(current.get("expires", b"0"))
    if (current.get("source-hash", b"").decode() == source_hash
            and expires - time.time() > seconds(RENEW_BEFORE)):
        return

    pki = f"{WORK}/pki"
    os.makedirs(pki, mode=0o700, exist_ok=True)
    for name, key in (("ca.crt", "tls.crt"), ("ca.key", "tls.key")):
        with open(os.open(f"{pki}/{name}", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as file:
            file.write(ca[key])
    with open(f"{WORK}/config.yaml", "w") as config:
        config.write(f"""apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: {VERSION}
clusterName: {CLUSTER}
controlPlaneEndpoint: {ENDPOINT}
certificatesDir: {pki}
""")
    issued = time.time()
    try:
        kubeconfig = subprocess.run(
            [kubeadm, "kubeconfig", "user", "--config", f"{WORK}/config.yaml", "--client-name", CLIENT,
             f"--validity-period={DURATION}"] + [f"--org={org}" for org in ORGANIZATIONS],
            check=True, stdout=subprocess.PIPE).stdout
    finally:
        os.remove(f"{pki}/ca.key")

    expires = int(issued + seconds(DURATION))
    data = {"value": kubeconfig, "source-hash": source_hash.encode(), "expires": str(expires).encode()}
    api("PATCH", secret_path(KUBECONFIG_SECRET),
        {"data": {key: base64.b64encode(value).decode() for key, value in data.items()}})
    print(f"the kubeconfig is built, the certificate expires {time.ctime(expires)}", flush=True)


def main():
    if seconds(RENEW_BEFORE) >= seconds(DURATION):
        raise ValueError(f"admin_credentials.renew_before {RENEW_BEFORE} isn't less than its duration {DURATION}")
    os.makedirs(WORK, exist_ok=True)
    # the emptyDir outlives a restart of the container
    if os.path.exists(f"{WORK}/ready"):
        os.remove(f"{WORK}/ready")
    kubeadm = download_kubeadm()
    while True:
        kubeconfig_sync(kubeadm)
        open(f"{WORK}/ready", "w").close()
        time.sleep(PERIOD)


if __name__ == "__main__":
    main()
