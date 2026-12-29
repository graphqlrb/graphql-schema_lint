# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "stringio"
require "tmpdir"
require "tempfile"
require "graphql/schema_lint"
require "graphql/schema_lint/test_helper"

class TestSchemaLint < Minitest::Test
  include GraphQL::SchemaLint::TestHelper

  class MutationResultRule < GraphQL::SchemaLint::Rule
    id "acme/mutation-result"
    default_severity :error
    option :field_name, type: :string, default: "message"
    message :missing, "%{coordinate} must return a message."

    def on_field(field)
      return unless field.root_kind == :mutation

      payload = field.type.named_type_info
      return unless payload&.kind == :object
      return if payload.field(options[:field_name])

      report(field, :missing)
    end
  end
  CASES = Psych.safe_load_file(File.expand_path("../../examples/schema_rules.yml", __dir__)).freeze

  CASES.each do |rule, example|
    define_method("test_#{rule.tr("-", "_")}") do
      assert_respond_to GraphQL::SchemaLint, :run
      config = {"rules" => {rule => {"options" => example.fetch("options")}}}

      rejected = run_sdl(example.fetch("invalid"), config)
      assert_operator rejected.exit_status, :<, 2, rejected.diagnostics.map(&:message).join("\n")
      assert_equal example.fetch("coordinates"), rejected.reportable.map(&:coordinate)
      assert rejected.reportable.all? { |diagnostic| diagnostic.rule_id == rule }

      accepted = run_sdl(example.fetch("valid"), config)
      assert_equal 0, accepted.exit_status
      assert_empty accepted.reportable
    end
  end

  def test_report_naming_error_at_the_name
    result = run_sdl(<<~GRAPHQL, "rules" => {"naming-convention" => "error"})
      """The query."""
      type Query { bad_name: ID }
    GRAPHQL
    diagnostic = result.reportable.fetch(0)
    assert_equal ["Query.bad_name", 2, 14], [diagnostic.coordinate, diagnostic.location.line, diagnostic.location.column]
  end

  def test_comment_suppresses_the_next_definition
    result = run_sdl(<<~GRAPHQL, "rules" => {"naming-convention" => "error"})
      type Query {
        # graphql-lint-disable-next-line naming-convention -- Existing API.
        bad_name: ID
      }
    GRAPHQL
    assert_equal 0, result.exit_status
    assert_equal :comment, result.diagnostics.fetch(0).suppressed_by
  end

  def test_nested_option_errors_are_configuration_errors
    result = run_sdl("type Query { goodName: ID }", "rules" => {
      "naming-convention" => {"options" => {"types" => {"style" => "guessed_case"}}}
    })
    assert_equal 2, result.exit_status
    assert_match(/style/, result.diagnostics.fetch(0).message)
  end

  def test_unknown_description_target_is_a_configuration_error
    result = run_sdl("type Query { id: ID }", "rules" => {
      "require-description" => {"options" => {"targets" => ["root_field"]}}
    })
    assert_equal 2, result.exit_status
    assert_match(/targets/, result.diagnostics.fetch(0).message)
  end

  def test_naming_templates_can_be_disabled
    rules = {
      "mutation-payload-type" => {"options" => {"naming" => nil}},
      "mutation-input-argument" => {"options" => {"type_naming" => nil}}
    }
    result = run_sdl(<<~GRAPHQL, "extends" => ["mutation-payload"], "rules" => rules)
      type Query { id: ID }
      type Mutation { cancel(input: Details!): Ack }
      input Details { id: ID }
      type Ack { ok: Boolean }
    GRAPHQL
    assert_equal 0, result.exit_status, result.reportable.map(&:message).join("\n")
    assert_empty result.reportable
  end

  def test_alphabetize_handles_group_order
    result = run_sdl("type Query { id: ID a: String }", "rules" => {
      "alphabetize" => {"options" => {"groups" => ["id", "*"]}}
    })
    assert_empty result.reportable
  end

  def test_a_comment_below_a_description_is_a_note_for_maintainers
    result = run_sdl("type Query {\n  \"Documented\"\n  # Used by billing\n  a: Int\n  # Forgotten\n  b: Int\n}", "rules" => {"no-hashtag-description" => true})
    assert_equal ["Query.b"], result.reportable.map(&:coordinate)
  end

  def test_points_at_the_definition_or_at_its_description
    sdl = "type Query {\n  \"\"\"\n  the name\n  \"\"\"\n  user_name: Int!\n  \" \"\n  b: Int\n}"
    rules = {"root-field-nullability" => true, "naming-convention" => true, "description-format" => {"options" => {"end_with_period" => true, "max_length" => 3, "forbidden_patterns" => ["name"]}},
             "description-style" => true, "no-empty-description" => true}
    found = run_sdl(sdl, "rules" => rules).reportable.group_by(&:rule_id).transform_values { |items| items.map { |item| item.location.line }.uniq }
    assert_equal({"description-format" => [2, 6], "description-style" => [6], "naming-convention" => [5], "no-empty-description" => [6], "root-field-nullability" => [5]}, found.sort.to_h)
  end

  def test_alphabetize_names_the_member_to_move_and_keeps_the_whole_order
    finding, *others = run_sdl("type Query { a: ID d: ID c: ID b: ID }", "rules" => {"alphabetize" => true}).reportable
    assert_empty others
    assert_equal ["Query.d", "Put `b` before it.", {order: %w[a b c d]}], [finding.coordinate, finding.suggestion, finding.data]
  end

  def test_a_deprecation_date_equal_to_today_is_not_overdue
    result = run_sdl('type Query { old: ID @deprecated(reason: "Remove 2026-11-18") }',
      "rules" => {"require-deprecation-date" => true})
    assert_empty result.reportable
  end

  def test_unavailable_directives_warn_once
    requirement = {"directive" => "unknown", "action" => "require", "targets" => ["Query.*"]}
    result = run_sdl("type Query { a: ID b: ID }", "rules" => {
      "directive-usage" => {"options" => {"requirements" => [requirement, requirement]}}
    })
    assert_equal 0, result.exit_status
    assert_equal ["warning"], result.reportable.map { |diagnostic| diagnostic.severity.to_s }
  end

  def test_required_description_diagnostic
    result = run_sdl("type Query { id: ID }", "rules" => {"require-description" => true})
    diagnostic = result.reportable.fetch(0)
    assert_equal "Query has no description.", diagnostic.message
    assert_equal "Add a GraphQL description before the definition.", diagnostic.suggestion
  end

  def test_cli_reports_a_positional_schema_and_writes_two_formats
    root = File.expand_path("../..", __dir__)
    executable = File.join(root, "exe/graphql-schema-lint")
    Dir.mktmpdir("schema-lint-cli") do |path|
      File.write("#{path}/schema.graphql", 'type Query { bad_name: ID }')
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I", File.join(root, "lib"), executable, "check", "schema.graphql",
        "--only", "naming-convention", "--format", "json", "--format", "sarif:annotations.sarif", chdir: path)

      assert_equal 1, status.exitstatus, stderr
      diagnostic = JSON.parse(stdout).fetch("diagnostics").fetch(0)
      assert_equal "Query.bad_name", diagnostic.fetch("coordinate")
      sarif = JSON.parse(File.read("#{path}/annotations.sarif"))
      assert_equal "naming-convention", sarif.fetch("runs").first.fetch("results").first.fetch("ruleId")
      assert_equal "https://github.com/graphqlrb/graphql-schema_lint/blob/main/docs/rules.md#naming-convention",
        sarif.dig("runs", 0, "tool", "driver", "rules", 0, "helpUri")
    end
  end

  def test_every_rule_links_to_a_section_of_the_reference
    reference = File.readlines(File.expand_path("../../docs/rules.md", __dir__), chomp: true)
    sections = reference.grep(/\A\#{2,3} /).map { |line| line.sub(/\A#+ /, "").delete("`").downcase.tr(" ", "-") }
    links = GraphQL::SchemaLint::BUILTINS.values.map { |rule| rule.docs_url[/#(.+)\z/, 1] }
    assert_empty links - sections
  end

  def test_cli_renders_configuration_errors_as_json
    output, errors = StringIO.new, StringIO.new
    Dir.mktmpdir do |directory|
      config = File.join(directory, "invalid.yml")
      File.write(config, "version: 1\nunknown: true\n")
      status = GraphQL::SchemaLint::CLI.run(["check", "--config", config, "--format", "json"], stdout: output, stderr: errors)
      assert_equal 2, status
      assert_equal "core/config-error", JSON.parse(output.string).dig("diagnostics", 0, "rule")
      assert_includes errors.string, "Unknown setting"
    end
  end

  def test_introspection_reports_source_limitations_once
    schema = GraphQL::Schema.from_definition("type Query { id: ID }")
    Tempfile.create(["schema-lint", ".json"]) do |file|
      file.write(JSON.generate(schema.as_json))
      file.flush
      settings = {
        extends: [], schema: {sources: ["introspection:#{file.path}"]},
        rules: {"description-style" => true}
      }
      result = GraphQL::SchemaLint.run(config: settings)

      assert_equal ["core/limited-input"], result.reportable.map(&:rule_id)
      assert_match(/description-style/, result.reportable.first.message)
      assert_match(/directive/i, result.reportable.first.message)
    end
  end

  def test_skips_source_only_rules_on_a_ruby_schema
    schema = GraphQL::Schema.from_definition('"Find a user." type Query { id: ID }')
    result = GraphQL::SchemaLint.run(config: {
      extends: [], schema: {sources: [schema]},
      rules: {"no-hashtag-description" => true, "description-style" => true, "alphabetize" => true}
    })

    assert_equal 0, result.exit_status, result.reportable.map(&:message).join("\n")
    assert_equal [["core/limited-input", "Rules requiring original SDL were skipped: alphabetize, description-style, no-hashtag-description"]],
      result.reportable.map { |item| [item.rule_id, item.message] }
  end

  def test_custom_rule_can_access_referenced_types
    assert_diagnostics(rule: MutationResultRule, sdl: <<~GRAPHQL, expected: [{coordinate: "Mutation.cancel", message_key: :missing}])
      type Query { id: ID }
      type Mutation { cancel: Result }
      type Result { ok: Boolean }
    GRAPHQL
  end

  def test_type_diagnostic_lists_extension_definitions_as_related
    in_fixture = <<~GRAPHQL
      type Query { id: ID }
      extend type Query { name: String }
    GRAPHQL
    result = run_sdl(in_fixture, "rules" => {"require-description" => true})

    locations = result.reportable.first.related.map { |item| item.fetch(:location).line }
    assert_equal [2], locations
  end

  def test_naming_accepts_the_names_of_apollo_federation
    result = run_sdl(<<~GRAPHQL, "rules" => {"naming-convention" => "error"})
      scalar _Any
      union _Entity = User
      type _Service { sdl: String }
      type User { id: ID! }
      type Query {
        _entities(representations: [_Any!]!): [_Entity]!
        _service: _Service!
        _other: Int
      }
    GRAPHQL
    assert_equal ["Query._other"], result.diagnostics.map(&:coordinate)
  end

  def test_naming_type_options_extend_global_types
    options = {"types" => {"prefix" => "Api"}, "input_object_types" => {"suffix" => "Input"}}
    result = run_sdl(<<~GRAPHQL, "rules" => {"naming-convention" => {"options" => options}})
      schema { query: ApiQuery }
      type ApiQuery { user(input: ApiUser): String }
      input ApiUser { email: String }
    GRAPHQL
    assert_equal ["ApiUser"], result.reportable.map(&:coordinate)
    assert_includes result.reportable.first.suggestion, "ApiUserInput"
  end

  def test_typename_prefix_ends_at_a_word_boundary
    result = run_sdl(<<~GRAPHQL, "rules" => {"no-typename-prefix" => true})
      type Query { post: Post request: HTTPRequest }
      type Post { id: ID postalCode: String posted: Boolean posts: Int postTitle: String post_id: ID post: String }
      type HTTPRequest { httpRequestID: ID httpRequests: Int }
    GRAPHQL
    assert_equal %w[Post.postTitle Post.post_id Post.post HTTPRequest.httpRequestID].sort, result.reportable.map(&:coordinate).sort
  end

  def test_relay_preset_accepts_a_connection
    schema = <<~GRAPHQL
      type Query { users(first: Int, after: String): UserConnection }
      type UserConnection { edges: [UserEdge!]! pageInfo: PageInfo! }
      type UserEdge { cursor: String! node: User! }
      type User { id: ID! }
      type PageInfo { hasNextPage: Boolean! hasPreviousPage: Boolean! startCursor: String endCursor: String }
    GRAPHQL
    result = run_sdl(schema, "extends" => ["relay"])

    assert_equal 0, result.exit_status, result.reportable.map(&:message).join("\n")
    assert_empty result.reportable
  end

  def test_rule_settings_narrow_what_is_reported
    sdl = "type Query { bad_a: ID bad_b: ID } type bad_type { id: ID }"
    names = lambda do |setting, config = {}|
      run_sdl(sdl, {"rules" => {"naming-convention" => setting, "require-description" => "info"}}.merge(config))
        .diagnostics.map { |item| [item.coordinate, item.severity] }.sort
    end
    all = [["Query", :info], ["Query.bad_a", :warning], ["Query.bad_b", :warning], ["bad_type", :info], ["bad_type", :warning]]

    assert_equal all, names.("warning")
    assert_equal all.values_at(0, 2, 3, 4), names.({"severity" => "warning", "exclude" => ["*.bad_a"]})
    assert_equal all.values_at(0, 3), names.({"exclude" => ["**/*.graphql"]})
    assert_equal all.values_at(0, 3), names.(false)
    assert_equal all.values_at(0, 3), names.("warning", "only" => ["require-description"])
    assert_equal all.values_at(0, 3), names.("warning", "except" => ["naming-convention"])
  end

  def test_an_unknown_rule_is_a_configuration_error_with_a_suggestion
    [{"rules" => {"naming-conventions" => true}}, {"only" => ["naming-conventions"]}].each do |config|
      result = run_sdl("type Query { id: ID }", config)
      assert_equal 2, result.exit_status
      assert_equal "Unknown schema rule naming-conventions. Did you mean naming-convention?", result.diagnostics.fetch(0).message
    end
  end

  def test_a_rule_that_raises_is_reported_and_the_others_still_run
    rule = Class.new(GraphQL::SchemaLint::Rule) do
      id "acme/broken"
      def on_field(field) = raise("cannot check #{field.coordinate}")
    end
    GraphQL::SchemaLint.register_rule(rule)
    result = run_sdl("type Query { bad_name: ID }", "rules" => {"acme/broken" => "warning", "naming-convention" => "warning"})

    assert_equal 1, result.exit_status
    assert_equal [["core/rule-error", "acme/broken: cannot check Query.bad_name"], ["naming-convention", nil]],
      result.diagnostics.map { |item| [item.rule_id, (item.message if item.rule_id == "core/rule-error")] }.sort_by(&:first)
  end

  def test_a_rule_without_a_severity_warns
    rule = Class.new(GraphQL::SchemaLint::Rule) do
      id "acme/plain"
      def on_field(field) = report(field, :found)
    end
    GraphQL::SchemaLint.register_rule(rule)
    result = run_sdl("type Query { a: ID }", "rules" => {"acme/plain" => true})
    assert_equal [["acme/plain", :warning]], result.diagnostics.map { |item| [item.rule_id, item.severity] }
  end

  def test_debug_prints_the_backtrace_of_an_error
    rule = Class.new(GraphQL::SchemaLint::Rule) do
      id "acme/raising"
      default_severity :error
      option :in_options, type: :boolean, default: false

      def self.resolve_options(settings)
        super.tap { |options| raise "cannot read the options" if options[:in_options] }
      end

      def on_field(_) = raise("cannot check a field")
    end
    GraphQL::SchemaLint.register_rule(rule)
    {
      {} => [1, "core/rule-error", "acme/raising: cannot check a field"],
      {in_options: true} => [3, "core/internal-error", "Internal error: cannot read the options"]
    }.each do |options, expected|
      run = -> { run_sdl("type Query { id: ID }", "rules" => {"acme/raising" => {"options" => options}}, "debug" => true) }
      _, errors = capture_io do
        result = run.call
        assert_equal expected, [result.exit_status, *result.diagnostics.flat_map { |item| [item.rule_id, item.message] }]
      end
      assert_match(/#{expected.last[/cannot.*/]}.*test_schema_lint\.rb/m, errors)
      assert_silent { run_sdl("type Query { id: ID }", "rules" => {"acme/raising" => {"options" => options}}) }
    end
  end

  def test_an_invalid_schema_is_not_checked_further
    result = run_sdl("type Query { bad_name: Missing }", "rules" => {"naming-convention" => "error"})
    assert_equal [2, ["core/invalid-schema"]], [result.exit_status, result.diagnostics.map(&:rule_id)]
  end

  def test_says_which_setting_is_invalid
    rule = Class.new(GraphQL::SchemaLint::Rule) do
      id "acme/fatal"
      default_severity :fatal
    end
    GraphQL::SchemaLint.register_rule(rule)
    {
      {"rules" => {"acme/fatal" => true}} => "Invalid severity in rules.acme/fatal.severity: fatal",
      {"schema" => "schema.graphql"} => "schema must contain sources, prelude, or skip_checks.",
      {"schema" => {"source" => "schema.graphql"}} => "schema must contain sources, prelude, or skip_checks.",
      {"schema" => {"prelude" => "schema.graphql"}} => "schema.prelude must be a list of strings.",
      {"schema" => {"skip_checks" => "TS-01"}} => "schema.skip_checks must be a list of strings.",
      {"emit_generated_sdl" => 1} => "emit_generated_sdl must be a string.",
      {"require" => ["./missing.rb"]} => /cannot load such file/
    }.each do |config, message|
      result = run_sdl("type Query { id: ID }", config)
      assert_equal [2, "core/config-error", true], [result.exit_status, *result.diagnostics.fetch(0).then { |item| [item.rule_id, item.fatal?] }]
      assert_operator message, :===, result.diagnostics.fetch(0).message
    end
  end

  def test_rejects_rules_that_cannot_be_registered
    [nil, Object, GraphQL::SchemaLint::Rule].each do |rule|
      error = assert_raises(GraphQL::LintCore::InputError) { GraphQL::SchemaLint.register_rule(rule) }
      assert_equal "Expected a SchemaLint::Rule subclass.", error.message
    end
    [nil, "result", "Acme/result", "acme/result/kind"].each do |name|
      error = assert_raises(GraphQL::LintCore::InputError) { GraphQL::SchemaLint.register_rule(Class.new(GraphQL::SchemaLint::Rule) { id name }) }
      assert_equal "Custom schema rule IDs must use a namespace/name.", error.message
    end
    rule = Class.new(GraphQL::SchemaLint::Rule) { id "acme/registered-once" }
    GraphQL::SchemaLint.register_rule(rule)
    error = assert_raises(GraphQL::LintCore::InputError) { GraphQL::SchemaLint.register_rule(rule) }
    assert_equal "Duplicate schema rule: acme/registered-once", error.message
  end

  def test_the_test_helper_accepts_an_id_and_a_registered_rule
    2.times do
      assert_diagnostics(rule: MutationResultRule, sdl: "type Query { id: ID }", expected: [])
      assert_diagnostics(rule: "naming-convention", sdl: "type Query { bad_name: ID }", expected: [{"coordinate" => "Query.bad_name"}])
    end
    assert_raises(Minitest::Assertion) { assert_diagnostics(rule: "naming-convention", sdl: "type Query { id: ID }", expected: [{coordinate: "Query.id"}]) }
  end

  def test_the_test_helper_raises_when_the_rule_cannot_be_checked
    rule = Class.new(GraphQL::SchemaLint::Rule) do
      id "acme/unusable"
      default_severity :error
      def on_type(_) = raise("cannot check a type")
    end
    {
      [rule, "type Query { id: ID }"] => "acme/unusable: cannot check a type",
      ["naming-convention", "type Query { id: Missing }"] => "Unknown type `Missing`."
    }.each do |(checked, sdl), message|
      error = assert_raises(ArgumentError) { assert_diagnostics(rule: checked, sdl: sdl, expected: []) }
      assert_equal message, error.message
    end
  end

  def test_the_rspec_helper_compares_the_diagnostics
    require "graphql/schema_lint/rspec"
    example = Class.new do
      include GraphQL::SchemaLint::RSpec

      def expect(actual) = Struct.new(:actual) { def to(matcher) = matcher.call(actual) }.new(actual)
      def eq(expected) = ->(actual) { actual == expected || raise("#{actual} is not #{expected}") }
    end.new
    schema = {rule: "no-typename-prefix", sdl: "type Query { user: User } type User { userId: ID }"}
    example.expect_diagnostics(**schema, expected: [{coordinate: "User.userId"}])
    example.expect_diagnostics(**schema, expected: [], options: {ignore: ["User.userId"]})
    assert_raises(RuntimeError) { example.expect_diagnostics(**schema, expected: []) }
  end

  def test_cli_reads_schemas_from_options_and_arguments
    in_directory("a.graphql" => "type Query { bad_a: ID }", "b.graphql" => "type User { bad_b: ID }", "c.graphql" => "type Post { bad_c: ID }",
      "schema.graphql" => "type Query { bad_d: ID }") do
      only = %w[--only naming-convention]
      assert_equal %w[Query.bad_d], coordinates(only)
      assert_equal %w[Query.bad_a User.bad_b], coordinates([*only, "--schema", "a.graphql", "--schema", "b.graphql"])
      assert_equal %w[Post.bad_c Query.bad_a User.bad_b], coordinates([*only, "--schema", "a.graphql", "b.graphql", "c.graphql"])
    end
  end

  def test_cli_saves_the_sdl_of_a_generated_schema
    in_directory("schema.json" => GraphQL::Schema.from_definition("type Query { bad_name: ID }").to_json) do
      assert_equal %w[Query.bad_name], coordinates(%w[schema.json --only naming-convention --emit-generated-sdl generated.graphql])
      assert_includes File.read("generated.graphql"), "bad_name: ID"
    end
  end

  def test_cli_explains_a_rule_with_its_examples
    output = StringIO.new
    assert_equal 0, GraphQL::SchemaLint::CLI.run(%w[explain naming-convention], stdout: output)
    example = CASES.fetch("naming-convention")
    assert_includes output.string, "\nInvalid:\n#{example.fetch("invalid")}"
    assert_includes output.string, "\nValid:\n#{example.fetch("valid")}"
    assert_nil GraphQL::SchemaLint.examples("acme/mutation-result")
  end

  def test_a_builtin_rule_checks_every_element_unless_it_names_some
    all = Class.new(GraphQL::SchemaLint::BuiltinRule) do
      metadata "acme/all-elements", :custom, :info, "Reports every element."
      on_elements
      def check(member, _event) = violation(member)
    end
    some = Class.new(all) do
      metadata "acme/some-elements", :naming, :warning, "Reports fields."
      on_elements :field, method: :check_field
      def check(*) = nil
      def check_field(member, _event) = violation(member)
    end
    [all, some].each { |rule| GraphQL::SchemaLint.register_rule(rule) }
    sdl = "directive @d(a: Int) on FIELD type Query { b(i: I): E } input I { c: Int } enum E { V }"
    found = run_sdl(sdl, "rules" => {"acme/all-elements" => true, "acme/some-elements" => true}).diagnostics.group_by(&:rule_id)
    assert_equal ["@d", "@d(a:)", "E", "E.V", "I", "I.c", "Query", "Query.b", "Query.b(i:)"], found.fetch("acme/all-elements").map(&:coordinate).sort
    assert_equal [["Query.b", :warning]], found.fetch("acme/some-elements").map { |item| [item.coordinate, item.severity] }

    output = StringIO.new
    GraphQL::SchemaLint::CLI.run(%w[rules], stdout: output)
    assert_equal ["acme/all-elements\tcustom\tinfo", "acme/some-elements\tnaming\twarning"], output.string.lines(chomp: true).grep(/-elements/)
  end

  def test_loads_the_configured_extensions
    in_directory("schema.graphql" => "type Query { id: ID }", "extension.rb" => <<~RUBY) do
      GraphQL::SchemaLint.register_rule(Class.new(GraphQL::SchemaLint::Rule) do
        id "acme/extension"
        message :found, "Found."
        def on_field(field) = report(field, :found)
      end)
    RUBY
      result = GraphQL::SchemaLint.run(config: {extends: [], require: ["./extension.rb"], rules: {"acme/extension" => "warning"}})
      assert_equal %w[Query.id], result.diagnostics.map(&:coordinate)
    end
  end

  def test_rake_task_describes_itself_and_uses_the_default_configuration
    require "graphql/schema_lint/rake_task"
    in_directory("schema.graphql" => "type Query { bad_name: ID }", ".graphql-schema-lint.yml" => "version: 1\nrules: {naming-convention: error}\n") do
      application = Rake.application
      record = Rake::TaskManager.record_task_metadata
      Rake.application = Rake::Application.new
      Rake::TaskManager.record_task_metadata = true
      GraphQL::SchemaLint::RakeTask.new
      task = Rake::Task[:schema_lint]
      assert_equal "Lint the GraphQL schema", task.comment
      output, = capture_io { assert_raises(SystemExit) { task.invoke } }
      assert_includes output, "Query.bad_name"
    ensure
      Rake.application = application
      Rake::TaskManager.record_task_metadata = record
    end
  end

  def test_rake_task_fails_when_the_schema_has_errors
    require "graphql/schema_lint/rake_task"
    Dir.mktmpdir do |directory|
      config = File.join(directory, "lint.yml")
      File.write(config, "version: 1\nextends: []\nschema: {sources: [schema.graphql]}\nrules: {naming-convention: error}\n")
      GraphQL::SchemaLint::RakeTask.new(:schema_lint_test) { |task| task.config = config }
      task = Rake::Task[:schema_lint_test]

      File.write(File.join(directory, "schema.graphql"), "type Query { goodName: ID }")
      capture_io { task.execute }
      File.write(File.join(directory, "schema.graphql"), "type Query { bad_name: ID }")
      _, errors = capture_io { assert_equal 1, assert_raises(SystemExit) { task.execute }.status }
      assert_includes errors, "GraphQL schema lint failed with status 1."
    end
  end

  def test_rule_inventory_has_all_examples
    assert_equal GraphQL::SchemaLint::BUILTINS.keys.sort, CASES.keys.sort
  end

  private

  def in_directory(files)
    Dir.mktmpdir("schema-lint") do |directory|
      Dir.chdir(directory) do
        files.each { |name, text| File.write(name, text) }
        yield
      end
    end
  end

  def coordinates(arguments)
    output = StringIO.new
    GraphQL::SchemaLint::CLI.run([*arguments, "--format", "json"], stdout: output, stderr: StringIO.new)
    JSON.parse(output.string).fetch("diagnostics").filter_map { |item| item["coordinate"] }.sort
  end

  def run_sdl(text, config)
    Tempfile.create(["schema", ".graphql"]) do |file|
      file.write(text)
      file.flush
      settings = {
        "version" => 1, "extends" => [], "today" => "2026-11-18",
        "schema" => {"sources" => [file.path]}
      }.merge(config)
      GraphQL::SchemaLint.run(config: settings)
    end
  end
end
