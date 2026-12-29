# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"
require "graphql/schema_lint"

class TestRuleOptions < Minitest::Test
  USERS = "type User { id: ID! } type PageInfo { hasNextPage: Boolean! hasPreviousPage: Boolean! startCursor: String endCursor: String }"
  DESCRIBED = <<~GRAPHQL
    schema { query: Query }
    directive @d(da: Int) on FIELD_DEFINITION
    type Query { o(a: Int): O i: I u: U e: E s: S }
    type O implements I { f(n: N): Int }
    interface I { f(n: N): Int }
    union U = O
    enum E { V }
    input N { nf: Int }
    scalar S
  GRAPHQL

  # rule => [options, schema, what is reported: the coordinate, and the message where the rule has several]
  CASES = {
    "naming-convention" => [
      [{}, "directive @Bad(Arg: Int) on FIELD type Query { a(Arg: I): E } input I { Field: Int } enum E { low HIGH_2 }",
        ["@Bad", "@Bad(Arg:)", "E.low", "I.Field", "Query.a(Arg:)"]],
      [{"fields" => {"style" => "snake_case"}}, "type Query { fooBar: Int foo_bar: Int }", ["Query.fooBar"]],
      [{"enum_types" => {"suffix" => "Enum"}, "interface_types" => {"prefix" => "I"}},
        "type Query { a: Color b: ColorEnum c: Node d: INode } enum Color { A } enum ColorEnum { A } interface Node { a: Int } interface INode { a: Int }",
        ["Color", "Node"]]
    ],
    "no-similar-names" => [
      [{}, "directive @d(a_b: Int aB: Int) on FIELD type Query { a(userID: ID userId: ID user: ID): Int A: Int _a: Int a_: Int }",
        ["@d(aB:)", "Query.A", "Query.a(userId:)", "Query.a_"]],
      [{}, "type Query { a(by: By): E b(by: By): E } input By { foo_bar: Int fooBar: Int foobar: Int } enum E { a A b }",
        ["By.fooBar", "By.foobar", "E.A"]]
    ],
    "no-typename-prefix" => [
      [{"case_sensitive" => true}, "type Query { user: User } type User { userName: Int UserName: Int }", ["User.UserName"]],
      [{}, "type Query { a(user: User): Int } input User { userName: Int }", []],
      [{"include_input_objects" => true}, "type Query { a(user: User): Int } input User { userName: Int }", ["User.userName"]],
      [{"ignore" => ["User.userName"]}, "type Query { user: User } type User { userName: Int userId: ID }", ["User.userId"]]
    ],
    "require-description" => [
      [{}, DESCRIBED, %w[E I N O Query S U]],
      [{}, "#{USERS} type Query { a: Int }", %w[PageInfo Query User]],
      [{"targets" => %w[object_types enum_types]}, DESCRIBED, %w[E O Query]],
      [{"targets" => %w[interface_types union_types input_object_types scalar_types]}, DESCRIBED, %w[I N S U]],
      [{"targets" => %w[fields]}, DESCRIBED, %w[I.f O.f Query.e Query.i Query.o Query.s Query.u]],
      [{"targets" => %w[root_fields enum_values directives]}, DESCRIBED, %w[@d E.V Query.e Query.i Query.o Query.s Query.u]],
      [{"targets" => %w[arguments input_fields]}, DESCRIBED, ["@d(da:)", "I.f(n:)", "N.nf", "O.f(n:)", "Query.o(a:)"]],
      [{"ignore" => ["Query", "*O"]}, DESCRIBED, %w[E I N S U]],
      [{"targets" => %w[types fields], "ignore_relay_types" => true},
        "#{USERS} type Query { a: AConnection } type AConnection { edges: [AEdge] } type AEdge { node: User } type Edges { a: Int }",
        %w[Edges Edges.a Query Query.a User User.id]]
    ],
    "no-empty-description" => [
      [{}, 'type Query { "" a("  " b: Int): E "ok" c: Int d: Int } enum E { """ """ A }', ["E.A", "Query.a", "Query.a(b:)"]]
    ],
    "description-style" => [
      [{"style" => "inline"}, %("a" type Query { """b""" b: Int "c" c: Int d: Int }), ["Query.b"]]
    ],
    "description-format" => [
      [{}, %("lower." type Query { "Upper" a: Int "1 digit" b: Int }), ["Query capitalized"]],
      [{"capitalized" => false, "end_with_period" => true}, %("lower." type Query { "Upper" a: Int "検索。" b: Int }), ["Query.a end_with_period"]],
      [{"max_length" => 5}, %("Abcde" type Query { "Abcdef" a: Int """  Abcde  """ b: Int }), ["Query.a max_length"]],
      [{"forbidden_patterns" => ["TODO", "\\Ax"], "capitalized" => false}, %("A TODO" type Query { "xyz" a: Int "todo" b: Int }),
        ["Query forbidden_pattern", "Query.a forbidden_pattern"]],
      [{"targets" => ["fields"]}, %("lower" type Query { "lower" a("lower" b: Int): Int }), ["Query.a capitalized"]]
    ],
    "no-hashtag-description" => [
      [{}, <<~GRAPHQL, ["Query.a", "Query.b(x:)"]],
        # The queries.
        "Described." type Query {
          # First.
          a: Int
          b(
            # An argument.
            x: Int
          ): Int
          # Not next to it.

          c: Int # Behind it.
          d: Int
          # graphql-lint-disable-next-line alphabetize
          e: Int
        }
      GRAPHQL
      [{}, "type Query {\n      # Behind the field below.\n  a: Int\n}", ["Query.a"]],
      [{}, "type Query {\n                 # Behind both fields below.\nx: Int a: Int\n}", ["Query.x"]]
    ],
    "require-deprecation-reason" => [
      [{}, 'type Query { a: Int @deprecated(reason: " ") b(c: Int @deprecated): E } enum E { A @deprecated(reason: "No longer supported") B }',
        ["E.A", "Query.a", "Query.b(c:)"]],
      [{"treat_default_reason_as_missing" => false}, 'type Query { a: Int @deprecated b: Int @deprecated(reason: "") }', ["Query.b"]]
    ],
    "deprecation-reason-format" => [
      [{"min_length" => 5}, 'type Query { a: Int @deprecated(reason: "1234") b: Int @deprecated(reason: "12345") c: Int }', ["Query.a violation"]],
      [{"pattern" => "\\AUse "}, 'type Query { a: Int @deprecated(reason: "Use b") b: Int @deprecated(reason: "Gone") }', ["Query.b violation"]],
      [{"require_replacement_reference" => true}, <<~GRAPHQL,
        directive @new(size: Int) on FIELD_DEFINITION
        type Query {
          field: Int @deprecated(reason: "Use `ok`.")
          coordinate: Int @deprecated(reason: "Use `Query.ok(id:)`.")
          type: Int @deprecated(reason: "Use `Other`.")
          directive: Int @deprecated(reason: "Use `@new(size:)`.")
          nothing: Int @deprecated(reason: "Use ok.")
          one_of_two: Int @deprecated(reason: "Use `ok` or `gone`.")
          chain: Int @deprecated(reason: "Use `field`.")
          ok(id: ID, a: Int @deprecated(reason: "Use `id`."), b: Int @deprecated(reason: "Use `ok`."), c: Int @deprecated(reason: "Use `ab`.")): Int
        }
        type Other { a: Int }
      GRAPHQL
        ["Query.chain missing_replacement", "Query.nothing missing_replacement", "Query.ok(c:) missing_replacement",
          "Query.one_of_two missing_replacement"]]
    ],
    "require-deprecation-date" => [
      [{}, <<~GRAPHQL, ["Query.day violation", "Query.none violation", "Query.past overdue"]],
        type Query {
          none: Int @deprecated(reason: "Soon")
          day: Int @deprecated(reason: "2027-02-30")
          past: Int @deprecated(reason: "2026-11-17")
          today: Int @deprecated(reason: "2026-11-18")
          other: Int
        }
      GRAPHQL
      [{"overdue" => "off"}, 'type Query { a: Int @deprecated(reason: "2020-01-01") b: Int @deprecated }', ["Query.b violation"]],
      [{"pattern" => "after (\\S+)", "date_format" => "%d.%m.%Y"},
        'type Query { a: Int @deprecated(reason: "after 01.12.2026") b: Int @deprecated(reason: "after 1.1.2027") c: Int @deprecated(reason: "after 01.12.2025") }',
        ["Query.b violation", "Query.c overdue"]]
    ],
    "mutation-payload-type" => [
      [{}, "type Query { a: Int } type Mutation { syncCRM: SyncCRMPayload ssoSave: SSOSavePayload runJob: RunjobPayload } " \
        "type SyncCRMPayload { a: Int } type SSOSavePayload { a: Int } type RunjobPayload { a: Int }", ["Mutation.runJob name"]],
      [{}, <<~GRAPHQL, ["Mutation.a name", "Mutation.a shared", "Mutation.b name", "Mutation.b shared", "Mutation.c list", "Mutation.d kind", "Mutation.e kind"]],
        type Query { a: Int }
        type Mutation { a: Ack b: Ack c: [CPayload] d: Int e: EPayload f: FPayload! }
        type Ack { ok: Int } type CPayload { ok: Int } interface EPayload { ok: Int } type FPayload { ok: Int }
      GRAPHQL
      [{"allowed_kinds" => %w[object interface], "allow_list" => true, "naming" => "{FieldName}Result", "unique" => false},
        "type Query { a: Int } type Mutation { a: [AResult] b: BResult c: AResult } type AResult { a: Int } interface BResult { a: Int }",
        ["Mutation.c name"]],
      [{"nullability" => "non_null"}, "type Query { a: Int } type Mutation { a: APayload b: BPayload! } type APayload { a: Int } type BPayload { a: Int }",
        ["Mutation.a nullability"]],
      [{"nullability" => "nullable"}, "type Query { a: Int } type Mutation { a: APayload b: BPayload! } type APayload { a: Int } type BPayload { a: Int }",
        ["Mutation.b nullability"]]
    ],
    "mutation-input-argument" => [
      [{}, "type Query { a: Int } type Mutation { syncCRM(input: SyncCRMInput!): Int runJob(input: RunjobInput!): Int } " \
        "input SyncCRMInput { a: Int } input RunjobInput { a: Int }", ["Mutation.runJob"]],
      [{}, <<~GRAPHQL, ["Mutation.extra", "Mutation.list", "Mutation.name", "Mutation.nullable", "Mutation.scalar"]],
        type Query { a(b: Int): Int }
        type Mutation {
          none: Int
          nullable(input: NullableInput): Int
          name(input: OtherInput!): Int
          list(input: [ListInput!]!): Int
          scalar(input: ID!): Int
          extra(input: ExtraInput!, id: ID): Int
          fine(input: FineInput!): Int
        }
        input NullableInput { a: Int } input OtherInput { a: Int } input ListInput { a: Int } input ExtraInput { a: Int } input FineInput { a: Int }
      GRAPHQL
      [{"argument_name" => "with", "type_naming" => "{FieldName}Args", "require_non_null" => false, "additional_arguments" => ["id"], "allow_no_arguments" => false},
        "type Query { a: Int } type Mutation { a(with: AArgs, id: ID): Int b(input: BArgs): Int c: Int } input AArgs { a: Int } input BArgs { a: Int }",
        ["Mutation.b", "Mutation.c"]]
    ],
    "mutation-payload-fields" => [
      [{"required_fields" => [{"name" => "errors"}, {"name" => "ok", "type" => "Boolean!"}], "forbidden_fields" => ["status"]},
        "type Query { a: Int } type Mutation { a: APayload b: BPayload c: Int } type APayload { errors: Int ok: Boolean } type BPayload { ok: Boolean! status: Int }",
        ["APayload required", "BPayload forbidden", "BPayload required"]],
      [{"require_query_field" => true},
        "type Query { a: Int } type Mutation { a: A b: B c: C d: B } type A { any: Query! } type B { query: Int } type C { query: [Query] }",
        ["B query", "C query"]]
    ],
    "pagination-arguments" => [
      [{}, "scalar Cursor enum E { A } type Query { a(first: Int, after: ID): AConnection b(first: Int, after: Cursor!): AConnection " \
        "c(first: Int, after: Int): AConnection d(first: Int, after: [ID]): AConnection e(first: Int, after: E): AConnection } type AConnection { a: Int }",
        ["Query.c", "Query.d", "Query.e"]],
      [{"direction" => "forward"}, "type Query { a(first: Int, after: String): AConnection b(last: Int, before: String): AConnection } type AConnection { a: Int }", ["Query.b"]],
      [{"direction" => "backward"}, "type Query { a(first: Int, after: String): AConnection b(last: Int, before: String): AConnection } type AConnection { a: Int }", ["Query.a"]],
      [{"direction" => "both"},
        "type Query { a(first: Int, after: String): AConnection b(first: Int, after: String, last: Int, before: String): AConnection } type AConnection { a: Int }", ["Query.a"]],
      [{"count_type" => "Count", "cursor_type" => "Cursor", "argument_names" => {"first" => "limit"}},
        "scalar Count scalar Cursor type Query { a(limit: Count, after: Cursor): AConnection b(first: Count, after: Cursor): AConnection c(limit: Int, after: Cursor): AConnection " \
        "d(limit: [Count], after: Cursor): AConnection } type AConnection { a: Int }", ["Query.b", "Query.c", "Query.d"]],
      [{"targets" => {"return_type_pattern" => "*Page", "coordinates" => ["Query.c"]}},
        "type Query { a: APage b: AConnection c: Int } type APage { a: Int } type AConnection { a: Int }", ["Query.a", "Query.c"]]
    ],
    "no-unpaginated-list" => [
      [{}, "#{USERS} type Query { a: [User!]! b: UserConnection c: [E] } enum E { A } type UserConnection { edges: [UserEdge] nodes: [User] } type UserEdge { related: [User] }", ["Query.a"]],
      [{}, "#{USERS} type Query { errors: [User] userErrors: [User] terrors: [User] }", ["Query.terrors"]],
      [{"element_kinds" => ["enum"], "allow" => ["Query.b"]}, "#{USERS} type Query { a: [E] b: [E] c: [User] } enum E { A }", ["Query.a"]],
      [{"connection_pattern" => "*Page"}, "#{USERS} type Query { a: UserPage b: UserConnection } type UserPage { a: [User] } type UserConnection { a: [User] }", ["UserConnection.a"]]
    ],
    "connection-type-structure" => [
      [{}, <<~GRAPHQL, ["AConnection", "BConnection", "CConnection", "DConnection"]],
        #{USERS}
        type Query { a: AConnection b: BConnection c: CConnection d: DConnection e: EConnection }
        type AConnection { pageInfo: PageInfo! }
        type BConnection { edges: UserEdge pageInfo: PageInfo! }
        type CConnection { edges: [User] pageInfo: PageInfo! }
        interface DConnection { edges: [UserEdge] pageInfo: PageInfo! }
        type EConnection { edges: [UserEdge!]! pageInfo: PageInfo! }
        type UserEdge { node: User }
      GRAPHQL
      [{"connection_pattern" => "*Page", "edges_field" => "items", "edge_pattern" => "*Item", "page_info_field" => "info", "require_nodes_field" => true, "require_total_count" => true},
        <<~GRAPHQL, ["BPage", "CPage", "DPage"]]
          #{USERS}
          type Query { a: APage b: BPage c: CPage d: DPage }
          type APage { items: [UserItem] info: PageInfo! nodes: [User] totalCount: Int! }
          type BPage { items: [UserItem] info: PageInfo! totalCount: Int! }
          type CPage { items: [UserItem] info: PageInfo! nodes: [User] totalCount: Int }
          type DPage { edges: [UserItem] pageInfo: PageInfo! nodes: [User] totalCount: Int! }
          type UserItem { node: User }
        GRAPHQL
    ],
    "edge-type-structure" => [
      [{}, "scalar Cursor type Query { a: AEdge b: BEdge c: CEdge d: DEdge e: EEdge } type AEdge { cursor: String node: ID } type BEdge { cursor: ID! node: ID } " \
        "type CEdge { cursor: Cursor node: ID } type DEdge { cursor: Float! node: ID } type EEdge { cursor: [String!]! node: ID }", ["DEdge", "EEdge"]],
      [{}, <<~GRAPHQL, ["AEdge", "BEdge", "CEdge"]],
        #{USERS}
        type Query { a: AEdge b: BEdge c: CEdge d: DEdge e: User }
        type AEdge { node: User } type BEdge { cursor: String! } interface CEdge { cursor: String! node: User } type DEdge { cursor: String! node: User! }
      GRAPHQL
      [{"cursor_types" => ["ID!", "Cursor"], "node_kinds" => ["object"], "match_node_name" => true}, <<~GRAPHQL, ["AEdge", "BEdge", "CEdge"]],
        #{USERS} scalar Cursor
        type Query { a: AEdge b: BEdge c: CEdge d: UserEdge }
        type AEdge { cursor: ID! node: User } type BEdge { cursor: ID! node: Int } type CEdge { cursor: String! node: C } type C { a: Int }
        type UserEdge { cursor: Cursor node: User }
      GRAPHQL
      [{"node_must_implement" => "Node"}, <<~GRAPHQL, ["AEdge"]],
        type Query { a: AEdge b: BEdge c: CEdge }
        interface Node { id: ID } interface Named implements Node { id: ID }
        type A { id: ID } type B implements Node { id: ID } type C implements Named & Node { id: ID }
        type AEdge { cursor: String! node: A } type BEdge { cursor: String! node: B } type CEdge { cursor: String! node: C }
      GRAPHQL
      [{"node_must_implement" => "Node"}, "type Query { a: AEdge } interface Named { id: ID } type A implements Named { id: ID } type AEdge { cursor: String! node: A }", ["AEdge"]]
    ],
    "page-info-structure" => [
      [{}, "type Query { a: Int }", []],
      [{}, "type Query { a: AConnection } type AConnection { a: Int } type PageInfo { hasNextPage: Boolean hasPreviousPage: Boolean! startCursor: String endCursor: String }", ["PageInfo violation"]],
      [{"type_name" => "Paging"}, "#{USERS} type Query { a: AConnection } type AConnection { a: Int }", ["AConnection missing"]],
      [{"cursor_nullable" => false}, "#{USERS} type Query { a: AConnection } type AConnection { a: Int }", ["PageInfo violation"]]
    ],
    "strict-id-in-types" => [
      [{}, "#{USERS} type Query { a: APayload b: AConnection c: AEdge d: B e: I } type APayload { a: Int } type AConnection { a: Int } type AEdge { a: Int } type B { a: Int } interface I { a: Int }", ["B missing"]],
      [{"accepted_names" => %w[id uuid], "accepted_types" => ["ID!", "Int!"]},
        "#{USERS} type Query { a: A b: B c: C } type A { uuid: Int! } type B { id: ID! uuid: ID! } type C { id: ID }", ["B violation", "C missing"]],
      [{"exclude_suffixes" => ["Ref"], "exclude" => ["A*"]}, "#{USERS} type Query { a: A b: BRef c: CEdge } type A { a: Int } type BRef { a: Int } type CEdge { a: Int }", ["CEdge missing", "PageInfo missing"]]
    ],
    "no-unreachable-types" => [
      [{}, "directive @unused on FIELD type Query { a: Int }", []],
      [{"ignore" => ["Lost*"]}, "type Query { a: Int } type Lost1 { a: Int } type Other { a: Int }", ["Other violation"]],
      [{"check_directives" => true, "ignore" => ["@kept"]}, <<~GRAPHQL, ["@unused unused"]]
        directive @unused on FIELD_DEFINITION directive @kept on FIELD_DEFINITION directive @used on FIELD_DEFINITION
        directive @enum on ENUM_VALUE directive @arg on ARGUMENT_DEFINITION directive @schema on SCHEMA directive @input on INPUT_FIELD_DEFINITION
        directive @type on OBJECT
        schema @schema { query: Query }
        type Query @type { a(b: I @arg): E @used } enum E { A @enum } input I { a: Int @input }
      GRAPHQL
    ],
    "alphabetize" => [
      [{}, "directive @d(b: Int a: Int) on FIELD type Query { a(d: I c: Int): E } enum E { B A } input I { z: Int y: Int }", ["@d(b:)", "E.B", "I.z", "Query.a(d:)"]],
      [{"targets" => ["enum_values"]}, "type Query { b: E a: E } enum E { B A }", ["E.B"]],
      [{}, "type Query { a: Int B: Int c: Int }", []],
      [{"order" => "lexicographical"}, "type Query { a: Int B: Int c: Int }", ["Query.a"]],
      [{"groups" => ["id", "*", "z*"]}, "type Query { id: Int zz: Int a: Int }", ["Query.zz"]],
      [{"groups" => ["id", "node*"]}, "type Query { id: Int nodeB: Int a: Int }", []]
    ],
    "root-field-nullability" => [
      [{}, "schema { query: Query mutation: M subscription: S } type Query { a: User b: [Int!] } type User { id: ID! } type M { a: Int! } type S { a: Int! }", ["M.a"]],
      [{"mode" => "non_null", "roots" => ["subscription"]}, "schema { query: Query subscription: S } type Query { a: Int } type S { a: Int! b: [Int!] }", ["S.b"]]
    ],
    "directive-usage" => [
      [{"requirements" => [{"directive" => "d", "action" => "require"}]},
        "directive @d(n: Int) on SCALAR | INPUT_OBJECT | FIELD_DEFINITION | ARGUMENT_DEFINITION scalar S type Query { a(i: I): S } input I { a: Int } enum E { A }",
        ["@d(n:) required", "I required", "Query.a required", "Query.a(i:) required", "S required"]],
      [{"requirements" => [{"directive" => "d", "action" => "require"}]},
        "directive @d on INTERFACE | ENUM_VALUE | INPUT_FIELD_DEFINITION type Query { a(i: I): E } interface N { a: Int } input I { a: Int } enum E { A }",
        ["E.A required", "I.a required", "N required"]],
      [{"requirements" => [{"directive" => "d", "action" => "forbid", "kinds" => ["enum_value"]}]},
        "directive @d on ENUM_VALUE | FIELD_DEFINITION type Query { a: E @d } enum E { A @d B }", ["E.A forbidden"]],
      [{"requirements" => [{"directive" => "d", "action" => "require", "kinds" => ["object_type"]}]},
        "directive @d on OBJECT type Query { a: A } type A @d { a: E } enum E { A }", ["Query required"]],
      [{"requirements" => [{"directive" => "d", "action" => "require", "targets" => ["Query.a", "Query.b", "Query.c"], "arguments" => {"n" => "\\A[1-9]"}, "message" => "Say how much"}]},
        "directive @d(n: Int) repeatable on FIELD_DEFINITION type Query { a: Int @d(n: 0) @d(n: 2) b: Int @d c: Int @d(n: 0) d: Int }", ["Query.b custom", "Query.c custom"]]
    ]
  }.freeze

  CASES.each do |rule, examples|
    define_method("test_#{rule.tr("-", "_")}") do
      several = GraphQL::SchemaLint::BUILTINS.fetch(rule).messages.size > 1 && rule != "naming-convention"
      examples.each do |options, sdl, expected|
        diagnostics = lint(rule, options, sdl).diagnostics
        found = diagnostics.map { |item| [item.coordinate, (item.message_key if several)].compact.join(" ") }
        assert_equal expected.sort, found.sort, "#{options} #{sdl}"
      end
    end
  end

  def test_suggestions_name_the_expected_definition
    roots = "type Query { a: Int }"
    {
      ["mutation-input-argument", {}, "#{roots} type Mutation { save(id: ID): Int }"] =>
        "Use `input: SaveInput!` and keep only permitted additional arguments.",
      ["mutation-input-argument", {"type_naming" => nil, "require_non_null" => false}, "#{roots} type Mutation { save(input: Data, id: ID): Int } input Data { a: Int }"] =>
        "Use `input: Data` and keep only permitted additional arguments.",
      ["mutation-input-argument", {"type_naming" => nil}, "#{roots} type Mutation { save(input: ID): Int }"] =>
        "Use `input: SaveInput!` and keep only permitted additional arguments.",
      ["mutation-payload-type", {"naming" => "{FieldName}Result"}, "#{roots} type Mutation { save: Int }"] => "Return a dedicated payload such as `SaveResult`.",
      ["mutation-payload-type", {"naming" => nil}, "#{roots} type Mutation { save: Int }"] => "Return a dedicated payload such as `SavePayload`.",
      ["root-field-nullability", {}, "type Query { a: [Int!]! }"] => "Change the return type to `[Int!]`.",
      ["root-field-nullability", {"mode" => "non_null"}, "type Query { a: [Int!] }"] => "Change the return type to `[Int!]!`.",
      ["no-typename-prefix", {}, "type Query { a: User } type User { userFullName: Int }"] => "Remove the type name prefix and use a name such as `fullName`.",
      ["no-typename-prefix", {}, "type Query { a: User } type User { user: Int }"] => "Remove the type name prefix and use a name such as `name`.",
      ["naming-convention", {}, "type Query { user_name: Int }"] => "Choose a name such as `userName`.",
      ["alphabetize", {}, "type Query { b: Int a: Int }"] => "Put `a` before it.",
      ["naming-convention", {"fields" => {"style" => "camelCase", "forbidden_names" => ["userName"]}}, "type Query { user_name: Int }"] =>
        "Choose a name that matches the configured convention for this element.",
      ["strict-id-in-types", {}, "type Query { a: A } type A { id: ID }"] =>
        "Add the field `id: ID!`, or exclude the type if its objects have no identity.",
      ["strict-id-in-types", {"accepted_names" => %w[id uuid]}, "type Query { a: A } type A { id: ID! uuid: ID! }"] =>
        "Keep one identifier with an accepted name and type.",
      ["mutation-payload-fields", {"required_fields" => [{"name" => "errors"}]}, "#{roots} type Mutation { a: A } type A { ok: Int }"] =>
        "Add `errors` to the payload.",
      ["mutation-payload-fields", {"required_fields" => [{"name" => "ok", "type" => "Boolean!"}]}, "#{roots} type Mutation { a: A } type A { ok: Int }"] =>
        "Add `ok: Boolean!` to the payload.",
      ["page-info-structure", {}, "type Query { a: AConnection } type AConnection { a: Int } interface PageInfo { hasNextPage: Boolean! hasPreviousPage: Boolean! startCursor: String endCursor: String }"] =>
        "Define a page info object with these members: object type.",
      ["pagination-arguments", {"direction" => "both"}, "type Query { a(first: Int, after: Int): AConnection } type AConnection { a: Int }"] =>
        "Add or correct these arguments: after: String, last: Int, before: String."
    }.each do |(rule, options, sdl), suggestion|
      assert_equal [suggestion], lint(rule, options, sdl).diagnostics.map(&:suggestion)
    end
  end

  def test_overdue_sets_the_severity
    result = lint("require-deprecation-date", {"overdue" => "info"}, 'type Query { a: Int @deprecated(reason: "2020-01-01") }')
    assert_equal [:info], result.diagnostics.map(&:severity)
  end

  def test_reads_the_date_from_an_argument
    result = lint("require-deprecation-date", {"source" => "argument", "argument" => "on"}, <<~GRAPHQL)
      directive @deprecated(reason: String = "No longer supported", on: String) on FIELD_DEFINITION
      type Query { a: Int @deprecated(on: "2027-01-01") b: Int @deprecated(reason: "2027-01-01") c: Int @deprecated(on: "2025-01-01") }
    GRAPHQL
    dates = result.diagnostics.select { |item| item.rule_id == "require-deprecation-date" }
    assert_equal [["Query.b", :violation], ["Query.c", :overdue]], dates.map { |item| [item.coordinate, item.message_key.to_sym] }
  end

  def test_checks_only_the_connections_that_the_pattern_names
    sdl = "type Query { a: UserConnection b: UserPage } type UserConnection { a: Int } type UserPage { a: Int }"
    result = lint("connection-type-structure", {"connection_pattern" => "*Page"}, sdl)
    assert_equal ["UserPage"], result.diagnostics.map(&:coordinate)
  end

  def test_rejects_requirements_that_cannot_be_checked
    valid = {"directive" => "deprecated", "action" => "forbid"}
    [valid.merge("action" => "deny"), valid.except("directive"), valid.merge("target" => ["Query"]), valid.merge("targets" => "Query"),
      valid.merge("arguments" => {"reason" => 1}), valid.merge("arguments" => {"reason" => "("}), valid.merge("message" => 1)].each do |requirement|
      result = lint("directive-usage", {"requirements" => [requirement]}, "type Query { a: Int }")
      assert_equal [2, ["core/config-error"]], [result.exit_status, result.diagnostics.map(&:rule_id)], requirement.to_s
    end
    result = lint("directive-usage", {"requirements" => [valid, "deprecated"]}, "type Query { a: Int }")
    assert_equal "directive-usage.requirements[1] must specify a directive and a require or forbid action.", result.diagnostics.fetch(0).message
  end

  def test_rejects_required_fields_that_are_not_a_name_and_a_type
    ["errors", {"type" => "Int"}, {"name" => 1}, {"name" => "errors", "type" => 1}, {"name" => "errors", "kind" => "Int"}].each do |field|
      result = lint("mutation-payload-fields", {"required_fields" => [{"name" => "ok"}, field]}, "type Query { a: Int }")
      assert_equal [2, ["mutation-payload-fields.required_fields must contain name/type mappings."]],
        [result.exit_status, result.diagnostics.map(&:message)], field.to_s
    end
  end

  def test_leaves_out_what_the_prelude_defines
    Tempfile.create(["prelude", ".graphql"]) do |file|
      file.write(<<~GRAPHQL)
        extend type Query { b_c: Int }
        extend input I { b_c: Int }
        extend enum E { b_c }
        type AConnection { b_c(d_e: Int): Int }
        type PageInfo { b_c: Int }
        directive @b_c(d_e: Int) on FIELD
      GRAPHQL
      file.flush
      sdl = "type Query { a_b(i: I): E c: AConnection d: BConnection } input I { a_b: Int } enum E { a } type BConnection { c: Int }"
      {"naming-convention" => %w[E.a I.a_b Query.a_b], "connection-type-structure" => %w[BConnection], "page-info-structure" => []}.each do |rule, expected|
        assert_equal expected, lint(rule, {}, sdl, prelude: [file.path]).diagnostics.map(&:coordinate).sort, rule
      end
    end
  end

  def test_a_paginated_field_makes_its_type_a_connection
    settings = {"connection-type-structure" => true, "pagination-arguments" => {options: {targets: {coordinates: ["Query.a"]}}}}
    sdl = "type Query { a(first: Int, after: String): Items b: Other } type Items { a: Int } type Other { a: Int }"
    assert_equal [%w[connection-type-structure Items]], run_rules(settings, sdl).diagnostics.map { |item| [item.rule_id, item.coordinate] }
  end

  private

  def lint(rule, options, sdl, **schema)
    run_rules({rule => {options: options}}, sdl, **schema)
  end

  def run_rules(rules, sdl, **schema)
    Tempfile.create(["schema", ".graphql"]) do |file|
      file.write(sdl)
      file.flush
      GraphQL::SchemaLint.run(config: {
        version: 1, extends: [], today: "2026-11-18", schema: {sources: [file.path], **schema}, rules: rules
      })
    end
  end
end
