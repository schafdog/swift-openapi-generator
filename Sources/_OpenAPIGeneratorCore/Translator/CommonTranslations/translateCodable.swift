//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftOpenAPIGenerator open source project
//
// Copyright (c) 2023 Apple Inc. and the SwiftOpenAPIGenerator project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftOpenAPIGenerator project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//
import OpenAPIKit
import Foundation

extension FileTranslator {

    // MARK: - Struct encoder and decoder

    /// Returns a declaration of a custom decoder initializer.
    /// - Parameters:
    ///   - strategy: The strategy of the requested Codable implementation.
    ///   - properties: The properties of the structure.
    /// - Returns: A declaration; nil if the decoder should be synthesized.
    func translateStructBlueprintDecoder(
        strategy: StructBlueprint.OpenAPICodableStrategy,
        properties: [PropertyBlueprint],
        objectConstraints: ValueConstraints? = nil
    ) -> Declaration? {
        let knownKeys = properties.map(\.originalName)
        let knownKeysFunctionArg = FunctionArgumentDescription(
            label: "knownKeys",
            expression: .literal(.array(knownKeys.map { .literal($0) }))
        )
        switch strategy {
        case .synthesized:
            // When constraint checks are enabled and at least one property
            // carries constraints, emit a custom decoder to host the checks —
            // even though the Codable strategy would otherwise be synthesized.
            // No additional-properties handling is added, so the synthesized
            // behavior (tolerating undocumented keys) is preserved.
            let propertyConstraintBlocks = propertyConstraintBlocks(
                enabled: config.featureFlags.contains(.runtimeConstraintChecks),
                properties: properties
            )
            if !propertyConstraintBlocks.isEmpty || hasObjectConstraintsVerification(objectConstraints) {
                return translateStructBlueprintCustomDecoder(
                    properties: properties,
                    trailingCodeBlocks: propertyConstraintBlocks,
                    objectConstraints: objectConstraints
                )
            }
            return nil
        case .enforcingNoAdditionalProperties:
            return translateStructBlueprintCustomDecoder(
                properties: properties,
                trailingCodeBlocks: [
                    .expression(
                        .try(
                            .identifierPattern("decoder").dot("ensureNoAdditionalProperties")
                                .call([knownKeysFunctionArg])
                        )
                    )
                ],
                objectConstraints: objectConstraints
            )
        case .allowingAdditionalProperties:
            return translateStructBlueprintCustomDecoder(
                properties: properties,
                trailingCodeBlocks: [
                    .expression(
                        .assignment(
                            left: .identifierPattern(Constants.AdditionalProperties.variableName),
                            right: .try(
                                .identifierPattern("decoder").dot("decodeAdditionalProperties")
                                    .call([knownKeysFunctionArg])
                            )
                        )
                    )
                ],
                objectConstraints: objectConstraints
            )
        case .allOf(propertiesIsKeyValuePairSchema: let isKeyValuePairs):
            return translateStructBlueprintAllOfDecoder(properties: Array(zip(properties, isKeyValuePairs)))
        case .anyOf(propertiesIsKeyValuePairSchema: let isKeyValuePairs):
            return translateStructBlueprintAnyOfDecoder(properties: Array(zip(properties, isKeyValuePairs)))
        }
    }

    /// Returns a declaration of a custom encoder function.
    /// - Parameters:
    ///   - strategy: The strategy of the requested Codable implementation.
    ///   - properties: The properties of the structure.
    /// - Returns: A declaration; nil if the encoder should be synthesized.
    func translateStructBlueprintEncoder(
        strategy: StructBlueprint.OpenAPICodableStrategy,
        properties: [PropertyBlueprint]
    ) -> Declaration? {
        switch strategy {
        case .synthesized, .enforcingNoAdditionalProperties: return nil
        case .allowingAdditionalProperties:
            return translateStructBlueprintCustomEncoder(
                properties: properties,
                trailingCodeBlocks: [
                    .expression(
                        .try(
                            .identifierPattern("encoder").dot("encodeAdditionalProperties")
                                .call([
                                    .init(
                                        label: nil,
                                        expression: .identifierPattern(Constants.AdditionalProperties.variableName)
                                    )
                                ])
                        )
                    )
                ]
            )
        case .allOf(propertiesIsKeyValuePairSchema: let isKeyValuePairs):
            return translateStructBlueprintAllOfEncoder(properties: Array(zip(properties, isKeyValuePairs)))
        case .anyOf(propertiesIsKeyValuePairSchema: let isKeyValuePairs):
            return translateStructBlueprintAnyOfEncoder(properties: Array(zip(properties, isKeyValuePairs)))
        }
    }

