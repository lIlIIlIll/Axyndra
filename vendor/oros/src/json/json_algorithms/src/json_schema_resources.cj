/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.{JsonNode, JsonObject}
import std.collection.ArrayList

class JsonSchemaResource {
    let resource: JsonNode
    let baseUri: String
    init(resource: JsonNode, baseUri: String) { this.resource = resource; this.baseUri = baseUri }
}

func jsonSchemaResourceBase(node: JsonNode, inheritedBase: String): String {
    if (let objectValue: JsonObject <- node) {
        if (let Some(id) <- objectValue.get("$id")) {
            return resolveJsonSchemaUri(inheritedBase, id.asString())
        }
    }
    inheritedBase
}

func findJsonSchemaResource(node: JsonNode, inheritedBase: String, target: String,
    baseIsResolved!: Bool = false): Option<JsonSchemaResource> {
    if (let objectValue: JsonObject <- node) {
        let base = if (baseIsResolved) { inheritedBase } else {
            stripJsonSchemaFragment(jsonSchemaResourceBase(node, inheritedBase))
        }
        if (objectValue.contains("$id") && base == target) { return Some(JsonSchemaResource(node, base)) }
        var children = SchemaChildCursor(objectValue)
        while (let Some(child) <- children.next()) {
            if (let Some(found) <- findJsonSchemaResource(child, base, target)) { return Some(found) }
        }
    }
    None<JsonSchemaResource>
}

func stripJsonSchemaFragment(uri: String): String {
    match (uri.indexOf("#")) { case Some(index) => uri[0..index]; case None => uri }
}

func startsJsonSchemaResource(id: String): Bool {
    // Draft 2020-12 permits an empty fragment on a resource identifier.
    // A non-empty fragment is not a resource boundary.
    match (id.indexOf("#")) {
        case Some(index) => index == id.size - 1
        case None => true
    }
}

func resolveJsonSchemaUri(base: String, reference: String): String {
    if (jsonSchemaUriHasScheme(reference)) { return normalizeJsonSchemaUriPath(reference) }
    let cleanBase = stripJsonSchemaFragment(base)
    if (reference.startsWith("#")) { return cleanBase + reference }
    if (reference.isEmpty()) { return cleanBase }
    if (cleanBase.isEmpty()) { return normalizeJsonSchemaUriPath(reference) }
    let basePath = match (cleanBase.indexOf("?")) { case Some(index) => cleanBase[0..index]; case None => cleanBase }
    if (reference.startsWith("?")) { return basePath + reference }
    if (reference.startsWith("//")) {
        // A network-path reference replaces the authority and inherits only the scheme.
        if (jsonSchemaUriHasScheme(basePath) && let Some(index) <- basePath.indexOf(":")) {
            return normalizeJsonSchemaUriPath(basePath[0..index + 1] + reference)
        }
        return reference
    }
    let pathStart = jsonSchemaAuthorityPathStart(basePath)
    if (reference.startsWith("/")) {
        if (let Some(index) <- pathStart) { return normalizeJsonSchemaUriPath(basePath[0..index] + reference) }
        return reference
    }
    if (let Some(index) <- pathStart && index == basePath.size) {
        return normalizeJsonSchemaUriPath(basePath + "/" + reference)
    }
    let directory = match (basePath.lastIndexOf("/")) {
        case Some(index) => basePath[0..index + 1]
        case None => basePath + "/"
    }
    normalizeJsonSchemaUriPath(directory + reference)
}

private func jsonSchemaAuthorityPathStart(uri: String): Option<Int64> {
    if (let Some(separator) <- uri.indexOf("://")) {
        let authority = separator + 3
        return Some(match (uri[authority..uri.size].indexOf("/")) {
            case Some(relative) => authority + relative
            case None => uri.size
        })
    }
    None<Int64>
}

private func jsonSchemaUriHasScheme(uri: String): Bool {
    match (uri.indexOf(":")) {
        case Some(index) =>
            if (index == 0) { return false }
            for (position in 0..index) {
                let byte = uri[position]
                if (!((byte >= b'A' && byte <= b'Z') || (byte >= b'a' && byte <= b'z') ||
                    (position > 0 && byte >= b'0' && byte <= b'9') || byte == b'+' || byte == b'-' || byte == b'.')) {
                    return false
                }
            }
            true
        case None => false
    }
}

private func normalizeJsonSchemaUriPath(uri: String): String {
    var pathEnd = uri.size
    if (let Some(fragment) <- uri.indexOf("#")) { pathEnd = fragment }
    if (let Some(query) <- uri.indexOf("?") && query < pathEnd) { pathEnd = query }
    let pathUri = uri[0..pathEnd]
    if (let Some(pathStart) <- jsonSchemaAuthorityPathStart(pathUri) && pathStart < pathEnd) {
        let normalized = ArrayList<String>()
        let parts = splitJsonSchemaAscii(pathUri[pathStart + 1..pathEnd], b'/')
        for (index in 0..parts.size) {
            let part = parts[index]
            if (part == ".." && !normalized.isEmpty()) { normalized.remove(at: normalized.size - 1) }
            if (part == "." || part == "..") {
                if (index == parts.size - 1) { normalized.add("") }
            } else { normalized.add(part) }
        }
        let builder = StringBuilder()
        builder.append(pathUri[0..pathStart])
        for (part in normalized) {
            builder.append("/")
            builder.append(part)
        }
        builder.append(uri[pathEnd..uri.size])
        return builder.toString()
    }
    uri
}
