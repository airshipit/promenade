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
"""Shared helpers for turning git history into chart release notes.

Release notes are written as ``Changelog:`` git trailers in commit messages,
or come from a Conventional Commits subject. Adapted from openstack-helm
tools/relnotes.py, without its legacy reno notes.

This module deliberately depends on nothing outside the standard library so
that the commit message check can run on a bare node. Anything needing PyYAML
lives in ``chart_annotations.py``.

Run as a script, it prints the published charts, one per line.
"""

import os
import re
import subprocess

# The charts are directories under charts/, the published ones are listed
# here. Only those get versions and release notes, the commit message check
# ignores the others.
CHARTS_DIR = "charts"
PUBLISHED_CHARTS = ("kubeadm",)

# The change kinds Artifact Hub understands.
KINDS = ("added", "changed", "deprecated", "removed", "fixed", "security")

# Pseudo kind used to state that a commit deliberately has no release note.
SKIP = "skip"

GERRIT_QUERY_URL = "https://review.opendev.org/q/"

CHANGELOG_TRAILER = "changelog"
CHARTS_TRAILER = "charts"


class Entry(object):
    """A single release note destined for one chart."""

    def __init__(self, kind, description, links=None, source=None):
        self.kind = kind
        self.description = description
        self.links = links or []
        self.source = source

    def key(self):
        return (self.kind, self.description)

    def __repr__(self):
        return "Entry(%r, %r)" % (self.kind, self.description)


def git(*args, **kwargs):
    """Run a git command and return its stdout."""
    repo = kwargs.pop("repo", ".")
    return subprocess.run(
        ["git"] + list(args),
        cwd=repo,
        check=True,
        capture_output=True,
        text=True,
    ).stdout


def chart_path_in_repo(chart):
    """The directory of a chart, relative to the repository root."""
    return CHARTS_DIR + "/" + chart


def discover_charts(repo="."):
    """The published charts present in the repository."""
    return sorted(
        name
        for name in PUBLISHED_CHARTS
        if os.path.isfile(os.path.join(repo, chart_path_in_repo(name), "Chart.yaml"))
    )


def tag_exists(tag, repo="."):
    return subprocess.run(
        ["git", "show-ref", "--tags", tag, "--quiet"],
        cwd=repo,
    ).returncode == 0


def commits_in_range(rev_range, repo="."):
    """Commits in ``rev_range``, newest first, merges excluded.

    Gerrit merges a change as a merge commit whose message is a copy of the
    change subject, so including them would duplicate every entry.
    """
    return git("log", "--no-merges", "--format=%H", rev_range, repo=repo).split()


# Record and field separators for the batched git log reads below. Both are
# ASCII control characters a commit message will not contain.
RS = "\x1e"
FS = "\x1f"


def messages_in_range(rev_range, repo="."):
    """``[(sha, message)]`` for the range, newest first, in one git call.

    Asking git for each message separately costs a process per commit, which
    over the whole history is minutes rather than seconds.
    """
    out = git(
        "log", "--no-merges", "--format=%x1e%H%x1f%B", rev_range, repo=repo
    )
    records = []
    for chunk in out.split(RS):
        if not chunk.strip():
            continue
        sha, _, message = chunk.partition(FS)
        records.append((sha.strip(), message))
    return records


def commit_message(sha, repo="."):
    return git("show", "-s", "--format=%B", sha, repo=repo)


def commit_files(sha, repo="."):
    """Paths touched by a single commit."""
    out = git("diff-tree", "--no-commit-id", "--name-only", "-r", sha, repo=repo)
    return [line for line in out.splitlines() if line]


