# Contributing

Use the [security policy](SECURITY.md) to [report vulnerabilities privately](https://github.com/daviduhden/scripts/security/advisories/new).
Use public issues for ordinary bugs and requests. Redact sensitive details
from examples, test fixtures and logs.

All contributions are welcome, including those created or assisted by artificial intelligence (AI).

**The use of AI is explicitly permitted**, without any requirement to disclose its use.

All changes must be appropriately tested and verified before submission, regardless of whether they were produced manually or with AI assistance.

Contributors are responsible for ensuring that their changes work as intended and do not introduce regressions.

## Documenting scripts

Start each script with a brief description of its purpose and main effect.
Use comments near the relevant code to explain decisions readers cannot infer
from the commands, such as why a file is staged before replacement, when a retry
is safe, or what a readiness probe actually checks. Give simple wrappers and
test fixtures enough context to explain how they are used.

Put user-facing options, prerequisites, examples, and operational effects in
the platform README or the script's guide. Verify paths, defaults, and flags
against the implementation when updating these documents.
