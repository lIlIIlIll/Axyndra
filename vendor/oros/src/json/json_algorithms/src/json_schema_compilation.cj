/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.collection.*

func compileJsonSchemaResourceGraph(root: JsonNode,
    resolver: Option<UriResolver>, limits: JsonSchemaLimits,
    externalRoots: ArrayList<(String, JsonNode)>): HashMap<String, JsonSchemaResource> {
    let resources = HashMap<String, JsonSchemaResource>()
    indexJsonSchemaCompiledResources(root, "", resources)
    // Bundled resources are always indexed. Only an external resolver can
    // consume the dependency queue or extend the graph.
    let source = match (resolver) {
        case Some(value) => value
        case None => return resources
    }
    let pending = ArrayList<String>()
    let scheduled = HashSet<String>()
    collectJsonSchemaResourceDependencies(root, "", resources, pending, scheduled)
    var cursor: Int64 = 0
    var resolutions: Int64 = 0
    while (cursor < pending.size) {
        let uri = pending[cursor]
        cursor++
        if (resources.get(uri).isSome()) { continue }
        resolutions++
        enforceWorkLimit(resolutions, limits.maxRefResolutions, "compile-time reference resolutions")
        if (let Some(resolved) <- source.resolve(uri)) {
            let detached = resolved.deepCopy()
            validateJsonSchemaDocument(detached, "#")
            let base = stripJsonSchemaFragment(jsonSchemaResourceBase(detached, uri))
            resources[uri] = JsonSchemaResource(detached, base)
            externalRoots.add((uri, detached))
            indexJsonSchemaCompiledResources(detached, uri, resources)
            collectJsonSchemaResourceDependencies(detached, uri, resources, pending, scheduled)
        }
    }
    resources
}

private func collectJsonSchemaResourceDependencies(node: JsonNode,
    inheritedBase: String, resources: HashMap<String, JsonSchemaResource>,
    pending: ArrayList<String>, scheduled: HashSet<String>): Unit {
    match (node) {
        case objectValue: JsonObject =>
            var base = inheritedBase
            match (objectValue.get("$id")) {
                case Some(idValue) => base = stripJsonSchemaFragment(
                    resolveJsonSchemaUri(inheritedBase, idValue.asString()))
                case None => ()
            }
            for (keyword in ["$ref", "$dynamicRef", "$schema"]) {
                match (objectValue.get(keyword)) {
                    case Some(referenceValue) => if (referenceValue.kind() == JsonKind.String) {
                        let absolute = resolveJsonSchemaUri(base, referenceValue.asString())
                        let uri = stripJsonSchemaFragment(absolute)
                        if (!uri.isEmpty() && uri != stripJsonSchemaFragment(base) &&
                            !jsonSchemaKnownMetaResource(uri) &&
                            resources.get(uri).isNone() &&
                            !scheduled.contains(uri)) {
                            scheduled.add(uri)
                            pending.add(uri)
                        }
                    }
                    case None => ()
                }
            }
            var children = SchemaChildCursor(objectValue)
            while (let Some(child) <- children.next()) {
                collectJsonSchemaResourceDependencies(child, base, resources, pending, scheduled)
            }
        case _ => ()
    }
}

private func indexJsonSchemaCompiledResources(node: JsonNode,
    inheritedBase: String, resources: HashMap<String, JsonSchemaResource>): Unit {
    match (node) {
        case objectValue: JsonObject =>
            var base = inheritedBase
            match (objectValue.get("$id")) {
                case Some(idValue) =>
                    base = stripJsonSchemaFragment(resolveJsonSchemaUri(
                        inheritedBase, idValue.asString()))
                    if (!base.isEmpty() && resources.get(base).isNone()) {
                        resources[base] = JsonSchemaResource(node, base)
                    }
                case None => ()
            }
            var children = SchemaChildCursor(objectValue)
            while (let Some(child) <- children.next()) {
                indexJsonSchemaCompiledResources(child, base, resources)
            }
        case _ => ()
    }
}

private func jsonSchemaKnownMetaResource(uri: String): Bool {
    uri == "https://json-schema.org/draft/2020-12/schema"
}

// The three groups below are the single source of truth for recognized
// child-schema locations. Compilation, regex collection, anchor lookup and
// construction-time document validation all traverse these same groups.
// Group and keyword order determine resolver scheduling and first-match lookup.
let JSON_SCHEMA_SINGLE_CHILD_KEYWORDS: Array<String> = [
    "additionalProperties", "contains", "contentSchema", "else", "if", "items",
    "not", "propertyNames", "then", "unevaluatedItems", "unevaluatedProperties"]

