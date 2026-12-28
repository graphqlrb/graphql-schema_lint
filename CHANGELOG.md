# Changelog

## 0.1.0 (unreleased)

- Initial release.
- Link each rule in SARIF reports to its description, which GitHub code scanning shows.
- Read removal dates from an argument of `@deprecated` without a skipped schema check. `require-deprecation-date` with `source: argument` rejected every schema that defines the argument.
- Check only the types that match `connection_pattern` when `pagination-arguments` is off. Types that end in `Connection` were checked too.