def parse_trailers(message):
    """Return ``[(key, value)]`` for the trailers of a commit message.

    ``git interpret-trailers`` is authoritative here: it only recognises the
    final paragraph of the message, which is the same rule Gerrit applies to
    Change-Id. Using it means the check job validates exactly what the build
    later collects.
    """
    out = subprocess.run(
        ["git", "interpret-trailers", "--parse"],
        input=message,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    trailers = []
    for line in out.splitlines():
        key, sep, value = line.partition(":")
        if sep:
            trailers.append((key.strip(), value.strip()))
    return trailers


def subject_of(message):
    lines = [line for line in message.strip().splitlines()]
    return lines[0].strip() if lines else ""


CHANGE_ID_RE = re.compile(r"^Change-Id:[ \t]*(I[0-9a-f]+)[ \t]*$", re.M)

# A message that never writes the word cannot carry the trailer, whatever git
# would make of its last paragraph. Checking that first keeps the build from
# spawning git interpret-trailers once per commit, which is the difference
# between seconds and minutes over the whole history.
MENTIONS_RE = re.compile(
    r"^[ \t]*(%s|%s)[ \t]*:" % (CHANGELOG_TRAILER, CHARTS_TRAILER), re.I | re.M
)


# A Conventional Commits subject already says what kind of change it is, so a
# commit written that way needs no Changelog: trailer to repeat it.
CONVENTIONAL_KINDS = {
    "feat": "added",
    "fix": "fixed",
    "refactor": "changed",
    "perf": "changed",
    "revert": "changed",
}

# Types that describe work with nothing to tell a deployer. Recognised so that
# such a commit passes the check without a trailer, but producing no note.
CONVENTIONAL_SILENT = frozenset(
    ["build", "chore", "ci", "docs", "style", "test", "tests"]
)

CONVENTIONAL_RE = re.compile(
    r"^(?P<type>[a-z]+)"
    r"(?:\((?P<scope>[^)]*)\))?"
    r"(?P<breaking>!)?"
    r":[ \t]+(?P<description>.+)$"
)


def _conventional(subject):
    """Parse a Conventional Commits subject, or None if it is not one.

    Only the types above are recognised. That matters because this repository
    also writes "kubeadm: fix the probe" or "No-Pivot: ...", which have the
    same shape, and a component name is not a change kind.
    """
    match = CONVENTIONAL_RE.match(subject.strip())
    if not match:
        return None

    kind = match.group("type").lower()
    if kind not in CONVENTIONAL_KINDS and kind not in CONVENTIONAL_SILENT:
        return None

    description = match.group("description").strip()
    if not description:
        return None
    if match.group("breaking"):
        # Artifact Hub has no breaking kind, and a breaking change is a
        # change whatever the type says.
        return "changed", description
    if kind in CONVENTIONAL_SILENT:
        return SKIP, description
    return CONVENTIONAL_KINDS[kind], description


def note_subject(message):
    """The commit subject as a release note should read it.

    A Conventional Commits prefix names the kind, which the annotation
    already carries in its own field, so "fix(kubeadm): sized the job" is a
    note that reads "sized the job".
    """
    subject = subject_of(message)
    conventional = _conventional(subject)
    return conventional[1] if conventional else subject


def parse_changelog_trailers(message):
    """Pull the release note trailers out of a commit message.

    Returns ``(entries, charts_spec, change_id)`` where entries is a list of
    ``(kind, description)`` pairs. A ``Changelog:`` trailer carrying only a
    kind takes the commit subject as its description.
    """
    match = CHANGE_ID_RE.search(message)
    change_id = match.group(1) if match else None

    if not MENTIONS_RE.search(message):
        return [], None, change_id

    subject = note_subject(message)
    entries = []
    charts_spec = None

    for key, value in parse_trailers(message):
        lowered = key.lower()
        if lowered == CHANGELOG_TRAILER:
            kind, _, description = value.partition(":")
            entries.append((kind.strip().lower(), description.strip() or subject))
        elif lowered == CHARTS_TRAILER:
            charts_spec = value if charts_spec is None else charts_spec + "," + value

    return entries, charts_spec, change_id


def release_notes_of(message):
    """Every release note a commit message declares.

    Returns ``(entries, charts_spec, change_id, inferred)``. ``inferred`` says
    the entries came from the subject rather than from a trailer, which the
    check treats more leniently: an author who wrote a trailer meant it to
    reach a chart, while a conventional subject is just how they write
    subjects.

    Both the build and the check go through here, so what the check validates
    is what the build later collects.
    """
    entries, charts_spec, change_id = parse_changelog_trailers(message)
    if entries:
        return entries, charts_spec, change_id, False

    guess = _conventional(subject_of(message))
    if guess:
        return [guess], charts_spec, change_id, True

    return [], charts_spec, change_id, False


def split_charts_spec(spec):
    """Split a ``Charts:`` trailer value into names."""
    return [name for name in re.split(r"[,\s]+", spec.strip()) if name]


def charts_from_files(files, all_charts):
    """Charts whose directory a commit touched."""
    charts = set()
    for path in files:
        parts = path.split("/", 2)
        if len(parts) > 2 and parts[0] == CHARTS_DIR and parts[1] in all_charts:
            charts.add(parts[1])
    return charts


def target_charts(sha, charts_spec, all_charts, repo="."):
    """Charts a commit's release note belongs to.

    Without a ``Charts:`` trailer the charts are inferred from the diff, so a
    commit touching only tools, playbooks or docs reaches no chart at all.
    """
    if charts_spec is None:
        return charts_from_files(commit_files(sha, repo=repo), all_charts)

    names = split_charts_spec(charts_spec)
    lowered = {name.lower() for name in names}
    if "all" in lowered:
        return set(all_charts)
    if "none" in lowered:
        return set()
    return set(names)


def gerrit_links(change_id):
    if not change_id:
        return []
    return [("Gerrit change", GERRIT_QUERY_URL + change_id)]


if __name__ == "__main__":
    print("\n".join(discover_charts()))
