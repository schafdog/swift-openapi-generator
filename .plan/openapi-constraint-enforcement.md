# Plan: Spec-driven constraint enforcement in swift-openapi-generator (opt-in feature flag)

## Problem
`swift-openapi-generator` reads `minimum`/`maximum`/`minLength`/`maxLength`/`minItems`/`maxItems`
from an OpenAPI document but **drops them**: the generated Swift `Codable` types only enforce
`required` and `additionalProperties: false`. So the numeric/length bounds defined in the spec have
to be re-implemented by hand in every consumer.

The goal: have the **generator** emit constraint checks into the generated `init(from:)` decoders,
gated by an **opt-in feature flag** so existing consumers see zero change until they enable it.

## Target
**This fork** of `swift-openapi-generator` (branch `main` @ `af9a2a1`). All work happens here.
PR is opened against `apple/swift-openapi-generator` upstream from this fork.

Verified against this fork's current `main`:
- `FeatureFlag` enum (`Sources/_OpenAPIGeneratorCore/FeatureFlags.swift`) has only `case empty`.
- `BinaryOperator` enum (`Sources/_OpenAPIGeneratorCore/Layers/StructuredSwiftRepresentation.swift`)
  has only `==`, `+=`, `...`, `||` — no comparison operators.
- `translateStructBlueprintCustomDecoder(properties:trailingCodeBlocks:)` unchanged.
- `assertSchemasTranslation(_:featureFlags:)` helper in `SnippetBasedReferenceTests.swift` threads a
  `FeatureFlags` through and asserts generated Swift matches a string.

## Design

The upstream already has the exact opt-in mechanism for pre-release behavior: the `FeatureFlag` enum
is parsed from the YAML config's `featureFlags` array (`_UserConfig.featureFlags` →
`GenerateOptions.resolvedFeatureFlags` → `Config.featureFlags`), and is available on every
`FileTranslator` as `config.featureFlags`. We add one new case and gate the new emission on it.
No new config plumbing is needed — the YAML path already works.

### 1. New feature flag — `FeatureFlags.swift`
Add a case to `FeatureFlag`:
```swift
public enum FeatureFlag: String, Hashable, Codable, CaseIterable, Sendable {
    case empty
    /// Emit constraint checks (minimum/maximum/minLength/maxLength/minItems/maxItems)
    /// into generated decoders. Pre-release; opt-in via `featureFlags` in config.
    case runtimeConstraintChecks
}
```
`ExpressibleByArgument` (in `Extensions.swift`) + `prettyListing` already handle the rest.

### 2. Carry constraints on `PropertyBlueprint` — `StructBlueprint.swift`
Add a small value type describing the inline primitive constraints (only those that apply to the
property's *own* inline schema; `$ref` properties defer to the referenced type's own decoder):
```swift
struct ValueConstraints: Equatable {
    var minimum: Double?               // integer/number; nil = unspecified
    var exclusiveMinimum: Bool         // see normalization note below; default false
    var maximum: Double?
    var exclusiveMaximum: Bool
    var minLength: Int?
    var maxLength: Int?
    var minItems: Int?
    var maxItems: Int?
}
```
Add `var constraints: ValueConstraints? = nil` to `PropertyBlueprint`. Defaults to nil ⇒ no checks
emitted (the existing behavior for every property, preserving backward compatibility).

**Note on `Double` storage vs OpenAPIKit's bound types.** OpenAPIKit exposes two distinct bound
types: `IntegerContext.Bound.value` is `Int`, `NumericContext.Bound.value` (for `type: number`)
is `Double`. Storing both as `Double` internally is correct for *emission* — whole-valued doubles
render as integer literals (e.g. `999`), so `Int < 999` compiles. This is not an open decision; it
falls out of the OpenAPIKit API. When populating from an `integerContext`, convert via
`Double(bound.value)`; the value is always exactly representable as a `Double` for realistic bounds.

**`exclusiveMinimum`/`exclusiveMaximum` normalization.** OpenAPI 3.0 spells these as Booleans
(modifiers on `minimum`/`maximum`); 3.1 spells them as standalone numbers. OpenAPIKit absorbs the
difference into `Bound{ value, exclusive: Bool }`, so a single `Bool` field in `ValueConstraints`
is sufficient for both spec versions — emit `<`/`<=` (and `>`/`>=`) based on `exclusive`.