    // MARK: - Custom encoder and decoder

    /// Returns a declaration of a decoder implementation.
    /// - Parameters:
    ///   - properties: The properties to decode.
    ///   - trailingCodeBlocks: Additional code blocks to add at the end of
    ///   the body of the decoder initializer, before the object-level
    ///   constraint check.
    ///   - objectConstraints: Object-level constraints (`minProperties` /
    ///   `maxProperties`) declared on the structure's own schema, or nil.
    /// - Returns: A declaration representing the custom decoder implementation.
    func translateStructBlueprintCustomDecoder(
        properties: [PropertyBlueprint],
        trailingCodeBlocks: [CodeBlock] = [],
        objectConstraints: ValueConstraints? = nil
    ) -> Declaration {
        let containerVarDecl: Declaration = .decoderContainerOfKeysVar()
        let perPropertyBlocks: [CodeBlock] = properties.flatMap { property -> [CodeBlock] in
            let typeUsage = property.typeUsage
            let assign: CodeBlock = .expression(
                .assignment(
                    left: .selfDot(property.swiftSafeName),
                    right: .try(
                        .identifierPattern("container").dot("decode\(typeUsage.isOptional ? "IfPresent" : "")")
                            .call([
                                .init(
                                    label: nil,
                                    expression: .identifierType(typeUsage.withOptional(false)).dot("self")
                                ), .init(label: "forKey", expression: .dot(property.swiftSafeName)),
                            ])
                    )
                )
            )
            guard config.featureFlags.contains(.runtimeConstraintChecks), let constraints = property.constraints,
                !constraints.isEmpty
            else { return [assign] }
            return [assign] + constraintCheckCodeBlocks(for: property, constraints: constraints)
        }
        let decodingCodeBlocks: [CodeBlock]
        if !properties.isEmpty {
            decodingCodeBlocks = [.declaration(containerVarDecl)] + perPropertyBlocks
        } else {
            decodingCodeBlocks = []
        }
        // The object-level check counts *present* keys, so it needs its own
        // keyed container even when the object declares no properties.
        let needsObjectCheck = hasObjectConstraintsVerification(objectConstraints)
        let containerForObjectCheck: [CodeBlock] =
            (properties.isEmpty && needsObjectCheck) ? [.declaration(containerVarDecl)] : []
        let objectCheckBlocks: [CodeBlock] =
            needsObjectCheck
            ? [
                .expression(
                    objectConstraintCheckExpression(
                        constraints: objectConstraints!,
                        propertyCount: .identifierPattern("container").dot("allKeys").dot("count")))
            ]
            : []
        return decoderInitializer(
            body: decodingCodeBlocks + trailingCodeBlocks + containerForObjectCheck + objectCheckBlocks
        )
    }

    /// Whether an object-level constraint check should be emitted.
    func hasObjectConstraintsVerification(_ constraints: ValueConstraints?) -> Bool {
        guard config.featureFlags.contains(.runtimeConstraintChecks), let constraints else { return false }
        return constraints.minProperties != nil || constraints.maxProperties != nil
    }

    /// Returns the per-property constraint-check blocks for a synthesized
    /// decoder — the blocks that force a custom decoder to be emitted.
    func propertyConstraintBlocks(enabled: Bool, properties: [PropertyBlueprint]) -> [CodeBlock] {
        guard enabled else { return [] }
        return properties.flatMap { property -> [CodeBlock] in
            guard let constraints = property.constraints, !constraints.isEmpty else { return [] }
            return constraintCheckCodeBlocks(for: property, constraints: constraints)
        }
    }

    /// Returns an `if` statement that throws when the number of properties in
    /// the decoded object violates `minProperties` / `maxProperties`.
    ///
    /// Unlike a property constraint, this is reported with
    /// `DecodingError.dataCorruptedError(forKey:in:)` against a synthetic key
    /// (`.init(stringValue:)` is not available on the generated `CodingKeys`
    /// enum), so it is anchored at the decoder's `codingPath` via the
    /// `dataCorrupted(codingPath:)` overload instead.
    /// - Parameters:
    ///   - constraints: The object-level constraints to enforce.
    ///   - propertyCount: The expression yielding the number of properties
    ///     present in the container.
    func objectConstraintCheckExpression(
        constraints: ValueConstraints, propertyCount: Expression
    ) -> Expression {
        .ifStatement(
            ifBranch: .init(
                condition: objectConstraintViolationCondition(
                    constraints: constraints, propertyCount: propertyCount),
                body: [
                    .expression(
                        .unaryKeyword(
                            kind: .throw,
                            expression: .identifierType(TypeName.decodingError).dot("dataCorrupted")
                                .call([
                                    .init(
                                        label: nil,
                                        expression: .identifierPattern(".init")
                                            .call([
                                                .init(
                                                    label: "codingPath",
                                                    expression: .identifierPattern("decoder").dot("codingPath")),
                                                .init(
                                                    label: "debugDescription",
                                                    expression: .literal(
                                                        objectConstraintViolationMessage(constraints: constraints))),
                                            ])
                                    )
                                ])
                        )
                    )
                ]
            )
        )
    }

