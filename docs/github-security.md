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

Dispatch from `main` with exactly one input. For an open PR, replace 123
with its number.

```sh
gh workflow run dependency-review.yml --ref main -f pr=123
```

For changes already on `main`, pass the full SHA before the changes.
The workflow checks ancestry against the dispatched commit. For example,
to review the latest commit after fetching the remote branch, run

```sh
git fetch origin main
gh workflow run dependency-review.yml --ref main -f base="$(git rev-parse 'origin/main^')"
```

The workflow compares both revisions through GitHub's dependency graph
without running their code. Check the logged IDs against the intended range
and repeat after changes. It fails on new known vulnerabilities from low through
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

## Review downloads outside the dependency graph

For each changed download, trace the upstream owner, revision, redirects,
verification step and first use of the payload. Check that replacement
and privileged execution happen only after the expected checks. Record
any remaining trust in mutable upstream content in the review.

| Path | What to check |
| --- | --- |
| [Argon One](../debian/update-argon-one-v3.bash) | Both scripts must pass preparation. Review pinned SHA-256 values independently and keep the explicit upstream trust override opt-in. |
| [Global Haskell tools](../debian/update-haskell.bash) | Check GHCup verification and the unprivileged HLS build. Stable latest tags can change between runs. |
| [Arti service](../secureblue/install-arti-service.bash) | Review downloaded TOML including the fallback to upstream main. Unit validation does not authenticate the configuration. |
| [Platform Validation](../.github/workflows/platform-validation.yml) | Compare the Debian manifest and ShellCheck archive against their published digests. Review package sources and installer versions separately. |

Before adding another code scanner, check its native SARIF output against
GitHub's supported SARIF 2.1.0 subset. Compare findings with existing
diagnostics and verify stable paths and fingerprints across two revisions.
Use a distinct category per tool and scope any upload permission to the
publishing job. Avoid converting ordinary formatting diagnostics into alerts.

## Release tags

For a future release, use `vMAJOR.MINOR.PATCH` matching [VERSION](../VERSION)
and the [changelog](../CHANGELOG.md). Before the first release, review the
tag ruleset preview for `v*.*.*`, which is a glob and can match more than
numeric versions. Keep backup tags outside this pattern. Allow creation,
restrict updates and deletions, and publish corrections under a new tag.
Verify the intended commit and its signature before tagging. Reassess
artifact attestations when a workflow starts producing release assets.

## Repository settings

Review these controls after ownership or policy changes. Only an authorized
administrator should apply changes. The commands below target this repository.

- In **Settings → Advanced Security**, check dependency graph, Dependabot
  alerts and security updates, private vulnerability reporting, secret
  scanning and push protection. Enable any missing control available to the
  repository. Test the private reporting link while signed in without
  submitting a report. Review generic secret patterns for private keys and
  connection strings where available. Assess false positives on synthetic
  fixtures. Review provider data sharing before enabling validity checks.
- Under **CodeQL analysis → Default → Edit**, retain Actions and select Python
  for `debian/simplex-relay-check.py`. If Python is missing, verify the
  [Linguist overrides](../.gitattributes) and wait for Python to appear in
  `gh api repos/daviduhden/scripts/languages`. Save and verify both language
  categories under code scanning. GitHub manages the triggers. Avoid an
  advanced CodeQL workflow while default setup is active. ShellCheck,
  Perl::Critic, Ruff, native syntax checks and PSScriptAnalyzer provide
  separate diagnostics in Platform Validation. They do not provide equivalent
  security coverage for shell, Perl, batch or PowerShell.
- In **Settings → Actions → General**, select read-only workflow permissions,
  keep PR approval by Actions disabled, require full commit SHAs for actions
  and require approval for all outside contributors on fork PRs. Review
  existing GitHub-managed workflows before restricting action providers.
  Dispatch platform and agent checks only on reviewed code. They execute
  repository scripts. Approval and read-only tokens cannot isolate hostile
  code on a runner.
- In **Settings → Rules → Rulesets → New branch ruleset**, target the default
  branch, select **Restrict deletions** and **Block force pushes**, review
  bypass access and set enforcement to **Active**. Verify normal updates
  remain possible. Avoid mandatory independent approvals for a sole
  maintainer. Check signing and recovery on every publishing client before
  requiring signed commits. Once release tag naming is defined, create a tag
  ruleset matching only that pattern and restrict updates and deletions.
  Reserve a protected deployment environment for a future publishing job.

The following read-only checks show the effective repository settings.

```sh
repo=repos/daviduhden/scripts
gh api "$repo/private-vulnerability-reporting"
gh api -i "$repo/vulnerability-alerts" # HTTP 204 indicates enabled alerts
gh api "$repo/automated-security-fixes"
gh api "$repo" --jq .security_and_analysis
gh api "$repo/code-scanning/default-setup"
gh api "$repo/actions/permissions"
gh api "$repo/actions/permissions/workflow"
gh api "$repo/actions/permissions/fork-pr-contributor-approval"
gh api "$repo/rulesets"
gh api "$repo/branches/main" --jq .protected
```

These **write commands** are independent administrative options for the
current public repository with Actions enabled and CodeQL default setup.
Check the settings above first. Review each change and verify it afterward.

```sh
repo=repos/daviduhden/scripts
gh api -X PUT "$repo/actions/permissions/workflow" -f default_workflow_permissions=read -F can_approve_pull_request_reviews=false
gh api -X PUT "$repo/actions/permissions" -F enabled=true -F sha_pinning_required=true
gh api -X PUT "$repo/actions/permissions/fork-pr-contributor-approval" -f approval_policy=all_external_contributors
gh api -X PATCH "$repo/code-scanning/default-setup" -f 'languages[]=actions' -f 'languages[]=python'
```

Keep service credentials and environment files outside the checkout.
Use synthetic fixtures and never print tokens, environment dumps or
credential-bearing URLs. Ignored files can still be force-added. Push
protection covers supported patterns only. If a secret leaks, revoke it,
replace it at the service and investigate usage before resolving the alert.
