# Support

Use GitHub Discussions for setup and usage questions and GitHub Issues for
reproducible bugs and feature requests. Report security vulnerabilities or
code-of-conduct concerns privately to `project@gurucold.in` (see
[SECURITY.md](SECURITY.md) and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)); do not
open a public issue.

This community project is provided without an SLA or warranty.

Support covers the supported release lines of [SECURITY.md](SECURITY.md) (the current and the previous minor). Before you write, say
which release you run (`git describe --tags` in the checkout) and attach the output of `node scripts/doctor.mjs`. Facilities move
between releases with `bash upgrade.sh vX.Y.Z` ([docs/OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md), "Rerun and upgrade");
`$WAREHOUSE_STATE_DIR/config/upgrades.log` shows what ran and how it ended, and `node scripts/doctor.mjs` reports an upgrade that stopped half way. The project has one maintainer: expect best effort, not a
response time.
