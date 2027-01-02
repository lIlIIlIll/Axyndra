/*
 * Optional-gzip policy shared by the HTTP/1.1 wrapper and the HTTP/2 stream
 * adapter.
 *
 * The rule set is the same on both protocol versions, so it lives here once:
 * which response coding to decode, whether the wrapper may add its own
 * `Accept-Encoding` offer, and which fields a decoded view must not publish.
 * Transport, scheduling and connection ownership stay in the protocol-specific
 * files (`client.cj`, `http2.cj`).
 *
 * Reference for the observable behavior: Wirestack
 * `d496a242fec98cc3271f8f71b5a79a3aba60feea`, `src/gzip/client.cj`
 * (`selectedGzipCoding`, `requestWithGzipAcceptEncoding`,
 * `decodedGzipResponseHeaders`) and `src/gzip/native_test.cj`
 * (`rawClientDoesNotNegotiateOrDecodeAndWrapperRetainsWireMetadata`,
 * `unsupportedCodingFailsClosedUnlessExplicitRawPassThrough`), Apache-2.0.
 */

package oros.http.gzip

/* Response coding selected from the wire's `Content-Encoding` values. */
internal enum GzipCoding {
    /* No decoding: the field is absent or is exactly `identity`. */
    | Plain
    /* Exactly one `gzip` coding. */
    | Gzip
    /* Unknown, layered or repeated coding; passed through only when asked. */
    | Other
}

/* The only coding this package can decode or offer. */
internal let gzipAcceptEncoding = "gzip"

/*
 * Decides the one header value an explicit gzip wrapper may add.
 *
 * A caller-supplied `Accept-Encoding` always wins; only its absence makes this
 * wrapper negotiate. Both protocol adapters use this single rule, and each one
 * supplies the field spelling its own message model requires.
 */
internal func gzipAcceptEncodingValue(existing: Array<String>): ?String {
    if (existing.isEmpty()) { Some(gzipAcceptEncoding) } else { None<String> }
}

/*
 * Selects the response coding. `values` are the `Content-Encoding` field
 * values in wire order; surrounding optional whitespace and case do not make a
 * coding unknown. A repeated or layered coding is never guessed at.
 */
internal func gzipSelectedCoding(values: Array<String>): GzipCoding {
    if (values.isEmpty()) { return GzipCoding.Plain }
    if (values.size != 1) { return GzipCoding.Other }
    let coding = values[0].trimAscii().toAsciiLower()
    if (coding == "gzip") { return GzipCoding.Gzip }
    if (coding == "identity") { return GzipCoding.Plain }
    GzipCoding.Other
}

/*
 * Fields a decoded view must not publish: the removed coding, the compressed
 * wire length and the representation validators that describe the encoded
 * bytes, not the decoded ones.
 */
internal func gzipStripsDecodedField(name: String): Bool {
    match (name.toAsciiLower()) {
        case "content-encoding" | "content-length" | "transfer-encoding" | "content-md5" |
            "content-digest" | "digest" | "etag" => true
        case _ => false
    }
}