    /// Returns the constraint-check code blocks emitted after a property's
    /// decode assignment.
    ///
    /// Emits a single `if` statement whose condition is the disjunction of all
    /// violated bounds; the body throws a `DecodingError.dataCorruptedError`
    /// naming the offending coding key and a `debugDescription` that spells out
    /// the allowed range. For optional properties, the violation `if` is nested
    /// inside an outer `if let value = self.foo { ... }` so the check only fires
    /// when a value is present.
    ///
    /// `DecodingError.dataCorruptedError` is used for consistency with the
    /// existing `ensureNoAdditionalProperties` helper; `DecodingError` has no
    /// dedicated case for "valid type, invalid value", so `dataCorrupted` (the
    /// closest fit) carries the precise `debugDescription`.
    /// - Parameters:
    ///   - property: The property whose value was just decoded.
    ///   - constraints: The constraints declared on the property's schema.
    /// - Returns: A single-element array containing the `if` statement.
    func constraintCheckCodeBlocks(for property: PropertyBlueprint, constraints: ValueConstraints) -> [CodeBlock] {
        let name = property.swiftSafeName
        let isOptional = property.typeUsage.isOptional
        let violated = violatedBoundExpressions(
            constraints: constraints,
            comparedValue: isOptional ? .identifierPattern("value") : .selfDot(name)
        )
        guard !violated.isEmpty else { return [] }
        let condition = violated.dropFirst()
            .reduce(into: violated[0]) { acc, expr in
                acc = .binaryOperation(left: acc, operation: .booleanOr, right: expr)
            }
        let throwExpr: Expression = .unaryKeyword(
            kind: .throw,
            expression: .identifierType(TypeName.decodingError).dot("dataCorruptedError")
                .call([
                    .init(label: "forKey", expression: .dot(name)),
                    .init(label: "in", expression: .identifierPattern("container")),
                    .init(
                        label: "debugDescription",
                        expression: .literal(constraintViolationMessage(name: name, constraints: constraints))
                    ),
                ])
        )
        let violationIf: Expression = .ifStatement(
            ifBranch: .init(condition: condition, body: [.expression(throwExpr)])
        )
        if isOptional {
            // `if let value = self.foo { if <violation> { throw ... } }`
            let outerIf: Expression = .ifStatement(
                ifBranch: .init(
                    condition: .optionalBinding(kind: .let, name: "value", value: .selfDot(name)),
                    body: [.expression(violationIf)]
                )
            )
            return [.expression(outerIf)]
        }
        return [.expression(violationIf)]
    }

    /// Returns the per-bound violation expressions for a property.
    ///
    /// Each expression evaluates to true when the bound is violated. Numeric
    /// bounds compare the value against the bound using `<`/`<=`/`>`/`>=` per
    /// the `exclusive` flag. Length and item-count bounds compare `.count`.
    /// - Parameters:
    ///   - constraints: The constraints declared on the property's schema.
    ///   - comparedValue: The expression to compare (the property for
    ///     non-optional, an `if let`-bound constant for optional).
    /// - Returns: The violation expressions, in declaration order.
    func violatedBoundExpressions(constraints: ValueConstraints, comparedValue: Expression) -> [Expression] {
        var exprs: [Expression] = []
        if let minimum = constraints.minimum {
            // A minimum is violated when the value falls *below* it: `<` for an
            // inclusive bound, `<=` for an exclusive bound.
            let op: BinaryOperator = minimum.exclusive ? .lessThanOrEqual : .lessThan
            exprs.append(.binaryOperation(left: comparedValue, operation: op, right: boundLiteral(minimum.value)))
        }
        if let maximum = constraints.maximum {
            // A maximum is violated when the value rises *above* it: `>` for an
            // inclusive bound, `>=` for an exclusive bound.
            let op: BinaryOperator = maximum.exclusive ? .greaterThanOrEqual : .greaterThan
            exprs.append(.binaryOperation(left: comparedValue, operation: op, right: boundLiteral(maximum.value)))
        }
        // Only string/array properties carry length/item-count bounds, and only
        // those have a `.count` member. Numeric properties never reach here.
        if constraints.minLength != nil || constraints.maxLength != nil || constraints.minItems != nil
            || constraints.maxItems != nil
        {
            let countValue: Expression = comparedValue.dot("count")
            if let minLength = constraints.minLength {
                exprs.append(.binaryOperation(left: countValue, operation: .lessThan, right: .literal(minLength)))
            }
            if let maxLength = constraints.maxLength {
                exprs.append(.binaryOperation(left: countValue, operation: .greaterThan, right: .literal(maxLength)))
            }
            if let minItems = constraints.minItems {
                exprs.append(.binaryOperation(left: countValue, operation: .lessThan, right: .literal(minItems)))
            }
            if let maxItems = constraints.maxItems {
                exprs.append(.binaryOperation(left: countValue, operation: .greaterThan, right: .literal(maxItems)))
            }
        }
        return exprs
    }

