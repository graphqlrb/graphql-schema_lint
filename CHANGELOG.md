# Changelog

## 0.1.0 (unreleased)

- Initial release.
- Report names that differ only in case or underscores, such as `userID` and `userId`, with the rule `no-similar-names`.
- Link each rule in SARIF reports to its description, which GitHub code scanning shows.
- Read removal dates from an argument of `@deprecated` without a skipped schema check. `require-deprecation-date` with `source: argument` rejected every schema that defines the argument.
- Check only the types that match `connection_pattern` when `pagination-arguments` is off. Types that end in `Connection` were checked too.
- Apply a `directive-usage` requirement without `kinds` only where the directive is allowed. It also reported directive definitions, which cannot have directives.
- Report a custom rule without `default_severity` as a warning. Turning it on with `true` stopped the command.
- Name the one member to move when `alphabetize` finds a wrong order. The message listed every member, up to 7,000 characters for a large type. The JSON report still has the whole order.
- Allow lists of errors, such as `errors: [UserError!]!`, in `no-unpaginated-list` by default. They were 607 of the 851 lists that it reported in Saleor's schema.
- Name the field to add when a type has no identifier. `strict-id-in-types` told to keep one of the 0 identifiers.
- Accept acronyms in the names of mutation inputs and payloads, such as `UpdateCRMActivityInput` for `updateCRMActivity`. Only `UpdateCrmActivityInput` was accepted.
- Report the line of a definition below its description, except in the rules about descriptions.
- Accept every cursor type that the Relay specification allows, such as `ID`, a custom scalar, and a nullable `String`. `edge-type-structure` accepted only `String!`, and `pagination-arguments` only `String`. The options `cursor_types` and `cursor_type` still restrict them.
