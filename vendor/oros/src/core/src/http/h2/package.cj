internal package oros.http.h2

/*
 * Bounded HTTP/2 wire-protocol core: frame envelope, SETTINGS, HPACK and
 * header-block assembly, non-blocking flow-control accounting, connection
 * phase state and the stream lifecycle registry.
 *
 * Scope of this package is deliberately narrower than a usable HTTP/2
 * connection. It owns no socket, no TLS, no reader loop, no write scheduler,
 * no per-stream transport view and no retry policy. Frame parsing is separate
 * from connection-level DATA admission: the parser asks the narrow
 * `Http2ReceiveAdmission` seam before retaining a DATA payload, and the seam's
 * implementation belongs to the `oros.http` connection assembly, not here.
 *
 * The package is internal to `oros.http` and is imported only by its direct
 * parent. It does not import `oros.http`, `oros.net`, `oros.io`, `std.net` or
 * any TLS provider, and its state machines make no I/O calls.
 */
