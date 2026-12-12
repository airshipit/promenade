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

# Adapted from openstack-helm tools/chart_version.sh.

set -euo pipefail

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <chart_dir> <base_version>"
    echo "  <chart_dir> - The chart directory, for example charts/kubeadm."
    echo "  <base_version> - The base version must be <major>.<minor>.<patch>"
    echo "                   For example 2026.2.0"
    echo "                   Will be modified to 2026.2.<patch>+<commit_sha>"
    echo "                   where <patch> is the number of commits which"
    echo "                   touched the chart since the tag equal to"
    echo "                   <base_version> and <commit_sha> is the last of"
    echo "                   those commits. If no such tag exists, <patch>"
    echo "                   will be taken from <base_version>."
    exit 1
fi

CHART_DIR=${1%/}
BASE_VERSION=$2
MAJOR=$(echo "$BASE_VERSION" | cut -d. -f1)
MINOR=$(echo "$BASE_VERSION" | cut -d. -f2)
PATCH=$(echo "$BASE_VERSION" | cut -d. -f3)

if git show-ref --tags "$BASE_VERSION" --quiet; then
    # if there is tag $BASE_VERSION, then we count the number of commits since
    # the tag which touched the chart
    PATCH=$(git log --oneline "${BASE_VERSION}.." -- "$CHART_DIR" | wc -l | xargs)
fi

COMMIT_SHA=$(git log -1 --abbrev=9 --format=%h -- "$CHART_DIR")
: "${COMMIT_SHA:?no commit touching ${CHART_DIR} found}"

echo "${MAJOR}.${MINOR}.${PATCH}+${COMMIT_SHA}"