    /// Returns the violation condition for the object-level constraints, i.e.
    /// the disjunction of `count < minProperties` and
    /// `count > maxProperties`.
    /// - Parameters:
    ///   - constraints: The object-level constraints (only `minProperties` /
    ///     `maxProperties` are read).
    ///   - propertyCount: The expression yielding the number of properties.
    /// - Returns: A Boolean expression that is true when a bound is violated.
    func objectConstraintViolationCondition(
        constraints: ValueConstraints, propertyCount: Expression
    ) -> Expression {
        var exprs: [Expression] = []
        if let minProperties = constraints.minProperties {
            exprs.append(
                .binaryOperation(
                    left: propertyCount, operation: .lessThan, right: .literal(minProperties)))
        }
        if let maxProperties = constraints.maxProperties {
            exprs.append(
                .binaryOperation(
                    left: propertyCount, operation: .greaterThan, right: .literal(maxProperties)))
        }
        precondition(!exprs.isEmpty, "objectConstraintViolationCondition called with no bounds")
        return exprs.dropFirst().reduce(into: exprs[0]) { acc, expr in
            acc = .binaryOperation(left: acc, operation: .booleanOr, right: expr)
        }
    }

    /// Returns the `debugDescription` for an object-level constraint violation,
    /// e.g. "must contain between 1 and 100 properties".
    /// - Parameter constraints: The object-level constraints.
    /// - Returns: A human-readable description of the allowed property count.
    func objectConstraintViolationMessage(constraints: ValueConstraints) -> String {
        let minProperties = constraints.minProperties
        let maxProperties = constraints.maxProperties
        if let minProperties, let maxProperties {
            return "object must contain between \(minProperties) and \(maxProperties) properties"
        }
        if let minProperties {
            return "object must contain at least \(minProperties) propert\(minProperties == 1 ? "y" : "ies")"
        }
        return "object must contain at most \(maxProperties!) propert\(maxProperties == 1 ? "y" : "ies")"
    }

    /// Returns a numeric literal expression for a bound value, rendering
    /// whole-valued doubles as integer literals (e.g. `999`) so the comparison
    /// compiles against both `Int` and `Double`/`Float` properties.
    /// - Parameter value: The bound value.
    /// - Returns: A literal expression.
    func boundLiteral(_ value: Double) -> Expression {
        if value.isZero || value == value.rounded() {
            // Render whole-valued bounds (including 0) as integer literals.
            return .literal(Int(value))
        }
        return .literal(value)
    }

    /// Returns the `debugDescription` string for a constraint-violation error,
    /// spelling out the property name and its allowed range.
    ///
    /// The kind ("range", "length", "item count") is chosen from whichever
    /// constraint is present; bounds are rendered with `>`/`>=`/`<`/`<=` to
    /// reflect `exclusive`. Whole-valued numeric bounds render without a
    /// fractional part (e.g. `0` rather than `0.0`).
    /// - Parameters:
    ///   - name: The Swift name of the property.
    ///   - constraints: The constraints declared on the property's schema.
    /// - Returns: A human-readable description of the allowed range.
    func constraintViolationMessage(name: String, constraints: ValueConstraints) -> String {
        if constraints.minimum != nil || constraints.maximum != nil {
            let parts = [
                boundDescription(constraints.minimum, lower: true), boundDescription(constraints.maximum, lower: false),
            ]
            .compactMap { $0 }
            let range = parts.joined(separator: ", ")
            return "\(name) is out of the allowed range; expected \(range)"
        }
        if constraints.minLength != nil || constraints.maxLength != nil {
            return
                "\(name) is out of the allowed length; expected \(countBounds(constraints.minLength, constraints.maxLength))"
        }
        if constraints.minItems != nil || constraints.maxItems != nil {
            return
                "\(name) is out of the allowed item count; expected \(countBounds(constraints.minItems, constraints.maxItems))"
        }
        return "\(name) violates a declared constraint"
    }

