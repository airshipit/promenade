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
"""Write the ``artifacthub.io/changes`` annotation into a chart's Chart.yaml.

Run during the chart build, before ``helm package``, so the annotation ships
in the tarball without ever being committed to git. Artifact Hub stitches the
annotations of every published version together into one changelog, so each
build only carries the notes belonging to the version being built: everything
since the previous commit that touched the chart.

Notes come from ``Changelog:`` trailers in commit messages (or Conventional
Commits subjects), routed to charts by the ``Charts:`` trailer or, failing
that, by the chart directories the commit touched. Adapted from openstack-helm
tools/chart_annotations.py, without its legacy reno notes.
"""

import argparse
import os
import sys

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import relnotes  # noqa: E402

ANNOTATION_KEY = "artifacthub.io/changes"

# Indent of the keys inside the top-level annotations mapping.
ANNOTATION_INDENT = 2


class _Dumper(yaml.SafeDumper):
    """Emit multi-line descriptions as literal blocks rather than as one
    double-quoted line full of \\n escapes, and indent nested sequences."""

    def increase_indent(self, flow=False, indentless=False):
        return super(_Dumper, self).increase_indent(flow, False)


def _represent_str(dumper, data):
    if "\n" in data:
        return dumper.represent_scalar("tag:yaml.org,2002:str", data, style="|")
    return dumper.represent_scalar("tag:yaml.org,2002:str", data)


_Dumper.add_representer(str, _represent_str)


def build_range(chart, base_version, repo="."):
    """The commit range covered by the version currently being built.

    A version is bounded by the commits which produce it, the ones
    tools/chart_version.sh counts: the newest is this version's change and the
    one before it published the previous version. Consecutive versions
    therefore partition the history and every note is published exactly once.

    Returns None when the chart has not moved since the base tag, and so has
    nothing new to say. A commit routed to this chart without touching it -- a
    ``Charts: all`` change, say -- does not bump the version and is carried by
    the next version of the chart, the first one that can hold it.

    The boundaries are taken along the first parent, which is to say from the
    commits on the branch itself rather than from the ones Gerrit merged into
    it. A range is resolved by ancestry, so a boundary sitting on a side
    branch reaches back past every change merged from a different one, and the
    windows of two consecutive versions then overlap (openstack-helm published
    the same notes in two consecutive versions that way).
    """
    if relnotes.tag_exists(base_version, repo=repo):
        spec = "%s..HEAD" % base_version
        floor = base_version
    else:
        spec = "HEAD"
        floor = None

    shas = relnotes.git(
        "log", "--first-parent", "--format=%H", spec, "--",
        relnotes.chart_path_in_repo(chart), repo=repo
    ).split()
    if not shas:
        return None

    lower = shas[1] if len(shas) > 1 else floor
    return "%s..%s" % (lower, shas[0]) if lower else shas[0]


def collect(chart, all_charts, rev_range, repo="."):
    """Every release note belonging to a chart within a commit range.

    The messages of the range are read in one git call, because a process per
    commit costs minutes over the whole history. A commit with no release note
    trailer never runs ``git interpret-trailers``.
    """
    entries = []
    for sha, message in relnotes.messages_in_range(rev_range, repo=repo):
        trailers, charts_spec, change_id, _ = relnotes.release_notes_of(message)
        links = relnotes.gerrit_links(change_id)

        targets = None
        for kind, description in trailers:
            if kind not in relnotes.KINDS or not description:
                # Rejected by the commit message check; ignored here so that a
                # single malformed commit cannot break every later build.
                continue
            if targets is None:
                targets = relnotes.target_charts(
                    sha, charts_spec, all_charts, repo=repo
                )
            if chart in targets:
                entries.append(
                    relnotes.Entry(kind, description, links, source="trailer")
                )

    seen = set()
    unique = []
    for entry in entries:
        if entry.key() not in seen:
            seen.add(entry.key())
            unique.append(entry)

    return unique


def render(entries):
    """Render entries as the YAML document the annotation carries."""
    payload = []
    for entry in entries:
        item = {"kind": entry.kind, "description": _clean(entry.description)}
        if entry.links:
            item["links"] = [{"name": name, "url": url} for name, url in entry.links]
        payload.append(item)

    return yaml.dump(
        payload,
        Dumper=_Dumper,
        default_flow_style=False,
        sort_keys=False,
        width=1000000,
        allow_unicode=True,
    )


def _clean(text):
    """Strip trailing whitespace so literal blocks stay representable."""
    return "\n".join(line.rstrip() for line in text.strip().splitlines())


