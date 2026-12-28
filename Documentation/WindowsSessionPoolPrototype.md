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

## curl version provenance

Swift 6.4.2 is built with curl 8.9.1: its
[release/6.4.2 checkout scheme](https://github.com/swiftlang/swift/blob/swift-6.4.2-RELEASE/utils/update_checkout/update-checkout-config.json)
pins `curl-8_9_1`. This is source provenance, not runtime identification of the
loaded library. The Windows workflow selects Swift 6.4.2; its compiler version
and runner image must be retained with each result. Runtime DLL scans and export
queries did not identify curl in the earlier runs. Those queries and the failing
identification assertion have been removed; the harness prints the provenance
and its limit instead. The runner's curl.exe is unrelated evidence.

## Accepted finite-request measurement

The original comparison collected 30 independent processes per mode/scenario as
two cohorts of 15, with unchanged production code and per-child workload:
[first cohort](https://github.com/Cocoanetics/SwiftCross/actions/runs/52209615286/job/161450212809)
and [continuation](https://github.com/Cocoanetics/SwiftCross/actions/runs/52213712383/job/161463304133).
Each process had eight workers, each attempting 60 bursts of ten finite requests.
The baseline uses the previous retained companion-session path through an
internal test switch. No public setting disables the pool.

| Finite scenario | Baseline crashes / processes | Pool crashes / processes |
| --- | ---: | ---: |
| One server | 22 / 30 | 0 / 30 |
| Five servers | 30 / 30 | 0 / 30 |
| Cross-origin redirects | 30 / 30 | 0 / 30 |
| Total | 82 / 90 | 0 / 90 |

These figures support developing the pool, without proving safety or tracing
socket-close ordering. Lost replies remain a separate unresolved fault
(SwiftMCP #471); crash-truncated observations cannot establish request loss rates.
The supervisor accepted the finite comparison on #11.

## Open-stream repeat

The earlier open-stream row had 23/30 baseline and 19/30 pool parent timeouts.
It is inconclusive. Sixty sequential bursts with six-second reply timeouts can
outlast the 60-second process deadline in either mode. A parent timeout alone
does not show a pool deadlock or establish SwiftMCP #471 as its cause.

WindowsSessionPoolMeasurement now repeats **only** baseline-open and pool-open,
30 fresh independent processes each. Do not combine these results with the old
open-stream row: the workload has changed. Its launcher and loopback server were
adapted from SwiftMCP #466, commit 7a7ae93. No external servers are contacted.

Each process keeps eight caller sessions with ephemeral configurations and
unlimited connections per host, as before. Each worker opens four heartbeat
streams and runs **six** bursts of ten finite requests (480 finite attempts per
process). Configuration equivalence, including store identity, still determines
companion sharing. Both modes use the same workload. Streams are consumed while
finite requests run, then explicitly cancelled. Their 120-second resource limit
outlives the unchanged 60-second parent deadline. Both stream setup and finite
requests use an explicit two-second idle timeout. Heartbeats arrive every 0.1s.
Four serial setup waits plus six serial bursts of concurrent timeout waits give
about 20 seconds of timeout waiting per worker, leaving deadline headroom for
scheduling and cancellation. This is a workload budget, not a hard runtime bound.

Two children run at once with alternating mode order. The launch budget remains
24 minutes. Child output is retained in the CI log before temporary files are
removed. SUMMARY reports crashes, processes with observed error -1001 (lost
replies), parent timeouts, incomplete workloads and other errors separately.
These columns overlap. Parent timeouts remain separate from crashes and now also
fail an assertion: an unfinished repeat must not be accepted silently.

Logs identify stream-header, stream-body, finite-header and finite-body errors,
request and burst elapsed times, each worker's finite completion and cancellation,
heartbeat bytes, and pool session/reservation counts. Missing streams, premature
stream termination and reservations remaining five seconds after readers stop
are reported as other errors. Finite reply failures still count as completed
attempts, not successes. For the repeat to support an open-stream recommendation,
check all 60 child records, stream setup/health, all 480 attempts per surviving
process, and cancellation/reservation completion, not just crash counts.

Use the phase and timing records to distinguish repeated -1001 waits from stream
setup/cancellation or reservation retention. Baseline -1001 waits cannot be caused
by pool reservations because that mode bypasses them. Similar waits in both modes
would be consistent with the separate lost-reply fault, but would not identify
its underlying cause. A pool-only stall needs investigation before adoption.
The old logs and this static budget do not yet answer that empirical question.

Save the full Windows job log before cancelling the remaining jobs in this
measurement-only run. Report results on SwiftCross #11 only; do not cross-post to
SwiftMCP or the Swift project's repositories. No merge or release is authorized.

## Production requirements and recommendation

A production implementation still needs:

- A session retention budget per configuration/origin and across the process,
  plus idle lifetime and reclamation rules. Active streams cannot lose their
  reservations. A hard total cap conflicts with unlimited immediate admission;
  the admission/backpressure trade-off needs an explicit API/design decision.
- Safe shutdown after task-completion callbacks, including cancellation races,
  and Windows stress evidence that invalidation/reclamation does not reproduce
  the cached-socket teardown crash. The prototype retains its high-water session
  count until process exit; it demonstrates no safe eviction policy.
- One end-to-end resource deadline across same-origin and cross-origin redirects,
  propagating the remaining time when a replacement task starts. Idle timeout,
  redirect limit and cancellation must remain distinct and be tested together.
  The prototype resets Foundation's resource timeout on cross-origin handoff.

The accepted finite results justify further development. Keep #12 a draft with
auto-merge off while the revised open-stream comparison is pending. The final
build-for-production recommendation must account for its completed workload,
lost replies and cancellation evidence; this change claims no new Windows figures.

## Local evidence and limits

The macOS build and unfiltered suite exercise reservation and credential-filtering
logic. FoundationNetworking and Windows integration/measurement code are compiled
out on macOS, so those checks cannot establish Windows compilation or behavior.
The revised open-stream workload must be built and measured by the Windows job.