    /// Renders a single numeric bound for the violation message.
    /// - Parameters:
    ///   - bound: The bound, or nil if unspecified.
    ///   - lower: Whether this is a lower bound (`minimum`) or upper (`maximum`).
    /// - Returns: The rendered bound (e.g. "minimum 0", "maximum > 999"), or
    ///   nil if the bound is unspecified.
    private func boundDescription(_ bound: ValueConstraints.Bound<Double>?, lower: Bool) -> String? {
        guard let bound else { return nil }
        let kind = lower ? "minimum" : "maximum"
        // Whole-valued bounds render without a fractional part.
        let value =
            bound.value.isZero || bound.value == bound.value.rounded() ? String(Int(bound.value)) : String(bound.value)
        let comparator = bound.exclusive ? (lower ? "> " : "< ") : ""
        return "\(kind) \(comparator)\(value)"
    }

    /// Renders a min/max count pair (length or item-count) for the message.
    /// - Parameters:
    ///   - minCount: The minimum, or nil if unspecified.
    ///   - maxCount: The maximum, or nil if unspecified.
    /// - Returns: The rendered pair (e.g. "minimum 1, maximum 50").
    private func countBounds(_ minCount: Int?, _ maxCount: Int?) -> String {
        let parts = [minCount.map { "minimum \($0)" }, maxCount.map { "maximum \($0)" }].compactMap { $0 }
        return parts.joined(separator: ", ")
    }

    /// Returns a declaration of an encoder implementation.
    /// - Parameters:
    ///   - properties: The properties to encode.
    ///   - trailingCodeBlocks: Additional code blocks to add at the end of
    ///   the body of the encoder initializer.
    /// - Returns: A `Declaration` representing the custom decoder implementation.
    func translateStructBlueprintCustomEncoder(properties: [PropertyBlueprint], trailingCodeBlocks: [CodeBlock] = [])
        -> Declaration
    {
        let containerVarDecl: Declaration = .variable(
            kind: .var,
            left: "container",
            right: .identifierPattern("encoder").dot("container")
                .call([.init(label: "keyedBy", expression: .identifierType(.member("CodingKeys")).dot("self"))])
        )
        let encodeExprs: [Expression] = properties.map { property in
            .try(
                .identifierPattern("container").dot("encode\(property.typeUsage.isOptional ? "IfPresent" : "")")
                    .call([
                        .init(label: nil, expression: .selfDot(property.swiftSafeName)),
                        .init(label: "forKey", expression: .dot(property.swiftSafeName)),
                    ])
            )
        }
        let encodingCodeBlocks: [CodeBlock]
        if !properties.isEmpty {
            encodingCodeBlocks = [.declaration(containerVarDecl)] + encodeExprs.map { .expression($0) }
        } else {
            encodingCodeBlocks = []
        }
        return encoderFunction(body: encodingCodeBlocks + trailingCodeBlocks)
    }

    // MARK: - AllOf encoder and decoder

    /// Returns a declaration of an allOf decoder implementation.
    /// - Parameter properties: The properties to decode.
    /// - Returns: A `Declaration` representing the `allOf` decoder implementation.
    func translateStructBlueprintAllOfDecoder(properties: [(property: PropertyBlueprint, isKeyValuePair: Bool)])
        -> Declaration
    {
        let assignExprs: [Expression] = properties.map { property, isKeyValuePair in
            let decoderExpr: Expression =
                isKeyValuePair ? .initFromDecoderExpr() : .decodeFromSingleValueContainerExpr()
            return .assignment(left: .selfDot(property.swiftSafeName), right: .try(decoderExpr))
        }
        return decoderInitializer(body: assignExprs.map { .expression($0) })
    }