def _annotation_block(key, value):
    lines = ["%s%s: |" % (" " * ANNOTATION_INDENT, key)]
    for line in value.rstrip("\n").splitlines():
        lines.append(" " * (ANNOTATION_INDENT + 2) + line if line.strip() else "")
    return lines


def _drop_key(body, key):
    """Remove ``key`` and its nested lines from an annotations block body."""
    base = None
    for line in body:
        if line.strip():
            base = len(line) - len(line.lstrip())
            break
    if base is None:
        return body

    kept = []
    skipping = False
    for line in body:
        stripped = line.strip()
        indent = len(line) - len(line.lstrip())
        if skipping:
            if not stripped or indent > base:
                continue
            skipping = False
        if indent == base and stripped.split(":", 1)[0].strip("\"'") == key:
            skipping = True
            continue
        kept.append(line)
    return kept


def upsert_annotation(text, key, value):
    """Insert or replace ``key`` in the top-level ``annotations`` mapping.

    Edits the file as text rather than round-tripping it through a YAML
    parser, so the licence header, comments and layout of Chart.yaml survive
    untouched.
    """
    lines = text.splitlines()
    block = _annotation_block(key, value)

    start = next(
        (i for i, line in enumerate(lines) if line.startswith("annotations:")), None
    )

    if start is not None:
        end = start + 1
        while end < len(lines) and (
            not lines[end].strip() or lines[end][:1] in (" ", "\t")
        ):
            end += 1
        body = lines[start + 1:end]
        while body and not body[-1].strip():
            body.pop()
        body = _drop_key(body, key)
        merged = [lines[start]] + body + block
        return "\n".join(lines[:start] + merged + lines[end:]) + "\n"

    # No annotations mapping yet: add one before the document end marker.
    insert_at = len(lines)
    for i in range(len(lines) - 1, -1, -1):
        if lines[i].strip() == "...":
            insert_at = i
            break
        if lines[i].strip():
            break

    addition = [""] + ["annotations:"] + block
    return "\n".join(lines[:insert_at] + addition + lines[insert_at:]) + "\n"


def verify(text, key, value, path):
    """Fail loudly rather than package a chart with a mangled Chart.yaml."""
    try:
        data = yaml.safe_load(text)
    except yaml.YAMLError as err:
        raise SystemExit("%s: annotation left the file unparsable: %s" % (path, err))

    if not isinstance(data, dict):
        raise SystemExit("%s: is not a YAML mapping after annotating" % path)

    written = (data.get("annotations") or {}).get(key)
    if written is None:
        raise SystemExit("%s: annotation %s was not written" % (path, key))

    if yaml.safe_load(written) != yaml.safe_load(value):
        raise SystemExit("%s: annotation %s did not round-trip" % (path, key))


def annotate(chart, base_version, repo=".", dry_run=False, all_charts=None):
    all_charts = all_charts or relnotes.discover_charts(repo)
    rev_range = build_range(chart, base_version, repo=repo)

    if rev_range is None:
        print("%s: unchanged since %s, no release notes" % (chart, base_version))
        return 0

    entries = collect(chart, all_charts, rev_range, repo=repo)

    if not entries:
        print("%s: no release notes in %s" % (chart, rev_range))
        return 0

    value = render(entries)
    if dry_run:
        print("%s: %d release note(s) in %s" % (chart, len(entries), rev_range))
        print(value)
        return len(entries)

    path = os.path.join(repo, relnotes.chart_path_in_repo(chart), "Chart.yaml")
    with open(path) as handle:
        original = handle.read()

    updated = upsert_annotation(original, ANNOTATION_KEY, value)
    verify(updated, ANNOTATION_KEY, value, path)

    with open(path, "w") as handle:
        handle.write(updated)

    print("%s: wrote %d release note(s) from %s" % (chart, len(entries), rev_range))
    return len(entries)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--charts", nargs="+", required=True, help="Charts to annotate"
    )
    parser.add_argument(
        "--base-version",
        required=True,
        help="Tag the current series started from, for example 2026.2.0",
    )
    parser.add_argument("--repo", default=".", help="Repository root")
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the annotation instead of writing Chart.yaml",
    )
    args = parser.parse_args()

    all_charts = relnotes.discover_charts(args.repo)
    for chart in args.charts:
        if chart not in all_charts:
            raise SystemExit("unknown chart: %s" % chart)
        annotate(
            chart,
            args.base_version,
            repo=args.repo,
            dry_run=args.dry_run,
            all_charts=all_charts,
        )


if __name__ == "__main__":
    main()
