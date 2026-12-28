# Windows session pool prototype (#11)

This branch is measurement only and must remain a draft, with no merge or release.

The public streaming API selects pooling only on Windows. The retained sessions
are keyed by equivalent caller configuration and origin (scheme, normalized host,
effective port). A locked reservation is taken before task creation; four tasks
fill a session and the next immediately allocates another. Only the delegate's
task-completion callback releases a reservation, including after cancellation.
The sessions remain alive for the process lifetime, so memory follows the peak
concurrency per configuration/origin, with no eviction policy in this prototype.

A cross-origin redirect is rejected on the source task, which is cancelled.
After its completion callback, the Foundation-proposed redirect request starts on
the target pool, keeping the stream continuations and cancellation box. Explicit
Authorization, Proxy-Authorization, Cookie and Cookie2 headers are removed from
both the proposed request and its copied configuration. Shared cookie and
credential stores retain their existing domain/protection-space rules. Same-origin
redirects use Foundation's normal path. A shared limit of 20 redirect callbacks
bounds chains across sessions. A new task resets Foundation's resource timeout;
a single end-to-end redirect deadline is outside this prototype.

## Measurement

WindowsSessionPoolMeasurement runs automatically in Windows tests. Its child
launcher and server are adapted from Cocoanetics/SwiftMCP #466, commit 7a7ae93.
The comparison uses 30 independent processes per setting: the retained first
sample (job 161450212809, ba40e2e) contains 15 each, and this continuation collects
15 more with the same production code and request workload. Only version
identification and the parent sample budget/count change. The eight settings are:

| Scenario | Baseline | Pool |
| --- | --- | --- |
| One server | Kept session, ten requests at once | Same workload, pooled |
| Five servers | Ten requests distributed across five ports | Same workload, pooled |
| Cross-origin redirects | Five ports redirect to the next port | Same workload, pooled |
| Open streams | Four heartbeat streams held during finite bursts | Same workload, pooled |

Each process has eight workers with distinct ephemeral configurations. Each worker
runs 60 bursts of ten finite requests (4,800 finite requests per process), as in
the earlier harness. Both modes use the actual streaming shim with unlimited
connections per host; the baseline bypasses reservations through an internal
test switch. No public setting or environment variable disables the pool.

Two child processes run at a time; order reverses each repetition. All sessions
and servers are retained through process exit. Open streams send heartbeat chunks
without EOF, so they occupy reservations throughout finite bursts. Child output
is copied into the CI log before its temporary file is removed.

POOLMEASURE SUMMARY reports crashed processes, processes with timeout error -1001
(lost replies), parent-enforced process timeouts, incomplete processes, and other
errors separately. Crashes and lost replies can overlap; crashes truncate the
observations, so this is not a request-level loss rate. Per-child totals and round
progress are printed too. Crashes are observations, not test failures; missing
processes, missing starts or unclassified outcomes fail the measurement.
Parent-enforced timeouts are classified observations and remain separate from
crashes. There is a 60-second child limit and a 24-minute continuation launch
budget. The first 22-minute budget yielded only 15 processes per setting; results
must combine those with the continuation explicitly, not call either a full
30-process sample by itself.

This draft changes only the Windows toolchain selection to Swift 6.4.2. The
measurement enumerates the test process's loaded modules and queries
CFURLSessionCurlVersionString or curl_version where exported. This handles both
internalized curl and SDKs that load curl from a separate DLL. The job prints the
module path and actual runtime result; an identification mismatch records a test
failure but does not prevent sampling. The runner's curl.exe is not used.
Record the actual toolchain, DLL identification and runner image from the job log.
Do not claim a matching reproduction if these differ. Save the Windows job log
before cancelling other jobs in a run started solely for this measurement.
Post the results and recommendation to SwiftCross #11 after the Windows sample
finishes. The operator's publication decision limits reporting to SwiftCross;
do not change SwiftMCP. Zero observed crashes would support further
investigation; it would not prove the crash fixed, and the pool does not address
lost replies (SwiftMCP #471).

## Local evidence and limits

The macOS build and unfiltered suite exercise reservation and credential-filtering
logic. FoundationNetworking and Windows integration/measurement code are compiled
out on macOS, so those checks cannot establish Windows compilation or behavior.
No Windows figures are available before the draft's CI runs.

The version function's signature is declared in the
[Swift 6.4.2 CFURLSessionInterface header](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.2-RELEASE/Sources/_CFURLSessionInterface/include/CFURLSessionInterface.h#L548).
The initial binary-string scan failed its preflight on Windows, so that run
launched no measurement children. The same run compiled successfully and passed
all five Windows pool lifecycle and redirect tests; it provides no crash-rate
comparison.