    /// Returns a declaration of an allOf encoder implementation.
    /// - Parameter properties: The properties to encode.
    /// - Returns: A `Declaration` representing the `allOf` encoder implementation.
    func translateStructBlueprintAllOfEncoder(properties: [(property: PropertyBlueprint, isKeyValuePair: Bool)])
        -> Declaration
    {
        let exprs: [Expression]
        if let firstSingleValue = properties.first(where: { !$0.isKeyValuePair }) {
            let expr: Expression = .selfDot(firstSingleValue.property.swiftSafeName)
                .encodeToSingleValueContainerExpr(gracefully: false)
            exprs = [expr]
        } else {
            exprs = properties.filter(\.isKeyValuePair).map { .selfDot($0.property.swiftSafeName).encodeExpr() }
        }
        return encoderFunction(body: exprs.map { .expression($0) })
    }

    // MARK: - AnyOf encoder and decoder

    /// Returns a declaration of an anyOf decoder implementation.
    /// - Parameter properties: The properties to be decoded using the `AnyOf` schema.
    /// - Returns: A `Declaration` representing the `anyOf` decoder implementation.
    func translateStructBlueprintAnyOfDecoder(properties: [(property: PropertyBlueprint, isKeyValuePair: Bool)])
        -> Declaration
    {
        let errorArrayDecl: Declaration = .createErrorArrayDecl()
        let assignBlocks: [CodeBlock] = properties.map { (property, isKeyValuePair) in
            let decoderExpr: Expression =
                isKeyValuePair ? .initFromDecoderExpr() : .decodeFromSingleValueContainerExpr()
            let assignExpr: Expression = .assignment(left: .selfDot(property.swiftSafeName), right: .try(decoderExpr))
            return .expression(assignExpr.wrapInDoCatchAppendArrayExpr())
        }
        let atLeastOneNotNilCheckExpr: Expression = .try(
            .identifierType(TypeName.decodingError).dot("verifyAtLeastOneSchemaIsNotNil")
                .call([
                    .init(
                        label: nil,
                        expression: .literal(.array(properties.map { .selfDot($0.property.swiftSafeName) }))
                    ), .init(label: "type", expression: .identifierPattern("Self").dot("self")),
                    .init(label: "codingPath", expression: .identifierPattern("decoder").dot("codingPath")),
                    .init(label: "errors", expression: .identifierPattern("errors")),
                ])
        )
        return decoderInitializer(
            body: [.declaration(errorArrayDecl)] + assignBlocks + [.expression(atLeastOneNotNilCheckExpr)]
        )
    }

    /// Returns a declaration of an anyOf encoder implementation.
    /// - Parameter properties: The properties to be encoded using the `AnyOf` schema.
    /// - Returns: A `Declaration` representing the `AnyOf` encoder implementation.
    func translateStructBlueprintAnyOfEncoder(properties: [(property: PropertyBlueprint, isKeyValuePair: Bool)])
        -> Declaration
    {
        let singleValueNames = properties.filter { !$0.isKeyValuePair }.map(\.property.swiftSafeName)
        let encodeSingleValuesExpr: Expression? =
            singleValueNames.isEmpty
            ? nil
            : .try(
                .identifierPattern("encoder").dot("encodeFirstNonNilValueToSingleValueContainer")
                    .call([.init(label: nil, expression: .literal(.array(singleValueNames.map { .selfDot($0) })))])
            )
        let encodeExprs: [Expression] =
            (encodeSingleValuesExpr.flatMap { [$0] } ?? [])
            + properties.filter { $0.isKeyValuePair }.map(\.property)
            .map { property in .selfDot(property.swiftSafeName).optionallyChained().encodeExpr() }
        return encoderFunction(body: encodeExprs.map { .expression($0) })
    }

    // MARK: - OneOf encoder and decoder

    /// Returns a declaration of a oneOf without discriminator decoder implementation.
    /// - Parameter cases: The names of the cases to be decoded.
    /// - Returns: A `Declaration` representing the `OneOf` decoder implementation.
    func translateOneOfWithoutDiscriminatorDecoder(cases: [(name: String, isKeyValuePair: Bool)]) -> Declaration {
        let errorArrayDecl: Declaration = .createErrorArrayDecl()
        let assignExprs: [Expression] = cases.map { (caseName, isKeyValuePair) in
            let decoderExpr: Expression =
                isKeyValuePair ? .initFromDecoderExpr() : .decodeFromSingleValueContainerExpr()
            let body: [CodeBlock] = [
                .expression(
                    .assignment(
                        left: .identifierPattern("self"),
                        right: .dot(caseName).call([.init(label: nil, expression: .try(decoderExpr))])
                    )
                ), .expression(.return()),
            ]
            return body.wrapInDoCatchAppendArrayExpr()
        }
        let otherExprs: [CodeBlock] = [.expression(translateOneOfDecoderThrowOnNoCaseDecodedExpr())]
        return decoderInitializer(
            body: [.declaration(errorArrayDecl)] + (assignExprs).map { .expression($0) } + otherExprs
        )
    }

