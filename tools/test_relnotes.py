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
"""Unit tests for the release note tooling, adapted from openstack-helm.

    python3 -m unittest discover -s tools -p 'test_*.py'
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import chart_annotations  # noqa: E402
import check_commit_message  # noqa: E402
import relnotes  # noqa: E402

CHARTS = ["kubeadm"]


class GitRepoTest(unittest.TestCase):
    """A scratch repository with a published chart and an unpublished one."""

    def git(self, *args):
        subprocess.run(["git"] + list(args), cwd=self.repo, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def touch(self, chart, name, message):
        with open(os.path.join(self.repo, "charts", chart, name), "w") as fh:
            fh.write(message + "\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return subprocess.run(["git", "rev-parse", "HEAD"], cwd=self.repo,
                              capture_output=True, text=True).stdout.strip()

    def setUp(self):
        self.repo = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.repo)
        for chart in ("kubeadm", "haproxy"):
            os.makedirs(os.path.join(self.repo, "charts", chart))
            with open(os.path.join(self.repo, "charts", chart, "Chart.yaml"),
                      "w") as fh:
                fh.write("name: %s\nversion: 0.1.0\n" % chart)
        self.git("init", "-q", "-b", "master")
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "T")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "base")


class PublishedChartsTest(GitRepoTest):
    def test_only_the_published_charts_are_discovered(self):
        self.assertEqual(relnotes.discover_charts(self.repo), ["kubeadm"])

    def check(self, chart, message):
        sha = self.touch(chart, "values.yaml", message)
        return check_commit_message.check(
            relnotes.commit_message(sha, repo=self.repo), sha,
            relnotes.discover_charts(self.repo), repo=self.repo,
        )

    def test_a_published_chart_needs_a_release_note(self):
        self.assertTrue(self.check("kubeadm", "kubeadm: tune the probe"))

    def test_a_trailer_satisfies_the_check(self):
        self.assertEqual(
            self.check("kubeadm", "kubeadm: tune the probe\n\nChangelog: fixed"),
            [],
        )

    def test_an_unpublished_chart_needs_none(self):
        self.assertEqual(self.check("haproxy", "haproxy: tune the probe"), [])

    def test_an_unpublished_chart_cannot_be_named(self):
        errors = self.check(
            "kubeadm",
            "kubeadm: tune the probe\n\nChangelog: fixed\nCharts: haproxy",
        )
        self.assertTrue(any("not a published chart" in e for e in errors))


class TrailerTest(unittest.TestCase):
    def test_kind_only_takes_the_subject(self):
        message = "kubeadm: fix the probe\n\nBody.\n\nChangelog: fixed\n"
        entries, charts, change_id = relnotes.parse_changelog_trailers(message)
        self.assertEqual(entries, [("fixed", "kubeadm: fix the probe")])
        self.assertIsNone(charts)
        self.assertIsNone(change_id)

    def test_explicit_description(self):
        message = "subject\n\nChangelog: added: A brand new knob\n"
        entries, _, _ = relnotes.parse_changelog_trailers(message)
        self.assertEqual(entries, [("added", "A brand new knob")])

    def test_several_entries_and_metadata(self):
        message = (
            "subject\n"
            "\n"
            "Body.\n"
            "\n"
            "Changelog: added: One\n"
            "Changelog: fixed: Two\n"
            "Charts: kubeadm\n"
            "Change-Id: I0123456789abcdef\n"
        )
        entries, charts, change_id = relnotes.parse_changelog_trailers(message)
        self.assertEqual(entries, [("added", "One"), ("fixed", "Two")])
        self.assertEqual(charts, "kubeadm")
        self.assertEqual(change_id, "I0123456789abcdef")

    def test_trailer_outside_the_block_is_not_parsed(self):
        message = "subject\n\nChangelog: fixed\nProse follows the trailer.\n"
        entries, _, _ = relnotes.parse_changelog_trailers(message)
        self.assertEqual(entries, [])


class UnparsedTrailersTest(unittest.TestCase):
    """A trailer git cannot see is an error; a wrapped note is not."""

    def problems(self, message):
        return check_commit_message.unparsed_trailers(
            message, relnotes.parse_trailers(message)
        )

    def test_wrapped_note_beginning_with_a_trailer_name_is_fine(self):
        message = (
            "kubeadm: fix the probe\n"
            "\n"
            "Body.\n"
            "\n"
            "Changelog: fixed: see below\n"
            "  Charts: the bootstrap and the reconcile are affected\n"
            "Change-Id: I0123456789abcdef\n"
        )
        self.assertEqual(self.problems(message), [])

    def test_trailer_at_column_zero_outside_the_block_is_reported(self):
        message = (
            "kubeadm: fix the probe\n"
            "\n"
            "Changelog: fixed\n"
            "prose at column zero ends the trailer block\n"
        )
        self.assertEqual(self.problems(message), [relnotes.CHANGELOG_TRAILER])


class ConventionalSubjectTest(unittest.TestCase):
    """A Conventional Commits subject already names the kind, so a commit
    written that way needs no Changelog: trailer to repeat it."""

    def notes(self, subject, body=""):
        message = subject + "\n\nSome body.\n" + body
        entries, _, _, inferred = relnotes.release_notes_of(message)
        return entries, inferred

    def test_kind_is_taken_from_the_type(self):
        self.assertEqual(
            self.notes("fix(kubeadm): Bla-bla-bla"),
            ([("fixed", "Bla-bla-bla")], True),
        )
        self.assertEqual(
            self.notes("feat(kubeadm): add a knob")[0], [("added", "add a knob")]
        )
        for subject, kind in (
            ("refactor(kubeadm): tidy up", "changed"),
            ("perf(kubeadm): fewer calls", "changed"),
            ("revert(kubeadm): back it out", "changed"),
        ):
            self.assertEqual(self.notes(subject)[0][0][0], kind)

    def test_the_type_prefix_is_not_part_of_the_note(self):
        (_, description), = self.notes("fix(kubeadm): Bla-bla-bla")[0]
        self.assertEqual(description, "Bla-bla-bla")

    def test_a_scope_is_not_required(self):
        self.assertEqual(self.notes("fix: a thing")[0], [("fixed", "a thing")])

    def test_breaking_marker_is_a_change(self):
        self.assertEqual(
            self.notes("feat(kubeadm)!: drop a value")[0],
            [("changed", "drop a value")],
        )

    def test_types_with_nothing_to_tell_a_deployer_are_silent(self):
        for subject in ("ci(zuul): bump the nodeset", "docs: fix a typo",
                        "chore: tidy", "test(kubeadm): add a case"):
            entries, _ = self.notes(subject)
            self.assertEqual([kind for kind, _ in entries], [relnotes.SKIP], subject)

    def test_the_repos_other_subject_style_is_not_conventional(self):
        # "kubeadm: ..." has the same shape but a component is not a kind.
        for subject in ("kubeadm: fix the health check",
                        "No-Pivot: parent kubeconfig by a secrets builder",
                        "Promenade: fixing aux monitor for kubeadm case"):
            self.assertEqual(self.notes(subject), ([], False), subject)

    def test_an_explicit_trailer_wins(self):
        entries, inferred = self.notes(
            "fix(kubeadm): Bla-bla-bla",
            "\nChangelog: security: Base image bumped\n",
        )
        self.assertEqual(entries, [("security", "Base image bumped")])
        self.assertFalse(inferred)

    def test_skip_suppresses_the_inferred_note(self):
        entries, _ = self.notes("fix(kubeadm): Bla-bla-bla", "\nChangelog: skip\n")
        self.assertEqual([kind for kind, _ in entries], [relnotes.SKIP])

    def test_a_bare_trailer_also_drops_the_prefix(self):
        entries, _ = self.notes("fix(kubeadm): Bla-bla-bla", "\nChangelog: fixed\n")
        self.assertEqual(entries, [("fixed", "Bla-bla-bla")])


class RoutingTest(unittest.TestCase):
    def test_charts_from_files(self):
        files = [
            "charts/kubeadm/values.yaml",
            "charts/haproxy/values.yaml",
            "tools/chart_annotations.py",
            "charts/kubeadm/templates/bin/_bootstrap.tpl",
        ]
        self.assertEqual(relnotes.charts_from_files(files, CHARTS), {"kubeadm"})

    def test_non_chart_files_route_nowhere(self):
        files = ["doc/source/index.rst", "zuul.d/jobs.yaml", "kubeadm/x.yaml"]
        self.assertEqual(relnotes.charts_from_files(files, CHARTS), set())

    def test_explicit_spec(self):
        self.assertEqual(
            relnotes.target_charts(None, "kubeadm", CHARTS), {"kubeadm"}
        )
        self.assertEqual(relnotes.target_charts(None, "all", CHARTS), set(CHARTS))
        self.assertEqual(relnotes.target_charts(None, "none", CHARTS), set())


class BuildRangeTopologyTest(GitRepoTest):
    """Consecutive versions must not publish the same commit twice.

    Gerrit merges each change from its own branch, so the commits which touch
    a chart are not all on the branch's first-parent line. A range is resolved
    by ancestry, so a boundary taken from a side branch reaches back past
    anything merged from a different one.
    """

    def setUp(self):
        super(BuildRangeTopologyTest, self).setUp()
        # Two changes written from the same base, each on its own branch,
        # merged one after the other. This is what Gerrit produces.
        self.git("checkout", "-q", "-b", "side1")
        self.first = self.touch("kubeadm", "a.yaml", "first change")
        self.git("checkout", "-q", "master")
        self.git("checkout", "-q", "-b", "side2", "master")
        self.touch("kubeadm", "b.yaml", "second change")

        self.git("checkout", "-q", "master")
        self.git("merge", "--no-ff", "-q", "side1", "-m", "Merge side1")
        self.git("merge", "--no-ff", "-q", "side2", "-m", "Merge side2")

    def test_the_two_windows_do_not_overlap(self):
        rng = chart_annotations.build_range("kubeadm", "0.0.0", repo=self.repo)
        commits = relnotes.commits_in_range(rng, repo=self.repo)
        self.assertNotIn(
            self.first, commits,
            "the previous version's commit is inside this version's window, "
            "so both publish it",
        )


FIXTURE = """\
# Licensed under the Apache License, Version 2.0

