/// Host-supplied provenance. A tag is only an attestation by the caller.
pub const Evidence = union(enum) {
    unavailable,
    /// The exact expected DNS name verified for this live TLS connection.
    /// The caller keeps these bytes live and immutable through evaluation.
    tls_verified_dns: []const u8,
};