**`minLength`/`minItems` unspecified-vs-0.** OpenAPIKit's public `.minLength` (StringContext) and
`.minItems` (ArrayContext) are non-optional `Int` defaulting to `0`. To distinguish "not specified"
from "explicitly `minLength: 0`", read the backing via the static `StringContext._minLength(_:)`
accessor (and the `_minItems` backing on `ArrayContext`). In practice, suppress emitting a bound
when it equals the default (`minLength == 0`, `minItems == 0`) — a `count >= 0` check is dead code
and clutters the decoder.

### 3. Populate from the schema — `translateObjectStruct.swift`
At the `PropertyBlueprint(...)` construction site (inside the `.map { key, value in ... }` on the
object's `properties`, ~line 97), the loop binding `value` is the property's `JSONSchema`. Extract
constraints only when the property's schema is an **inline primitive** (not a `$ref`), using the
OpenAPIKit accessors already confirmed available:
- `value.integerContext` → `.minimum`/`.maximum` (each `Bound{ value: Int; exclusive: Bool }`)
- `value.numberContext` → `.minimum`/`.maximum` (each `Bound{ value: Double; exclusive: Bool }`)
- `value.stringContext` → `.maxLength` plus `._minLength(context)` (see note in §2: the public
  `.minLength` defaults to 0 and can't distinguish unspecified)
- `value.arrayContext` → `.maxItems` plus the `_minItems` backing (same reason)

Gate population behind `config.featureFlags.contains(.runtimeConstraintChecks)` so the blueprint is
untouched when the flag is off (defense in depth; emission is also gated).

**Scope: the property's own top-level bound only, not nested element schemas.** `isInlinable` is
true for *any* non-referenceable schema, including inline objects/arrays. This PR enforces only the
property's own top-level constraints. For an inline array property `items: { type: integer,
minimum: 0 }`, the array's own `minItems`/`maxItems` ARE checked (they live on the array property),
but the per-item `minimum: 0` is NOT — that belongs to the element type's own decoder, which
out-of-scope nested element constraints would have to generate. See "What I will NOT change".

### 4. Emit checks into the decoder — `translateCodable.swift`
`translateStructBlueprintCustomDecoder` currently builds a **flat** `assignExprs: [Expression]`
(one decode-assignment per property), maps each to `.expression($0)`, then concatenates with
`trailingCodeBlocks`. There is no per-property grouping to "append" into. To inject a check after
a given property's assignment, **restructure the property loop** from `[Expression]` to
`[CodeBlock]` per property via `flatMap`: each property emits its decode-assignment code block, then
— when `config.featureFlags.contains(.runtimeConstraintChecks)` and `property.constraints != nil` —
an additional `if`-statement code block that throws a `DecodingError.dataCorruptedError` on
violation. Keep `trailingCodeBlocks` appended after the full per-property list (unchanged). The
all-properties-empty fast path (`decodingCodeBlocks = []` when `properties.isEmpty`) is preserved.

Sketch:
```swift
let perPropertyBlocks: [CodeBlock] = properties.flatMap { property -> [CodeBlock] in
    let assign: CodeBlock = .expression(/* existing decode assignment */)
    guard config.featureFlags.contains(.runtimeConstraintChecks),
          let constraints = property.constraints else { return [assign] }
    let check = buildConstraintCheck(property, constraints)   // -> .expression(.ifStatement(...))
    return [assign, check]
}
```
For optional properties, the check's condition uses `if let value = self.foo, <violation>` so the
check only fires when a value is present. `minLength`/`maxLength` use `.count`; `minItems`/
`maxItems` use `.count` on the array.

Generated shape (example: an integer property with `minimum: 0, maximum: 999`):
```swift
self.value = try container.decode(Swift.Int.self, forKey: .value)
if self.value < 0 || self.value > 999 {
    throw DecodingError.dataCorruptedError(
        forKey: .value, in: container,
        debugDescription: "value out of range: [0-999]"
    )
}
```
For an optional `price: Int?` with `maximum: 999999999`:
```swift
self.price = try container.decodeIfPresent(Swift.Int.self, forKey: .price)
if let price = self.price, price > 999999999 {
    throw DecodingError.dataCorruptedError(forKey: .price, in: container, debugDescription: ...)
}
```

Built with the existing structured-Swift builders: `.ifStatement(ifBranch:)`, `IfBranch`,
`.binaryOperation(left:operation:right:)`, `.unaryKeyword(kind: .throw, expression:)`,
`TypeName.decodingError`. Comparison literals emitted via `.literal(.int(...))` / `.literal(.double(...))`.
`||` for combining min+max into one condition is already a `BinaryOperator` case; `a < x || a > y`
parses without parens (`||` binds looser than the comparisons).

### 5. Add comparison operators — `StructuredSwiftRepresentation.swift`
The `BinaryOperator` enum only has `==`, `+=`, `...`, `||`. Add the four missing cases so
`.binaryOperation` can emit `<`, `>`, `<=`, `>=`:
```swift
case lessThan = "<"
case greaterThan = ">"
case lessThanOrEqual = "<="
case greaterThanOrEqual = ">="
```

### 6. No runtime dependency
All checks emit plain Swift (`<`, `>`, `.count`, `DecodingError`) against the standard library —
**no new `OpenAPIRuntime` helper required**, unlike `ensureNoAdditionalProperties`. This keeps the
generator change self-contained (no coordinated runtime release).

## Tests

Two layers, both in this repo's existing test targets:

### A. Reference (snapshot) tests — `SnippetBasedReferenceTests.swift`
Use the existing `assertSchemasTranslation(_:featureFlags:)` helper, which already threads
`featureFlags` and asserts generated Swift matches a string. Add:

1. **`test_schemas_integerConstraints`** — `type: integer` with `minimum`/`maximum`/`exclusiveMinimum`,
   flag ON → assert the `if … throw DecodingError …` block is present.
2. **`test_schemas_stringLengthConstraints`** — `type: string` with `minLength`/`maxLength`, flag ON.
3. **`test_schemas_optionalNumberConstraints`** — optional `number` (`format: float`) with `maximum`
   → assert `if let … { … }` guarding.
4. **`test_schemas_arrayItemConstraints`** — `type: array` with `minItems`/`maxItems` → `.count` checks.
5. **`test_schemas_constraints_disabledByDefault`** — same schema as (1) but flag **OFF** → assert
   the decoder has **no** constraint block (proves opt-in / zero-change default).
6. **`test_schemas_constraints_ignoredForRefProperties`** — a `$ref` property → no inline check
   emitted (the referenced type owns its own decoder).

### B. Unit test — `OpenAPIGeneratorCoreTests/Translator/CommonTranslations/Test_translateCodable.swift`
A focused test on `translateStructBlueprintCustomDecoder` asserting the decoder body gains a
constraint-check code block when a constrained property is supplied with the flag on.

Two test-harness caveats the existing helpers don't cover for free:
- **`makeProperty` must carry `constraints`.** The helper in `TestUtilities.swift` builds
  `PropertyBlueprint` via `.init(originalName:typeUsage:context:)` and takes no `constraints`
  argument. Either extend `makeProperty` with a `constraints:` parameter (default nil, so existing
  callers are unaffected) or construct the blueprint inline in the test.
- **The translator must have the flag on.** The existing `_testDecoder` uses `makeTypesTranslator()`
  with the default (empty) `featureFlags`, so gated emission is off. Pass
  `featureFlags: [.runtimeConstraintChecks]` into `makeTypesTranslator` for the new test, or the
  decoder won't emit the `if` block and the assertion will fail.

**Assertion granularity.** The existing harness flattens each `CodeBlock` to a `CodeBlockInfo`
(name + kind) via `.info` — an `if` statement collapses to a single `.init(name: nil, kind: .if)`,
and a top-level `binaryOperation`/`throw` is *not* surfaced without recursing into the branch body.
So the unit test asserts at the level the harness gives: the decoder body now contains an `.if`
code block after the property's decode-assignment (whereas without constraints it contains only the
assignment). The **reference snapshot tests** (§A) are the ones that pin the exact emitted Swift
(operator spelling, debugDescription, `DecodingError` shape) — use them for precise-shape coverage,
not this unit test.

## What I will NOT change in this PR
- **Nested element/value constraints on container-of-primitive properties.** An array of constrained
  primitives (`items: { type: integer, minimum: 0 }`) or a dict with constrained primitive values
  (`additionalProperties: integer { minimum: 0 }`) currently drops the element bound, because the
  element is referenceable and becomes a plain builtin with no decoder. This is deferred to
  **Phase 2** (see below). Inline object/array elements already work — they get their own decoder.
- `pattern` (regex), `multipleOf`, `uniqueItems` — deliberately deferred; the four bounds + length/
  item counts cover the common cases. Easy to extend later.
- Enabling the flag by default — it's a behavior change (now-accepted out-of-range payloads start
  rejecting). Stays opt-in until a major version, per the `FeatureFlag` contract.

## PR preparation
1. Branch off `main`: `feat/runtime-constraint-checks`.
2. Atomic commits: (a) add `BinaryOperator` cases, (b) add `FeatureFlag` + `ValueConstraints` +
   blueprint wiring, (c) emit checks in decoder, (d) tests. Conventional commit messages.
3. Run the generator's own test suite (`swift test --filter SnippetBasedReferenceTests` and
   `Test_translateCodable`) to prove green before pushing.
4. Push the branch to `origin` (this fork) and open a PR against
   `apple/swift-openapi-generator`. `gh` is not installed locally, so provide the PR title/body
   and the `gh pr create` / web URL for the user to submit. PR body will reference the opt-in nature,
   the flag name, the supported constraints, and the deferred items.

## Build/test verification steps
- `swift build` this package.
- `swift test --filter OpenAPIGeneratorReferenceTests` — new snippet tests pass + no existing
  reference test regressed (the flag is off by default, so existing snapshots are unchanged).
- `swift test --filter Test_translateCodable` — new unit test passes.
- Spot-check: regenerate a downstream consumer's types with the flag on and eyeball that
  constrained integer/number/string/array properties now carry in-decoder bounds matching the spec.

## Implementation notes (discovered during implementation)

Three things the plan above did not anticipate, resolved during implementation:

1. **New AST node: `optionalBinding`.** The structured-Swift AST could not express `if let x = expr`
   — `valueBinding` only renders enum-case patterns (`let .foo(bar)`), and there is no `let x = expr`
   form. Optional constrained properties therefore needed a new `Expression.optionalBinding(...)` case
   (plus renderer + test-helper entries). For optional properties the check is emitted as a nested
   `if let value = self.foo { if <violation> { throw ... } }` rather than a single
   `if let value = self.foo, <violation>` (the comma-joined form isn't expressible either; the nested
   form is). See `OptionalBindingDescription`.

2. **New literal case: `.double`.** `LiteralDescription` had only `string`/`int`/`bool`/`nil`/`array` —
   no floating-point literal. Fractional bounds (e.g. `maximum: 99.5`) required adding
   `LiteralDescription.double(Double)` (+ renderer + convenience + test-helper). Whole-valued bounds
   are still routed to `.int` so `Int < 999` compiles.

3. **Custom decoder forced for `.synthesized` when constraints exist.** The decoder only becomes custom
   for non-`.synthesized` strategies; a typical schema with constraints but no `additionalProperties`
   key has strategy `.synthesized` → compiler-synthesized Codable → constraints silently unenforced.
   `translateStructBlueprintDecoder` now emits a constraint-only custom decoder (no
   additional-properties handling) when the flag is on and a property carries constraints, preserving
   the synthesized behavior of tolerating undocumented keys.

## Phase 2: nested (container-of-primitive) constraints

The PR above enforces only a property's *own* top-level bound. This section extends it to
constraints declared on the *element* of a container property. Verified against the current code by
probing the generator end-to-end; three cases arise, only one of which already works.

### What already works (no change needed)

**Inline object/array elements.** When the element schema is itself an inline object (or a
non-referenceable array), `translateArray` generates a *separate named element type* with its own
decoder. That element type flows back through `translateObjectStruct`, whose `valueConstraints(for:)`
already populates and emits checks for its properties. So:

```yaml
items:
  type: object
  properties:
    qty: { type: integer, minimum: 1 }
```

already yields a `...Payload` struct whose `init(from:)` enforces `qty >= 1`. **No new work.**

### The gap: container-of-primitive

When the element/value is a *referenceable primitive* (a builtin like `Int`/`String`/`Double`), it
becomes a plain builtin type — `array` → `[Swift.Int]`, `additionalProperties` → `[String: Swift.Int]`
— and **no element type with a decoder is generated**. The element's constraints are silently
dropped. Two sub-cases:

1. **Array of constrained primitive**, e.g. `scores: array of integer { minimum: 0, maximum: 100 }`
   → `var scores: [Swift.Int]?` with the per-element bounds lost.
2. **Dict with constrained primitive value**, e.g. `additionalProperties: integer { minimum: 0 }`
   → `var additionalProperties: [String: Swift.Int]` with the per-value bounds lost.

(Array `minItems`/`maxItems` — the array's *own* count bound — already work from Phase 1.)

### Design

Carry element-level constraints alongside the container's own. Add an optional field to
`ValueConstraints`:

```swift
struct ValueConstraints: Equatable {
    // ... existing own-bound fields ...
    /// Constraints on each element of an array, or each value of a
    /// dictionary. Only populated for inline-primitive elements/values
    /// (referenceable elements get their own decoder). Nil for non-containers.
    var element: ElementConstraints? = nil
}
```

`ElementConstraints` holds the same `minimum`/`maximum`/`minLength`/`maxLength` shape (not
`minItems`/`maxItems`, which don't apply to elements). Populate it in `valueConstraints(for:)` by
recursing into `arrayContext.items` and `additionalProperties`-schema (`objectContext`), but **only
when the element/value schema is a referenceable primitive** — non-referenceable elements already
get their own decoder (the working case above), and recursing into them would double-enforce.

Emission in `translateCodable.swift`: after the container's own checks, emit a loop that validates
each element/value against `element`. Generated shape (array of constrained integers):

```swift
self.scores = try container.decodeIfPresent([Swift.Int].self, forKey: .scores)
// container's own minItems/maxItems checks (if any) ...
if let scores = self.scores, scores.contains(where: { $0 < 0 || $0 > 100 }) {
    throw DecodingError.dataCorruptedError(
        forKey: .scores, in: container,
        debugDescription: "scores contains an element violating a declared constraint"
    )
}
```

For a dict of constrained values, iterate `additionalProperties.values`:

```swift
if self.additionalProperties.values.contains(where: { $0 < 0 || $0 > 10 }) {
    throw DecodingError.dataCorruptedError(
        forKey: .additionalProperties, in: container,
        debugDescription: "additionalProperties contains a value violating a declared constraint"
    )
}
```

Both use only existing AST nodes: `.contains(where:)` is a `functionCall` with a `trailingClosure`
(reuse the `optionalBinding` node — added in Phase 1 — to spell `where: { $0 < N }`? **No**: `$0`
shorthand is not expressible in the AST. Use a **named closure argument** instead:
`.contains(where: { element in element < 0 || element > 100 })` via
`closureInvocation(argumentNames: ["element"], body: [...])`. The closure body reuses
`violatedBoundExpressions` with `comparedValue: .identifierPattern("element")`.)

### AST considerations

- **No new AST node needed** beyond Phase 1's `optionalBinding` and `.double` literal. The closure
  is `closureInvocation` (existing); the `.contains(where:)` call is a `functionCall` with
  `trailingClosure` (existing); the violation condition reuses `violatedBoundExpressions`.
- The `contains(where:)` closure with a named `element` argument renders as
  `{ element in element < 0 || element > 100 }` — verify this renders correctly (the closure renderer
  adds `<names> in` when `argumentNames` is non-empty, which is exactly what we want here).
- `.values` on a dictionary is a plain `memberAccess`.

### Tests (Phase 2)

Add to `SnippetBasedReferenceTests.swift`:
1. **`testComponentsSchemas_arrayElementConstraints`** — `array` of constrained `integer` elements →
   assert the `contains(where:)` check is emitted with the right bounds.
2. **`testComponentsSchemas_arrayElementConstraints_stringLength`** — `array` of `string` with
   `maxLength` → element check uses `.count` on the closure arg.
3. **`testComponentsSchemas_additionalPropertiesValueConstraints`** — `additionalProperties` integer
   with `minimum`/`maximum` → `.values.contains(where:)` check.
4. **`testComponentsSchemas_nestedElementConstraints_alreadyEnforced`** — inline object element with
   a constrained property → assert the *element type's* decoder (not the container's) carries the
   check (pins that the working case isn't regressed or double-enforced).

Add to `Test_translateCodable.swift` a unit test asserting the container decoder gains a
`.contains(where:)` call (visible as a `functionCall` code block) when `element` constraints are set.

### Scope and risk

- **Behavior-preserving when off**: gated on the same `runtimeConstraintChecks` flag; element
  constraints are only populated/emitted when it's on.
- **No runtime dependency**: uses stdlib `.contains(where:)`/`.values`, same as Phase 1.
- **Double-enforcement risk**: the populate step must skip non-referenceable elements (which own
  their own decoder). A guarded check `if typeMatcher.isReferenceable(items)` (or the inverse of the
  existing `isInlinable` branch in `translateArray`) keeps this safe — verify with test (4) above.
- **Deferred still**: `pattern`/`multipleOf`/`uniqueItems` on elements; nested containers of
  containers (array of arrays) — recurse only one level for now; a `uniqueItems` check would need
  an O(n²) or `Set`-based emission, out of scope.