apiVersion: v1
description: A chart for managing Kubernetes cluster via Kubeadm
name: kubeadm
version: 2026.2.0
# the version the upgrade gate ends with
appVersion: v1.37.0
"""


class UpsertTest(unittest.TestCase):
    KEY = chart_annotations.ANNOTATION_KEY

    def upsert(self, text, value):
        out = chart_annotations.upsert_annotation(text, self.KEY, value)
        chart_annotations.verify(out, self.KEY, value, "<test>")
        return out

    def test_appends_an_annotations_mapping(self):
        out = self.upsert(FIXTURE, "- kind: fixed\n  description: Thing\n")
        self.assertIn("annotations:", out)
        self.assertIn("# Licensed under the Apache License", out)
        self.assertIn("# the version the upgrade gate ends with", out)

    def test_inserts_before_the_document_end_marker(self):
        out = self.upsert(FIXTURE + "...\n", "- kind: fixed\n  description: Thing\n")
        self.assertTrue(out.rstrip().endswith("..."))

    def test_is_idempotent(self):
        value = "- kind: fixed\n  description: Thing\n"
        once = self.upsert(FIXTURE, value)
        twice = self.upsert(once, value)
        self.assertEqual(once, twice)

    def test_replaces_a_stale_value(self):
        first = self.upsert(FIXTURE, "- kind: fixed\n  description: Old\n")
        second = self.upsert(first, "- kind: added\n  description: New\n")
        self.assertIn("New", second)
        self.assertNotIn("Old", second)

    def test_keeps_other_annotations(self):
        text = FIXTURE + (
            "annotations:\n"
            "  artifacthub.io/signKey: |\n"
            "    fingerprint: DEADBEEF\n"
        )
        out = self.upsert(text, "- kind: fixed\n  description: Thing\n")
        self.assertIn("artifacthub.io/signKey", out)
        self.assertIn("fingerprint: DEADBEEF", out)


class RenderTest(unittest.TestCase):
    def test_multi_line_description_uses_a_literal_block(self):
        entry = relnotes.Entry("fixed", "First line.\nSecond line.")
        rendered = chart_annotations.render([entry])
        self.assertIn("description: |-", rendered)

    def test_links(self):
        entry = relnotes.Entry(
            "fixed", "Thing", relnotes.gerrit_links("I0123456789abcdef")
        )
        rendered = chart_annotations.render([entry])
        self.assertIn("https://review.opendev.org/q/I0123456789abcdef", rendered)

    def test_trailing_whitespace_is_stripped(self):
        entry = relnotes.Entry("fixed", "Line one.   \nLine two.\n")
        rendered = chart_annotations.render([entry])
        self.assertNotIn("   \n", rendered)


if __name__ == "__main__":
    unittest.main()
