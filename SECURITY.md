# Security policy

## Report a vulnerability privately

Sign in to GitHub and [report a vulnerability](https://github.com/daviduhden/scripts/security/advisories/new)
under **Security → Advisories → Report a vulnerability**. Keep details in the
private report. Avoid public issues, pull requests, comments, CI runs and
shared logs until disclosure. If the form is unavailable, ask the maintainer
for a private channel without describing the issue.

Include the following information when available.

- Affected script or workflow, commit SHA, release tag and installation method.
- OS, architecture, interpreter, privileges and attacker-controlled inputs.
- Expected behavior, observed impact and a minimal reproduction with dummy
  data in a disposable environment. Include a redacted command line.
- Suspected upstream component and version, possible mitigations and any
  related advisory identifiers.

Remove credentials, personal data and host identifiers even from private
reports. Revoke and replace exposed credentials at their issuer immediately.
Never attach live keys, configuration backups or database dumps.

## Supported versions and scope

The current `main` branch and the latest release tag, if published, receive
security fixes. Backup tags are internal. There is no long-term support branch.
`VERSION` records installation metadata. Use the commit SHA to distinguish
revisions that share that value.

Reports can cover the scripts, installers, validators, CI and how they fetch,
verify, stage or activate external software. These utilities perform privileged
operations. Review them before use and run them only on intended targets.
Verification varies by upstream source. Report flaws in external packages
privately to their maintainers and flag any unsafe integration here. Coordinate
timing before sharing details across projects.

## Coordinated disclosure

Use the private thread to clarify impact, confirm affected revisions and
discuss a fix, workaround and disclosure timing. Maintainers can prepare and
test a fix in a temporary private fork. Agree on disclosure with the reporter
and affected upstreams where possible. See the [maintainer procedure](docs/github-security.md)
and [published security advisories](https://github.com/daviduhden/scripts/security/advisories).
