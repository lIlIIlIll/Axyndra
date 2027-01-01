# Third-party notices

Oros DNS wire parsing, HTTP/1.1 framing and connection pools, Server-Sent Events,
WebSocket and gzip conformance corpora, network stage budgets, structured network
event values, Unix endpoint addresses, and bounded buffers include source or tests
adapted from [Wirestack](https://github.com/lIlIIlIll/Wirestack/tree/d496a242fec98cc3271f8f71b5a79a3aba60feea),
commit `d496a242fec98cc3271f8f71b5a79a3aba60feea`, licensed under the Apache
License, Version 2.0. The full license is in [LICENSE](LICENSE). Modified files
identify their original path; see the [source inventory](docs/oros/wirestack-intake.md)
for exact source, test, and destination paths.

Wirestack is not a production dependency. The [full intake matrix](docs/oros/wirestack-matrix.md)
distinguishes ported code from inventory. The AWS-LC license and notices,
Public Suffix List MPL-2.0 terms, and IETF terms for RFC 7541 tables are
separate from Wirestack's Apache license; listing an input in the intake
inventory does not grant permission to redistribute it under different terms.

## Optional system SQLite and PCRE2

`src/platforms/linux/oros_linux_sqlite` links the system [SQLite 3](https://sqlite.org/)
library ([public domain dedication](https://sqlite.org/copyright.html)).
`src/platforms/linux/oros_linux_pcre2` links system [PCRE2](https://www.pcre.org/) in
8-bit mode ([BSD 3-Clause license](https://github.com/PCRE2Project/pcre2/blob/master/LICENCE)).
The adapters are separate Oros archives; neither third-party implementation,
header nor binary is redistributed here. Build with the corresponding system
development headers and run with the matching shared libraries. Neither
dependency is required by the pure core.

## Optional system zlib

`src/platforms/linux/oros_linux_zlib` uses the system [zlib](https://zlib.net/) C API
(`libz.so.1`, [zlib license](https://zlib.net/zlib_license.html)). The
adapter archive contains only Oros code. No zlib source, headers or library
are redistributed. Applications selecting it need the system development
headers at build time and the shared library at run time.

## Optional AWS-LC provider

`src/providers/tls/native/aws_lc/oros_tls_provider.{c,h}` adapts the pinned Wirestack C
provider; the shim is Apache-2.0. The separately built static provider contains
[AWS-LC v5.5.0](https://github.com/aws/aws-lc/tree/991e67ff4cf04df4dd89e407f8b920c6936cb56a).
Its delivery includes the upstream `LICENSE` and `NOTICE` verbatim under
`licenses/aws-lc/`, in addition to the Oros license and notices under
`licenses/`. The AWS-LC archive is not linked into cleartext HTTP or shipped
in the plain Oros distribution.

## Public Suffix List

The CookieJar uses the [Public Suffix List](https://publicsuffix.org/list/),
revision `3955e3ec29b94c3cca7bd4509c5f14a7c0959e26`, under MPL-2.0. The
snapshot, license text, provenance and offline generator are supplied in
`third_party/public_suffix/`; the corresponding generated source is
`src/core/src/http/public_suffix_data.cj`. The standalone combined distribution
includes both at the same relative paths under `mpl-source/`. Run
`python3 third_party/public_suffix/generate.py --check` from that source root.
The MPL applies to the covered files, not to the rest of Oros.

## RFC 7541 tables

`oros.http.h2` reproduces the [RFC 7541](https://www.rfc-editor.org/rfc/rfc7541.txt)
(May 2015) Appendix A static table and Appendix B Huffman code, in
`src/core/src/http/h2/hpack_core.cj` and `src/core/src/http/h2/hpack_huffman.cj`.
These are IETF Code Components published after the current
[IETF Trust Legal Provisions](https://trustee.ietf.org/documents/trust-legal-provisions/tlp-5/)
took effect, so §4.c licenses them on the Revised BSD terms and §4.e requires
the license text with the component. The full license, the attribution
requested by §4.d, and the entry-by-entry verification of both tables against
the RFC text are in [`third_party/rfc7541/LICENSE`](third_party/rfc7541/LICENSE).
That license covers the two tables only; the rest of the same source files is
Apache-2.0.

Attribution: this code was derived from IETF RFC 7541.

## RFC 3986

`oros.url` is Oros-authored code, not a Wirestack import: it appears nowhere in
the Wirestack source inventory and carries no upstream Apache-2.0 lineage.

It implements [RFC 3986](https://www.rfc-editor.org/rfc/rfc3986.txt) (STD 66,
January 2005), which the example consumer also quotes. The material reproduced
verbatim is the reference-resolution example table of §5.4.1 (23 rows) and
§5.4.2 (19 rows), used as test expectations in `examples/url/src/main.cj`. The
implementation is independently written; it quotes a few short grammar
productions in comments as section references (§2.3 unreserved set, the scheme
production in §3.1) and copies no RFC prose block, Appendix A collected ABNF,
or Appendix B regular expression.

RFC 3986 is an IETF document published before the current
[IETF Trust Legal Provisions](https://trustee.ietf.org/documents/trust-legal-provisions/tlp-5/),
so per those provisions §2.c it remains subject to the BCP 78 revision in
effect at publication
([RFC 3667](https://www.rfc-editor.org/rfc/rfc3667.txt), February 2004;
obsoleted by RFC 3978, March 2005). Its copyright notice reads
"Copyright (C) The Internet Society (2005). This document is subject to the
rights, licenses and restrictions contained in BCP 78, and except as set forth
therein, the authors retain all their rights."

Two clauses bear on this reproduction: RFC 3667 §3.3(E) grants the right to
extract, copy, distribute, modify and incorporate code and code fragments from
IETF documents for any purpose, not limited to the standards process; and
§5.4/§5.5 require the copyright notice and disclaimer on reproductions of IETF
documents. Those texts, as they appear in RFC 3986:

    Copyright (C) The Internet Society (2005).

    This document is subject to the rights, licenses and restrictions
    contained in BCP 78, and except as set forth therein, the authors
    retain all their rights.

    This document and the information contained herein are provided on an
    "AS IS" basis and THE CONTRIBUTOR, THE ORGANIZATION HE/SHE REPRESENTS
    OR IS SPONSORED BY (IF ANY), THE INTERNET SOCIETY AND THE INTERNET
    ENGINEERING TASK FORCE DISCLAIM ALL WARRANTIES, EXPRESS OR IMPLIED,
    INCLUDING BUT NOT LIMITED TO ANY WARRANTY THAT THE USE OF THE
    INFORMATION HEREIN WILL NOT INFRINGE ANY RIGHTS OR ANY IMPLIED
    WARRANTIES OF MERCHANTABILITY OR FITNESS FOR A PARTICULAR PURPOSE.

Attribution to IETF with the RFC number is requested by the current Legal
Provisions §4.d, and is given above. The full document is available from the
RFC Editor at the URL above.

The Apache-2.0 grant in [LICENSE](LICENSE) covers the Oros source that
implements this specification. It is not offered as a substitute for the terms
above, and no license is asserted here beyond what those terms grant.
