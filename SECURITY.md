# Security policy

## Supported versions

Security fixes land in the latest released minor version of `zig-ctx`.

## Reporting a vulnerability

Report vulnerabilities privately through GitHub: **Security → Report a vulnerability** on this repository. Do not open a public issue, discussion or pull request.

Include the affected version, a reproduction and the impact you observed. You will get an acknowledgement within 5 business days and a status update at least every 14 days until the report is resolved. Fixed vulnerabilities are disclosed through a GitHub security advisory once a release is available.

## Scope

In scope: the `zig_ctx` module, including parsing of untrusted input such as `TraceContext.parse` on an incoming `traceparent` header, cancellation and `Scope` join guarantees, and `BudgetAllocator` limits.

Documented boundaries are not vulnerabilities on their own:

- `Logger` and `Tracer` backends are supplied by the application and run with its privileges; their thread safety and failure handling are the backend's responsibility.
- `zig_ctx.testing` (`VirtualClock`, recording backends) is test support and not intended for production use.
- A `Context` borrows everything it references; using it after those resources are freed is a caller lifetime error, as documented.