    /// Returns an expression that throws an error when a oneOf discriminator
    /// failed to match any known cases.
    func translateOneOfDecoderThrowOnUnknownExpr(discriminatorSwiftName: String) -> Expression {
        .unaryKeyword(
            kind: .throw,
            expression: .identifierType(TypeName.decodingError).dot("unknownOneOfDiscriminator")
                .call([
                    .init(
                        label: "discriminatorKey",
                        expression: .identifierPattern(Constants.Codable.codingKeysName).dot(discriminatorSwiftName)
                    ), .init(label: "discriminatorValue", expression: .identifierPattern("discriminator")),
                    .init(label: "codingPath", expression: .identifierPattern("decoder").dot("codingPath")),
                ])
        )
    }
    /// Returns an expression that throws an error when a oneOf failed
    /// to match any documented cases.
    func translateOneOfDecoderThrowOnNoCaseDecodedExpr() -> Expression {
        .unaryKeyword(
            kind: .throw,
            expression: .identifierType(TypeName.decodingError).dot("failedToDecodeOneOfSchema")
                .call([
                    .init(label: "type", expression: .identifierPattern("Self").dot("self")),
                    .init(label: "codingPath", expression: .identifierPattern("decoder").dot("codingPath")),
                    .init(label: "errors", expression: .identifierPattern("errors")),
                ])
        )
    }
    /// Returns a declaration of a oneOf with a discriminator decoder implementation.
    /// - Parameters:
    ///   - discriminatorName: The name of the discriminator property used for case selection.
    ///   - cases: The cases to decode, first element is the raw string to check for, the second
    ///     element is the case name (without the leading dot).
    /// - Returns: A `Declaration` representing the `oneOf` decoder implementation.
    func translateOneOfWithDiscriminatorDecoder(
        discriminatorName: String,
        cases: [(caseName: String, rawNames: [String])]
    ) -> Declaration {
        let cases: [SwitchCaseDescription] = cases.map { caseName, rawNames in
            .init(
                kind: .multiCase(rawNames.map { .literal($0) }),
                body: [
                    .expression(
                        .assignment(
                            left: .identifierPattern("self"),
                            right: .dot(caseName).call([.init(label: nil, expression: .try(.initFromDecoderExpr()))])
                        )
                    )
                ]
            )
        }
        let otherExprs: [CodeBlock] = [
            .expression(translateOneOfDecoderThrowOnUnknownExpr(discriminatorSwiftName: discriminatorName))
        ]
        let body: [CodeBlock] = [
            .declaration(.decoderContainerOfKeysVar()),
            .declaration(
                .variable(
                    kind: .let,
                    left: Constants.OneOf.discriminatorName,
                    right: .try(
                        .identifierPattern("container").dot("decode")
                            .call([
                                .init(label: nil, expression: .identifierType(TypeName.string).dot("self")),
                                .init(label: "forKey", expression: .dot(discriminatorName)),
                            ])
                    )
                )
            ),
            .expression(
                .switch(
                    switchedExpression: .identifierPattern(Constants.OneOf.discriminatorName),
                    cases: cases + [.init(kind: .default, body: otherExprs)]
                )
            ),
        ]
        return decoderInitializer(body: body)
    }

    /// Returns a declaration of a oneOf encoder implementation.
    /// - Parameter cases: The case names to be encoded, including the special case for undocumented cases.
    /// - Returns: A `Declaration` representing the `OneOf` encoder implementation.
    func translateOneOfEncoder(cases: [(name: String, isKeyValuePair: Bool)]) -> Declaration {
        let switchExpr: Expression = .switch(
            switchedExpression: .identifierPattern("self"),
            cases: cases.map { caseName, isKeyValuePair in
                let makeEncodeExpr: (Expression, Bool) -> Expression = { expr, isKeyValuePair in
                    if isKeyValuePair {
                        return expr.encodeExpr()
                    } else {
                        return expr.encodeToSingleValueContainerExpr(gracefully: false)
                    }
                }
                return .init(
                    kind: .case(.dot(caseName), ["value"]),
                    body: [.expression(makeEncodeExpr(.identifierPattern("value"), isKeyValuePair))]
                )
            }
        )
        return encoderFunction(body: [.expression(switchExpr)])
    }
}

// MARK: - Utilities

