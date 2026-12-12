#!/bin/bash
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Adapted from openstack-helm tools/chart_publish_plan.sh.

set -euo pipefail

if [[ $# -lt 1 ]]; then
    {
        echo "Usage: $0 <base_version> [index_file]"
        echo "  <base_version> - The base version passed to chart_version.sh."
        echo "  <index_file> - An existing Helm repo index. Charts whose version is"
        echo "                 already in it are left out of the plan. When omitted"
        echo "                 every chart is planned."
        echo
        echo "Prints one '<chart> <version>' line per published chart (the ones"
        echo "tools/relnotes.py lists) which still needs to be built and published."
    } >&2
    exit 1
fi

BASE_VERSION=$1
INDEX_FILE=${2:-}

cd "$(dirname "$0")/.."

if [[ -n "$INDEX_FILE" && ! -r "$INDEX_FILE" ]]; then
    echo "Index ${INDEX_FILE} is not readable" >&2
    exit 1
fi

for chart in $(python3 tools/relnotes.py); do
    version=$(tools/chart_version.sh "charts/${chart}" "$BASE_VERSION")

    # Compare on <major>.<minor>.<patch> and ignore the +<commit_sha> build
    # metadata. The patch component already identifies the chart's content, and
    # semver gives no precedence to build metadata, so publishing a second
    # package which differs only there would leave the repo with two entries
    # helm considers to be the same version.
    if [[ -n "$INDEX_FILE" ]] &&
        grep -qF "/${chart}-${version%%+*}+" "$INDEX_FILE"; then
        continue
    fi

    echo "${chart} ${version}"
done
