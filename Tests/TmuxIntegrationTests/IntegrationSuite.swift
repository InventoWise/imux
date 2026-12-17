import Testing

/// Parent suite of all integration tests.
///
/// `.serialized` is **applied recursively to all descendants**, which is required rather than conservative:
/// the latency probe and the memory soak measure resources of the whole test process, and any parallel load pollutes the results;
/// and concurrent tmux servers compete for CPU, making the gate numbers meaningless.
/// Unit tests (TmuxCoreTests) aren't bound by this and still run in parallel.
@Suite(.serialized)
struct IntegrationSuite {}
