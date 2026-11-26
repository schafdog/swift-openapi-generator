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
import XCTest
import OpenAPIKit
@testable import _OpenAPIGeneratorCore

final class Test_translateCodable: Test_Core {

    func testDecoder_noPropertiesWithExtraCodeBlocks() throws {
        let members = try _testDecoder(properties: [], trailingCodeBlocks: [.expression(.identifierPattern("foo"))])
        XCTAssertEqual(members, [.init(name: "foo", kind: .expression)])
    }

    func testDecoder_onePropertyWithExtraCodeBlocks() throws {
        let members = try _testDecoder(
            properties: [makeProperty(originalName: "bar", typeUsage: TypeName.string.asUsage)],
            trailingCodeBlocks: [.expression(.identifierPattern("foo"))]
        )
        XCTAssertEqual(
            members,
            [
                .init(name: "container", kind: .declaration), .init(name: "bar", kind: .expression),
                .init(name: "foo", kind: .expression),
            ]
        )
    }

    func testDecoder_onePropertyNoExtraCodeBlocks() throws {
        let members = try _testDecoder(properties: [
            makeProperty(originalName: "bar", typeUsage: TypeName.string.asUsage)
        ])
        XCTAssertEqual(members, [.init(name: "container", kind: .declaration), .init(name: "bar", kind: .expression)])
    }

    func testDecoder_constraintCheckEmittedWhenFlagOnAndConstraintsPresent() throws {
        // A property with constraints, decoded under the runtimeConstraintChecks
        // flag, gains an `if` code block after its decode assignment.
        var property = makeProperty(originalName: "bar", typeUsage: TypeName.int.asUsage)
        property.constraints = ValueConstraints(minimum: .init(0), maximum: .init(999))
        let members = try _testDecoder(properties: [property], featureFlags: [.runtimeConstraintChecks])
        XCTAssertEqual(
            members,
            [
                .init(name: "container", kind: .declaration), .init(name: "bar", kind: .expression),
                // The constraint check is an `if` statement, rendered as a
                // code block whose item is an expression with no name.
                .init(name: nil, kind: .expression),
            ]
        )
    }

    func testDecoder_noConstraintCheckWhenFlagOff() throws {
        // Even with constraints, no `if` block is emitted when the flag is off.
        var property = makeProperty(originalName: "bar", typeUsage: TypeName.int.asUsage)
        property.constraints = ValueConstraints(minimum: .init(0), maximum: .init(999))
        let members = try _testDecoder(properties: [property])
        XCTAssertEqual(members, [.init(name: "container", kind: .declaration), .init(name: "bar", kind: .expression)])
    }

    func testDecoder_noConstraintCheckWhenConstraintsNil() throws {
        // Flag on, but no constraints declared → no `if` block.
        let property = makeProperty(originalName: "bar", typeUsage: TypeName.int.asUsage)
        let members = try _testDecoder(properties: [property], featureFlags: [.runtimeConstraintChecks])
        XCTAssertEqual(members, [.init(name: "container", kind: .declaration), .init(name: "bar", kind: .expression)])
    }

    func testDecoder_objectMinPropertiesCheckEmittedWhenFlagOn() throws {
        // An object-level minProperties constraint adds one `if` block that
        // counts the container's keys. The object declares no properties, so
        // a keyed container is still emitted to host the count.
        let members = try _testDecoder(
            properties: [],
            featureFlags: [.runtimeConstraintChecks],
            objectConstraints: ValueConstraints(minProperties: 1, maxProperties: nil)
        )
        XCTAssertEqual(
            members,
            [
                .init(name: "container", kind: .declaration),
                .init(name: nil, kind: .expression),
            ]
        )
    }

    func testDecoder_objectConstraintsNoCheckWhenFlagOff() throws {
        let members = try _testDecoder(
            properties: [],
            featureFlags: [],
            objectConstraints: ValueConstraints(minProperties: 1, maxProperties: nil)
        )
        XCTAssertEqual(members, [])
    }

