# Windows session pool

On Windows with Swift 6.1 to 6.4, `URLSession.bytes(for:)` and `bytes(from:)`
spread their requests over several sessions with at most four running transfers
each. This avoids a crash in `dispatch.dll` ([SwiftMCP #465]). Other platforms and
later Swift versions don't use the pool, and there is no public API for it.
Requests with a delegate, `bytes(for:delegate:)`, use it too.

## When to remove it

Remove the pool when Swift 6.5 is the oldest Windows toolchain SwiftCross
supports. **curl 8.10.0** fixes the crash.

| Swift | curl pinned for the toolchain | Pool |
| --- | --- | --- |
| 6.1 to 6.4 | 8.9.1 | used |
| 6.5 (`release/6.5.x`, `main`) | 8.20.0 | not compiled in |

- The pins are from `utils/update_checkout/update-checkout-config.json` in
  swiftlang/swift, read at `swift-6.3.1-RELEASE`, `swift-6.4.2-RELEASE` and
  `main` on 2026-12-28.
- The fix is [curl a58b50f], first released in 8.10.0.
- A Windows test checks the version the running toolchain reports.
- Swift 6.5 on Windows has not been tested. It uses one session per
  configuration, as every other platform does.

To remove it, make `streamingBytes(for:)` in `URLSession+AsyncBytes.swift` call
`unpooledStreamingBytes(for:)` everywhere for requests without a delegate, as it
does on Linux. `StreamChain` and `StreamingRedirect.swift` stay, because requests
with a delegate need them on every platform. Then delete the
`#if os(Windows) && compiler(<6.5)` blocks in that file,
`StreamingSessionPool.swift` and the pool's tests.

## The crash

curl keeps finished connections for reuse, up to four per running transfer in a
session. When a transfer ends and more are kept, curl closes one. Version 8.9.1
closes that socket without first telling Foundation to stop watching it, and
libdispatch then fails on the closed socket. With four transfers per session
there are never more than four connections, so curl has none to close early.

## Places and sessions

- Sessions are separate per configuration and origin (scheme, host and port).
- A request takes a place before its task is created and gives it back when the
  task has completed. A cancelled task gives it back at its completion too.
- A request never waits. If every matching session is full, a new one opens.
- The fullest session with a free place is used first, so that the others run
  empty and can be closed.

### Connections per host

`httpMaximumConnectionsPerHost` applies to each session, because Foundation hands
it to curl per session. With the pool it is therefore **no longer a limit for the
host**: a caller that sets it to 1 and starts five streams to one server opens two
connections, where one session opens one. The default limit is affected too once
enough requests run at the same time.

Keeping the limit across sessions would need a queue for requests, which the pool
avoids on purpose.

## Closing idle sessions

| Rule | Value |
| --- | --- |
| Session with a place taken | never closed, counts against no limit |
| Idle session | closed after 60 s |
| Idle sessions kept in the process | 8, beyond that the longest-idle first |
| Earliest closing after the last task | 5 s, even over the limit |

There is no limit on sessions in use. One would need a queue or an error.

A session is taken out of the table under the lock that grants places, so no
task can start in it. It is then told to finish, and released once it has
reported that it is closed.

From curl 8.11 on, releasing a session can abort the process
([swift-corelibs-foundation #5203]). That is another reason not to use the pool
with later toolchains.

## Redirects

Foundation follows a redirect within an origin itself. For one to another
origin, the pool ends the task, gives the place back and continues with a new
task in a session of that origin. The limit of 20 redirects covers the whole
chain.

The new request is what Foundation 6.3.1 and 6.4.2 send when they follow the
redirect themselves:

- **Headers:** all of the original request's, including `Authorization` and
  `Cookie`.
- **Cookies:** none are added from the cookie store. Foundation adds them only to
  the first request.
- **Body:** none, even for 307 and 308. Foundation drops it. A `POST` keeps its
  content type. The default type that Foundation adds to a `POST` ends when a
  later redirect turns the request into a `GET`.

Tests compare the header names and values the other server receives with and
without the pool. One header differs in a space, which has no meaning in HTTP:
for a `POST` without a content type, Foundation's `HTTPURLProtocol.swift` adds
the literal `Content-Type:application/x-www-form-urlencoded`, while the pool sets
it as a normal header, which the same file writes with a space after the colon.

### Requests with a delegate

The caller's delegate decides about every redirect, also within an origin. This
works the same with and without the pool:

- Foundation is told at once not to follow. That ends the task and gives its
  place back.
- The caller is asked on its own session's delegate queue and may answer at any
  time. No place is taken while the request waits.
- If the caller follows, the request continues as a new task, as described
  above. If it refuses, it gets the redirect's response and body.

Foundation can't be left waiting for the caller: it stops the process when a
redirect is answered after the task was cancelled or reached its time limit.

What Foundation doesn't allow:

- **Ending at a redirect's headers:** Foundation 6.4.2 reports a redirect only
  after its body has arrived, and keeps that body in memory. Cancelling the Swift
  task still ends the request.
- **Authentication challenges:** they are not passed on. Foundation delivers the
  `401` and its body before it asks, so the caller already has the response when
  the challenge comes. It also stops the process for some answers, such as a
  credential for digest authentication. Up to Swift 6.3 it never completes a
  challenged request without a stored credential. SwiftCross therefore ends the
  request there, and the caller gets the `401`. Without a delegate, Foundation's
  handling stays as it is.

### Time limits

A redirect restarts no overall time limit, because there is none: Foundation
6.3.1 and 6.4.2 store `timeoutIntervalForResource` but never use it. The pool
adds none either, as that would end requests on Windows that run today.

`timeoutIntervalForRequest` limits the time without data. Foundation starts it
again at every redirect, with or without the pool.

A test fails if Foundation begins to enforce the resource limit. The pool then
has to carry the remaining time across a redirect.

### Cancellation

Foundation stops the process if a redirect is answered after the task's
cancellation was handled. The pool therefore answers under the lock that also
guards cancelling:

- Cancelled before the answer: no answer is given, and the cancelled task ends.
- Cancelled after the pool ended the task: no new task starts, no place is taken
  and the stream ends with `URLError.cancelled`.

## What the pool does not cover

- `URLSession.data(for:)` and other requests that don't go through `bytes`.
- Lost replies ([SwiftMCP #471]), a separate fault.

## Measurement

`WindowsSessionPoolMeasurement` compares the pool with one session per
configuration, in 30 processes per side and setting. It is off unless
`SWIFTCROSS_POOL_MEASURE` names a setting:

| Setting | Workload per process, from eight sessions at once |
| --- | --- |
| `one` | 60 bursts of ten requests to one server |
| `five` | the same, spread over five servers |
| `redirect` | the same, each redirected to another of the five |
| `open` | 6 bursts beside four open streams per session |
| `close` | 20 bursts to two servers, all sessions closed after each |
| `refuse` | 60 bursts over five servers, the caller's delegate refuses each redirect |
| `early` | 60 bursts over five servers, half end after the headers, half after 5 bytes |

In `refuse` and `early` the other side is Foundation itself: data tasks of one
plain session with a delegate. `SWIFTCROSS_POOL_MEASURE_PROCESSES` changes the
number of processes per side, to split a measurement over several jobs.

First five settings: Swift 6.4.2, curl 8.9.1, `windows-2025-vs2026` image 20261213.340.1, 2026-12-28,
[run 52224810753]:

| Setting | Crashed, one session | Crashed, pool | Lost replies, one session | Lost replies, pool |
| --- | ---: | ---: | ---: | ---: |
| `one` | 1 of 30 | 0 of 30 | 352 of 139,200 (0.25 %) | 259 of 144,000 (0.18 %) |
| `five` | 30 of 30 | 0 of 30 | no process finished | 117 of 144,000 (0.08 %) |
| `redirect` | 30 of 30 | 0 of 30 | no process finished | 226 of 144,000 (0.16 %) |
| `open` | 0 of 30 | 0 of 30 | 194 of 14,400 (1.35 %) | 238 of 14,400 (1.65 %) |
| `close` | 9 of 30 | 0 of 30 | 80 of 33,600 (0.24 %) | 36 of 48,000 (0.08 %) |

- Lost replies are requests that timed out, counted in processes that finished.
- Every pool process finished without another error, gave back every place it
  took and never had more than four in one session.
- In `close`, each pool process closed all of its 610 to 640 sessions, after a
  quiet period of 0.25 s instead of 5 s. The other settings used the normal
  limits and closed up to 211 sessions per process.
- The most sessions open at once were 80 per process, in `redirect`.

Requests with a delegate, 90 processes per side in six jobs per setting, same
toolchain, image and day, [run 52289273770]:

| Setting | Crashed, Foundation | Crashed, pool | Lost replies, Foundation | Lost replies, pool |
| --- | ---: | ---: | ---: | ---: |
| `refuse` | 49 of 90 | 0 of 90 | 227 of 196,800 (0.12 %) | 610 of 432,000 (0.14 %) |
| `early` | 0 of 90 | 0 of 90 | 0 of 432,000 | 0 of 432,000 |

Every pool process finished without another error and gave back every place.

What the figures don't show:

- **Crash rate:** no crash in 30 processes still allows a true rate of up to
  about 10 % per setting.
- **`refuse`:** no crash in 90 processes still allows a true rate of up to about
  3 %.
- **`early`:** Foundation alone didn't crash either. This shows that ending early
  does no harm in the pool, not that the pool prevents a crash there.
- **`one`:** only 1 of 30 processes crashed without the pool, against 22 of 30 in
  the prototype's measurement. The cause is not known, so this setting says
  little about the pool this time.
- **Lost replies:** the pool lost a larger share with open streams and a smaller
  one with `one` and `close`. Whether the pool causes either is not established.
- **TLS:** the test server speaks plain HTTP. Closing sessions with TLS
  connections was not measured.

[run 52289273770]: https://github.com/Cocoanetics/SwiftCross/actions/runs/52289273770
[run 52224810753]: https://github.com/Cocoanetics/SwiftCross/actions/runs/52224810753
[SwiftMCP #465]: https://github.com/Cocoanetics/SwiftMCP/issues/465
[SwiftMCP #471]: https://github.com/Cocoanetics/SwiftMCP/issues/471
[curl a58b50f]: https://github.com/curl/curl/commit/a58b50fca6eb543896a7c1cb05bb21aa1fc49251
[swift-corelibs-foundation #5203]: https://github.com/swiftlang/swift-corelibs-foundation/issues/5203
