# BUG: `_setState:` aborts when two invocations are pending

## Summary

`MulleInvocationQueue` asserts in `-[MulleInvocationQueue _setState:]` as soon as
the queue thread starts a second invocation while another is already queued.
That is the normal state of an invocation queue under load, so any producer that
occasionally runs ahead of the consumer aborts the process in a Debug build.

Aborts within a second or two at 60 Hz. Found while turning
`MulleUIVideoGenerator --serve` into a render | encode | cast pipeline.

## Environment

- Linux, mulle-objc, Debug build (`assert` active)
- MulleInvocationQueue at `1f8aa57` (develop)
- MulleThread at `ad2845b` (develop)
- Queue created with
  `MulleInvocationQueueCatchesExceptions | MulleInvocationQueueTerminateWaitsForCompletion`,
  capacity 0, `start` sent, then one `addInvocation:` per rendered frame from the
  main thread while the queue thread consumes them.

## Symptom

```
MulleUIVideoGenerator: MulleInvocationQueue.m:289:
  -[MulleInvocationQueue _setState:]:
  Assertion `(NSUInteger) _mulle_atomic_pointer_read( &_atomic_state) != state' failed.
```

Backtrace (queue thread):

```
#8  -[MulleInvocationQueue _setState:]            MulleInvocationQueue.m:289
#9  mulle_objc_object_call
#10 -[MulleInvocationQueue invokeNextInvocation:] MulleInvocationQueue.m:370
#11 mulle_objc_object_call_inline_variable
#12 __NSInvocationInvokeWithTargetAndMessageSignature
#14 -[NSInvocation invoke]
#17 -[NSThread main]
#20 -[MulleThread main]
#23 bouncyBounce
```

`state` at `_setState:` is `2`, i.e. `MulleInvocationQueueRun`.

## Why the shipped tests do not catch it

`test/20-invocationqueue/simple.m` queues two invocations and calls
`-invokeNextInvocation:` twice, so it exercises exactly this sequence. Its last
recorded run (`simple.tmp.stderr`, windows cross build) contains

```
MulleInvocationQueueRun
MulleInvocationQueueRun
```

and does not abort. That is because the test configures
`MulleInvocationQueueMessageDelegateOnExecutionThread`: `_setState:` then writes
`state | MulleInvocationQueueNotified` (0x8000), so the second call compares
`Run | Notified` against `Run` and finds them different. The test also has no
expected `simple.stderr` (only `simple.stdout`), so the duplicate notification is
neither checked nor able to fail it.

Without that configuration the state stays exactly `Run`, the comparison is
equal, and the process aborts. `MulleUIVideoGenerator` uses
`MulleInvocationQueueCatchesExceptions | MulleInvocationQueueTerminateWaitsForCompletion`,
so it aborts on the first frame that overlaps with the previous one.

## Cause

`_setState:` is private and is only called from MulleInvocationQueue's own
methods, that is, on the queue's execution thread. Nothing in the producer sets
the state, so the repeated `Run` is entirely the queue's own doing:

In `invokeNextInvocation:`:

```objc
invocation = [ self popInvocation:&isFinal];
...
[ self _setState:MulleInvocationQueueRun];
...
[ invocation invoke];
...
return( MulleThreadContinueMain);       // line 411
```

`MulleThread -main` loops and calls `invokeNextInvocation:` again immediately
when the return value is `MulleThreadContinueMain`. If the queue still holds
another invocation, the next pop succeeds and `_setState:MulleInvocationQueueRun`
runs again, with `_atomic_state` still `Run` from the previous iteration.
`MulleInvocationQueuePop` does not change the state, so there is no intermediate
`Empty`.

The assert was added in `e77b6ce` (2024-11-16, "improve thread safety and
invocation queue handling"); `[self _setState:MulleInvocationQueueRun]` dates
from the first revision and has always run once per invocation.

Minimal trigger:

1. `queue = [MulleInvocationQueue invocationQueueWithCapacity:0 configuration:0];`
2. `[queue start];`
3. `[queue addInvocation:first];` (first invocation takes long enough that the
   producer queues a second one before it finishes)
4. `[queue addInvocation:second];`
5. Abort in `_setState:` when `second` is popped.

## Expected

Two queued invocations are the point of a queue. Either:

- `_setState:` tolerates writing the base state that is already set (`Run -> Run`,
  `Empty -> Empty`): the write is idempotent, and a notification per invocation
  is what `simple.tmp.stderr` above shows, or
- `invokeNextInvocation:` transitions through `MulleInvocationQueueEmpty` (or
  the idle path) before starting the next invocation.

The same failure mode exists for `Empty -> Empty`: a queue thread that is woken
without a new invocation (e.g. a nudge that lost the race with a push) pops
empty twice and aborts.

## Impact

Every producer/consumer pipeline in the framework (video encoding, streaming,
file writing) hits this whenever the consumer briefly falls behind. A per-frame
producer at 60 Hz reaches it in about a second.

## Workaround in MulleUIVideoGenerator

The generator keeps at most one invocation outstanding per queue and only
enqueues while the queue reports `MulleInvocationQueueEmpty`, which serializes
frame hand-off and deliberately drops frames instead of queueing them. Fine for
a live preview, but throughput suffers, and any other user of the queue has to
rediscover this constraint.