    func testDecoder_objectConstraintsNoCheckWhenNil() throws {
        let members = try _testDecoder(
            properties: [makeProperty(originalName: "bar", typeUsage: TypeName.string.asUsage)],
            featureFlags: [.runtimeConstraintChecks]
        )
        XCTAssertEqual(members, [.init(name: "container", kind: .declaration), .init(name: "bar", kind: .expression)])
    }

    func testObjectConstraintViolationConditionAndMessage() throws {
        let translator = makeTypesTranslator(featureFlags: [.runtimeConstraintChecks])
        // Both bounds: count < min || count > max.
        let both = translator.objectConstraintViolationCondition(
            constraints: ValueConstraints(minProperties: 1, maxProperties: 5),
            propertyCount: .identifierPattern("container").dot("allKeys").dot("count")
        )
        guard case .binaryOperation(let operation) = both else {
            return XCTFail("expected a disjunction, got \(both)")
        }
        XCTAssertEqual(operation.operation, .booleanOr)
        XCTAssertNotNil(operation.left)
        XCTAssertNotNil(operation.right)
        XCTAssertEqual(
            translator.objectConstraintViolationMessage(
                constraints: ValueConstraints(minProperties: 1, maxProperties: 5)),
            "object must contain between 1 and 5 properties"
        )
        XCTAssertEqual(
            translator.objectConstraintViolationMessage(constraints: ValueConstraints(minProperties: 1)),
            "object must contain at least 1 property"
        )
        XCTAssertEqual(
            translator.objectConstraintViolationMessage(constraints: ValueConstraints(minProperties: 2)),
            "object must contain at least 2 properties"
        )
        XCTAssertEqual(
            translator.objectConstraintViolationMessage(constraints: ValueConstraints(maxProperties: 3)),
            "object must contain at most 3 properties"
        )
    }

    func _testDecoder(
        properties: [PropertyBlueprint],
        trailingCodeBlocks: [CodeBlock] = [],
        featureFlags: FeatureFlags = [],
        objectConstraints: ValueConstraints? = nil
    ) throws -> [CodeBlockInfo] {
        let translator = makeTypesTranslator(featureFlags: featureFlags)
        let decl = translator.translateStructBlueprintCustomDecoder(
            properties: properties,
            trailingCodeBlocks: trailingCodeBlocks,
            objectConstraints: objectConstraints
        )
        guard case .function(let funcDecl) = decl else {
            throw UnexpectedDeclError(actual: decl.info.kind, expected: .function)
        }
        let members = (funcDecl.body ?? []).map(\.item.info)
        return members
    }

    func testEncoder_noPropertiesWithExtraCodeBlocks() throws {
        let members = try _testEncoder(properties: [], trailingCodeBlocks: [.expression(.identifierPattern("foo"))])
        XCTAssertEqual(members, [.init(name: "foo", kind: .expression)])
    }

    func testEncoder_onePropertyWithExtraCodeBlocks() throws {
        let members = try _testEncoder(
            properties: [makeProperty(originalName: "bar", typeUsage: TypeName.string.asUsage)],
            trailingCodeBlocks: [.expression(.identifierPattern("foo"))]
        )
        XCTAssertEqual(
            members,
            [
                .init(name: "container", kind: .declaration), .init(name: "try", kind: .expression),
                .init(name: "foo", kind: .expression),
            ]
        )
    }

    func testEncoder_onePropertyNoExtraCodeBlocks() throws {
        let members = try _testEncoder(properties: [
            makeProperty(originalName: "bar", typeUsage: TypeName.string.asUsage)
        ])
        XCTAssertEqual(members, [.init(name: "container", kind: .declaration), .init(name: "try", kind: .expression)])
    }

    func _testEncoder(properties: [PropertyBlueprint], trailingCodeBlocks: [CodeBlock] = []) throws -> [CodeBlockInfo] {
        let translator = makeTypesTranslator()
        let decl = translator.translateStructBlueprintCustomEncoder(
            properties: properties,
            trailingCodeBlocks: trailingCodeBlocks
        )
        guard case .function(let funcDecl) = decl else {
            throw UnexpectedDeclError(actual: decl.info.kind, expected: .function)
        }
        let members = (funcDecl.body ?? []).map(\.item.info)
        return members
    }
}