fileprivate extension Expression {
    /// Returns a new expression that calls the encode method on the current
    /// expression.
    ///
    /// Assumes the existence of an "encoder" variable in the current scope.
    /// - Returns: An expression representing the encoding of the current value using the "encoder" variable.
    func encodeExpr() -> Expression {
        .try(self.dot("encode").call([.init(label: "to", expression: .identifierPattern("encoder"))]))
    }

    /// Returns a new expression that calls the encode method on the current
    /// expression for non-key-value pair schema values.
    ///
    /// Assumes the existence of an "encoder" variable in the current scope.
    /// - Parameter gracefully: A Boolean value indicating whether the graceful
    ///   variant of the expression is used.
    /// - Returns: An Expression representing the result of encoding the current expression.
    func encodeToSingleValueContainerExpr(gracefully: Bool) -> Expression {
        .try(
            .identifierPattern("encoder").dot("encodeToSingleValueContainer\(gracefully ? "Gracefully" : "")")
                .call([.init(label: nil, expression: self)])
        )
    }

    /// Returns a new expression that calls the decoder initializer.
    ///
    /// Assumes the existence of an "decoder" variable in the current scope,
    /// and assumes that the result is assigned to a variable with a defined
    /// type, as the type checking relies on type inference.
    /// - Returns: An expression representing the initialization of an instance using the decoder.
    static func initFromDecoderExpr() -> Expression {
        .dot("init").call([.init(label: "from", expression: .identifierPattern("decoder"))])
    }

    /// Returns a new expression that calls the decoder initializer for
    /// non-key-value pair values.
    ///
    /// Assumes the existence of a "decoder" variable in the current scope,
    /// and assumes that the result is assigned to a variable with a defined
    /// type, as the type checking relies on type inference.
    /// - Returns: An Expression representing the result of calling the decoder initializer
    ///   for non-key-value pair values.
    static func decodeFromSingleValueContainerExpr() -> Expression {
        .identifierPattern("decoder").dot("decodeFromSingleValueContainer").call([])
    }
    /// Returns a new expression that wraps the provided expression in
    /// a do/catch block where the error is appended to an array.
    ///
    /// Assumes the existence of an "errors" variable in the current scope.
    /// - Returns: The expression.
    func wrapInDoCatchAppendArrayExpr() -> Expression { [CodeBlock.expression(self)].wrapInDoCatchAppendArrayExpr() }
}

fileprivate extension Array where Element == CodeBlock {
    /// Returns a new expression that wraps the provided code blocks in
    /// a do/catch block where the error is appended to an array.
    ///
    /// Assumes the existence of an "errors" variable in the current scope.
    /// - Returns: The expression.
    func wrapInDoCatchAppendArrayExpr() -> Expression {
        .do(
            self,
            catchBody: [
                .expression(
                    .identifierPattern("errors").dot("append")
                        .call([.init(label: nil, expression: .identifierPattern("error"))])
                )
            ]
        )
    }
}

fileprivate extension Declaration {

    /// Returns a declaration of a container variable for CodingKeys.
    /// - Returns: A variable declaration representing a container for CodingKeys.
    static func decoderContainerOfKeysVar() -> Declaration {
        .variable(
            kind: .let,
            left: "container",
            right: .try(
                .identifierPattern("decoder").dot("container")
                    .call([.init(label: "keyedBy", expression: .identifierType(.member("CodingKeys")).dot("self"))])
            )
        )
    }
    /// Creates a new declaration that creates a local array of errors.
    /// - Returns: The declaration.
    static func createErrorArrayDecl() -> Declaration {
        .variable(
            kind: .var,
            left: "errors",
            type: .array(.any(.member(["Swift", "Error"]))),
            right: .literal(.array([]))
        )
    }
}

fileprivate extension FileTranslator {

    /// Returns a declaration of an encoder method definition.
    /// - Parameter body: An array of code blocks for the implementation.
    /// - Returns: A function declaration.
    func encoderFunction(body: [CodeBlock]) -> Declaration {
        .function(
            accessModifier: config.access,
            kind: .function(name: "encode"),
            parameters: [.init(label: "to", name: "encoder", type: .any(.member(["Swift", "Encoder"])))],
            keywords: [.throws],
            body: body
        )
    }

    /// Returns a declaration of a decoder initializer.
    /// - Parameter body: An array of code blocks for the implementation.
    /// - Returns: A function declaration.
    func decoderInitializer(body: [CodeBlock]) -> Declaration {
        .function(
            accessModifier: config.access,
            kind: .initializer,
            parameters: [.init(label: "from", name: "decoder", type: .any(.member(["Swift", "Decoder"])))],
            keywords: [.throws],
            body: body
        )
    }
}
