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
