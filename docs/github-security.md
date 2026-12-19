# GitHub security operations

## Handle a private report

1. Follow the [security policy](../SECURITY.md). In **Security → Advisories**,
   review the pending report privately. Clarify prerequisites, reproduce with
   synthetic data and determine the first affected commit, affected platforms,
   privilege boundary and mitigation. Discuss uncertain or duplicate reports
   with the reporter before closing them.
2. Accept a valid report into a draft advisory. For a finding received through
   another private channel, use **New draft security advisory**. Limit access
   to necessary collaborators. Use **Start a temporary private fork** for
   fixes and regression tests. Review the diff and run relevant checks in
   isolation. Keep embargoed details out of public branches, issue trackers,
   workflow inputs, logs and artifacts.
3. Record the affected and fixed revisions, corresponding published tags if
   any, severity, impact and upgrade instructions. Check for an existing CVE.
   With maintainer authorization, use **Request CVE** in the draft when
   eligible. Coordinate with upstream to avoid duplicate assignments.
4. Agree on disclosure timing and credit. With explicit approval, coordinate
   merging the fix, publishing any release, updating the
   [changelog](../CHANGELOG.md) and selecting **Publish advisory**. Recheck
   the public links and revision ranges. Each public commit can disclose
   the issue before the advisory appears.

## Review a dependency change

From the repository, replace 123 with the open PR number. After the workflow
lands on `main`, a maintainer can run it from Actions or with GitHub CLI.

```sh
gh workflow run dependency-review.yml --ref main -f pr=123
```

The workflow reads PR metadata and compares the two commit IDs through
GitHub's dependency graph. Check the logged IDs against the current PR and
repeat after changes. It fails on new known vulnerabilities from low through
critical in runtime, development and unknown scopes. It retries snapshot
warnings. Treat missing data, inaccessible fork commits and persistent
warnings as inconclusive. This manual result belongs to the dispatch ref.
Keep it out of required PR checks.

Review **Files changed** for additions, removals, substitutions, license
changes and any reported transitive dependencies. Check upstream releases,
tag commits, action inputs, nested downloads and runner requirements before
merging. There is no project license allowlist. Keep action SHA comments and
the [CI pin table](../.agents/skills/script-tests-and-formatting/SKILL.md)
in sync, including on bot PRs.

[Dependabot](../.github/dependabot.yml) checks workflow actions weekly,
groups eligible minor and patch version updates and leaves major updates
separate. The three-PR limit applies to version updates. Alerts identify
known vulnerable dependencies. Security updates attempt fix PRs separately.
After merging, inspect **Insights → Dependency graph → Dependabot** for job
errors and **Security** for alerts.

To inspect the current SPDX inventory without saving it in the checkout, run

```sh
gh api repos/daviduhden/scripts/dependency-graph/sbom --jq '.sbom.packages[] | [.name, .versionInfo]'
```

Expect workflow action references. Check the Debian container digest,
runner packages, pip and Go tool installs, PowerShell modules, system
packages, downloaded releases and external Cabal builds separately. No
lockfile describes these per-host resolutions. Only submit dependency
snapshots from a real resolved build tied to its source and target. The
graph export cannot certify an installed host. There is no artifact
publishing job that needs OIDC, attestations or signing permissions.
