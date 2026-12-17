# Python to Perl migration

The original Python tools and regression suites listed below migrated to
Perl. Later, [the Relay database checker](../debian/simplex-relay-check.py)
introduced a single Python 3 runtime helper. It uses standard-library
SQLite to compare both stores after offline migration.

## Inventory and status

| Original | Replacement | Status |
| --- | --- | --- |
| `scripts/validate-agent-knowledge.py` | `scripts/validate-agent-knowledge.pl` | migrated |
| `tests/agent_knowledge_validator/test_validator.py` | `tests/agent_knowledge_validator/test_validator.pl` | migrated |
| `secureblue/arti-config.py` | `secureblue/arti-config.pl` | migrated |
| `tests/test_delivery_transactions.py` | `tests/test_delivery_transactions.pl` | migrated |
| `tests/test_release_updates.py` | `tests/test_release_updates.pl` | migrated |
| `tests/test_sync_website_filters.py` | `tests/test_sync_website_filters.pl` | migrated |
| `tests/test_tooling.py` | `tests/test_tooling.pl` | migrated |

## Python validation for the Relay helper and external trees

`tests-format/validate-python.sh` and the `test-python` Makefile target have
been restored from Git history. The validator is installed with the developer
tools and participates in `make check`, `make test`, and `make format`.
The manual Linux workflow installs Ruff when it finds tracked Python sources. Validation regressions
remain in Perl with a mocked Ruff and temporary `.py` fixtures; this does not
restore the migrated Python programs or Python-based test harnesses.

## Verification

- `perl -c` and `perltidy` for every new Perl program
- `prove` for the validator contract and delivery, release, website and
  tooling suites
- `make check` and `make test`
- `make check-agent-knowledge`

## Compatibility notes

The Perl validator and tests keep the existing exit codes, text/JSON output,
environment variables, temporary-file isolation, and platform skips. TOML
parsing is deliberately limited to the configuration subset used by this
repository; unsupported TOML features fail closed with exit code 2. The
agent validator's text and JSON output were compared with the Python
implementation before its removal.

`policycoreutils-python-utils` in `secureblue/setup-clamav.bash` is the name of
a third-party RPM package, not project Python code. `tests/test_tooling.pl`
checks that `debian/simplex-relay-check.py` is the only `.py` source.

## Remaining limitations

- Native Windows batch/PowerShell behavior is still tested only on Windows;
  the Perl suites skip those cases elsewhere.
- The Perl test harness uses core modules and temporary trees; it does not
  reproduce Python-only `unittest` subtest labels.
- TOML coverage is the strict subset documented by `arti-config.pl` and the
  validator, not the full TOML 1.0 grammar.