let JSON_SCHEMA_ARRAY_CHILD_KEYWORDS: Array<String> = ["allOf", "anyOf", "oneOf", "prefixItems"]

let JSON_SCHEMA_MAP_CHILD_KEYWORDS: Array<String> = [
    "$defs", "definitions", "dependentSchemas", "patternProperties", "properties"]

// The detached schema is stable throughout traversal. Each recursive caller owns
// its position and can stop without materializing the remaining siblings.
struct SchemaChildCursor {
    private let keywords: SchemaKeywords
    private var singleKey: Int64 = 0
    private var arrayKey: Int64 = 0
    private var mapKey: Int64 = 0
    private var group = None<JsonNode>
    private var index: Int64 = 0

    init(schema: JsonObject) {
        keywords = SchemaKeywords(schema)
    }

    mut func next(): Option<JsonNode> {
        while (singleKey < JSON_SCHEMA_SINGLE_CHILD_KEYWORDS.size) {
            let child = keywords.get(JSON_SCHEMA_SINGLE_CHILD_KEYWORDS[singleKey])
            singleKey++
            if (child.isSome()) { return child }
        }
        do {
            if (let Some(values) <- group && index < values.size()) {
                let position = index
                index++
                if (let array: JsonArray <- values) { return Some(array[position]) }
                return Some(values.asObject().valueAt(position))
            }
            group = nextGroup()
            index = 0
        } while (group.isSome())
        None
    }

    private mut func nextGroup(): Option<JsonNode> {
        while (arrayKey < JSON_SCHEMA_ARRAY_CHILD_KEYWORDS.size) {
            let key = JSON_SCHEMA_ARRAY_CHILD_KEYWORDS[arrayKey]
            arrayKey++
            if (let Some(values) <- keywords.get(key)) { return Some(values.asArray()) }
        }
        while (mapKey < JSON_SCHEMA_MAP_CHILD_KEYWORDS.size) {
            let key = JSON_SCHEMA_MAP_CHILD_KEYWORDS[mapKey]
            mapKey++
            if (let Some(values) <- keywords.get(key)) { return Some(values.asObject()) }
        }
        None
    }
}

private const MaxSchemaTables: Int64 = 64

func compileJsonSchemaRegexes(document: JsonNode,
    externalRoots: ArrayList<(String, JsonNode)>, limits: JsonSchemaLimits): HashMap<String, LinearRegex> {
    let result = HashMap<String, LinearRegex>()
    let budget = LinearRegexBudget(limits.maxRegexSteps, "JSON Schema regex compilation steps")
    collectJsonSchemaRegexes(document, result, budget)
    for ((_, resource) in externalRoots) { collectJsonSchemaRegexes(resource, result, budget) }
    // Mandatory compilation goes first. Equal shares make selection independent of hash iteration order.
    if (result.size > 0 && result.size <= MaxSchemaTables) {
        let allowance = budget.remaining / result.size
        for (pattern in result.keys().toArray()) {
            result[pattern] = result[pattern].forSchema(allowance)
        }
    }
    result
}

private func collectJsonSchemaRegexes(node: JsonNode,
    result: HashMap<String, LinearRegex>, budget: LinearRegexBudget): Unit {
    match (node) {
        case objectValue: JsonObject =>
            match (objectValue.get("pattern")) {
                case Some(patternValue) => compileJsonSchemaRegex(patternValue.asString(), result, budget)
                case None => ()
            }
            match (objectValue.get("patternProperties")) {
                case Some(patternProperties) =>
                    let patterns = patternProperties.asObject()
                    for (index in 0..patterns.size()) {
                        compileJsonSchemaRegex(patterns.nameAt(index), result, budget)
                    }
                case None => ()
            }
            var children = SchemaChildCursor(objectValue)
            while (let Some(child) <- children.next()) {
                collectJsonSchemaRegexes(child, result, budget)
            }
        case _ => ()
    }
}

private func compileJsonSchemaRegex(pattern: String,
    result: HashMap<String, LinearRegex>, budget: LinearRegexBudget): Unit {
    if (result.get(pattern).isNone()) { result[pattern] = LinearRegex.compile(pattern, budget) }
}
