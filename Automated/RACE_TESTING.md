# Race-condition testing

How to write a test that actually catches a given concurrency bug in this SDK, and how to prove the
test is trustworthy. Methodology first: the right detector depends on what kind of shared state is
racing, so start by classifying that.

## 1. Classify the shared state first

The detector that will actually fire depends on what's being shared. Four cases cover almost
everything here:

- **Immortal scalar or pointer** — the slot is written concurrently but the pointee is never freed
  (e.g. a state-machine field that only ever points at long-lived singletons). On arm64 an aligned
  load/store can't tear, so the race is formal (undefined behavior) but won't misbehave observably.
  A static "is this declared atomic?" assertion is the deterministic guard.
- **Strong pointer whose pointee CAN be freed concurrently** — a `nonatomic` strong property
  reassigned on one thread while another reads it (e.g. `TeakSession.serverSessionId`). Aligned-load
  atomicity stops a torn pointer, but not use-after-free: the reader loads the pointer, the writer's
  setter releases and frees the old object, and the reader then retains and dereferences freed
  memory. This is the dangerous case — and, as §2 shows, the one ThreadSanitizer is blind to.
- **Mutable container** — an `NSMutableDictionary` / `NSMutableArray` mutated on two threads at once
  (e.g. the `userProfile` string-attributes dict). The container's internal backing buffer
  reallocates on mutation, so a concurrent access touches freed/moved memory. Atomicity of the
  pointer to the container does nothing here; the access itself must be serialized.
- **Scalar under a compound read-modify-write** — a counter incremented (`self.foo++`) from more
  than one thread (e.g. `TeakSession.sessionVectorClock`). The pointee can't be freed and the
  aligned load/store can't tear, so this isn't the UAF case — but a plain atomic property is still
  not enough, because the increment is a separate atomic get then a separate atomic set, and two
  threads can race between them and drop an update. The fix is a true atomic RMW (`atomic_fetch_add`
  on an `_Atomic`-qualified scalar); see §3a for the detector.

The class tells you which tool below will fire — and, just as important, which will stay silent
while the bug is still there.

## The revert check (trustworthiness gate)

**A race test you haven't watched fail is not yet a test.** Every technique below — TSan test,
dynamic crash repro, static assertion — is only trustworthy once you have:

1. seen it **RED** with the bug present (fix reverted or not yet applied), and
2. seen it **GREEN** with the fix in place.

A test that stays green when you revert the fix guards nothing — it will stay green when the bug
comes back, too. Do the revert, watch the red, restore the fix, watch the green. Skip this and
you've written decoration, not a guard. This gate is non-negotiable, and it applies to every
technique below equally.

## 2. ThreadSanitizer: what it catches, what it's blind to

TSan instruments memory accesses in first-party (Teak) code and reports when two threads touch the
same location without synchronization and at least one writes.

**It catches races where both sides are instrumented.** The mutable-container case is the sweet
spot: two threads mutating the same `NSMutableDictionary` both execute instrumented code, and TSan
reports `race on NSMutableDictionary`. Live template:
`testUserProfileAttributeDictIsSerializedUnderConcurrency` in
`Automated/AutomatedTests/RaceTripwireTests.m` drives the real attribute setter from two threads;
with the serialization fix it stays green, and reverting the fix (removing the operationQueue hop)
makes TSan fire. Open it as a starting point for a container-race test.

The mutate-vs-*enumerate* shape is caught just as reliably as two setters, and this was measured:
`testTeakLinkRouteRegistryIsSerializedUnderConcurrency` races the registry's `setObject:forKey:`
against a concurrent `countByEnumeratingWithState:`; reverting its `@synchronized` fired `race on
NSMutableDictionary` on 20/20 separate-process runs — effectively deterministic (a structural collision,
not a probabilistic sampling window). Both sides are instrumented
Foundation, so TSan pairs them — even though the write lands deep in CoreFoundation's dictionary
machinery. (Foundation's own "mutated while being enumerated" `NSGenericException` guard is the same
bug's off-TSan face — the production crash — but on the TSan lane the race report is what surfaces
first.) The lesson: reach for the container class in §1, not the load-bearing detail of two setters
vs. a setter-and-enumerator — any mutation concurrent with any access to the same container is the
sweet spot TSan sees.

**It is blind to the nonatomic-strong use-after-free.** For a `nonatomic` strong property, the
synthesized setter's store lands inside `objc_storeStrong` — libobjc, which is not instrumented.
TSan sees the reader's instrumented load of the ivar but never the writer's store, so it never pairs
them into a race and reports nothing. This was confirmed empirically against
`TeakSession.serverSessionId`: hammering the real setter and getter on two threads for hundreds of
thousands of iterations produced **zero** TSan output, even though the code is unambiguously racing
(see §3, where the same probe crashes hard).

> **Rule: a green TSan run does not mean "safe."** It clears the both-sides-instrumented classes
> (mutable containers, first-party field races). It says nothing about a nonatomic-strong pointer
> whose release lives in libobjc. Never read a green TSan as proof that a freeable-pointer property
> is race-free.

**A related but distinct case: TSan partially sees it, and the report rate tracks the crash rate.**
Not every nonatomic-strong write is fully invisible to TSan — it depends on what's on each side of
the race. `+[TeakTrackEventBatchedRequest currentBatchForSession:]` returned a `static` strong
variable outside the `@synchronized` block that guards it — a plain function-local static, not a
synthesized property getter. Here TSan *does* sometimes report the race, but "sometimes" is doing
real work: measured against the reverted code, the TSan-report rate and the crash rate track each
other, drawn from the identical set of runs (~0.95 per fresh-process 8-thread round at the test's
shipped N=250). An earlier ~0.90 figure here was an in-process pooled-rounds average — later rounds
run weaker as the heap warms, which is exactly why the shipped multi-round design is validated
end-to-end rather than trusted from the `1-(1-p)^M` formula (see the test's own source comment for
those validated rates). A single TSan run, or even a handful, is not a reliable "is this fixed" signal
either way — treat a report the same as a crash (strong evidence of a real bug), but don't read its
*absence* as proof there isn't one.

When the crash rate is already high enough per attempt, amplify reliability with independent rounds
instead of building a dynamic crash-repro harness (§3): measure the per-round red rate `p`
empirically (15-20+ samples — 4-6 swings too widely to pin down), pick the smallest `M` clearing your
reliability target via `aggregate = 1-(1-p)^M`, then **validate the actual shipped M-round design end
to end**. The formula assumes independent rounds, but in-process rounds share heap layout and
scheduler state and could in principle correlate — don't trust the math alone; run ~20 reverted and
~20 fixed invocations of the real test and confirm the observed rates hold. Document `p`, `M`, and
the resulting aggregate directly in the test's source comment — a probabilistic guard is only honest
if the reliability it claims is visible next to the code, not buried in a PR thread. Live example:
`testCurrentBatchForSessionSentReadIsSerializedUnderConcurrency` in
`Automated/AutomatedTests/TeakBatchedRequestRaceTests.m`.

## 3. The dynamic crash repro (for the class TSan can't see)

The nonatomic-strong UAF has no TSan signal, but it is not undetectable: CoreFoundation's
reference-count machinery has an always-on over-release guard that traps (`SIGTRAP` /
`EXC_BREAKPOINT` in `_CFRelease`) when an object is released below a retain count of zero. The race
drives exactly that — the reader retains a pointer the writer already freed, then releases it — so a
well-built repro crashes deterministically, with or without TSan.

Building one that's trustworthy (a green must mean "no bug," not "I missed the window"):

- **Drive the real production accessors** — not a hand-rolled reconstruction. A model proves things
  about the model, not about the SDK.
- **Writer thread: assign fresh, distinct, heap-allocated strings over 15 characters.** Short
  strings become tagged pointers, which are not heap objects and never deallocate — the old value
  never frees, the UAF never happens, and you get a false green. Long unique strings force a real
  allocation and a real free on each overwrite.
- **Reader thread: load via the getter and touch the pointee** (e.g. read `.length`), not just the
  pointer. The dereference is what lands in freed memory during the load→retain window.
- **Overlap for real** — a spin-barrier rendezvous so both threads bust out together and race for
  their full duration, not a single-signal gate that lets one finish before the other wakes.
- **Iterate hard** — hundreds of thousands of iterations. At 500k the `serverSessionId` probe
  crashed 10/10 runs; tune the count up until the crash is effectively deterministic.

The skeleton above is validated against CFString-backed pointees (`NSString`). For a plain-object
pointee, a shallow property/ivar read can false-green — freed memory gets reused by a same-shaped
allocation quickly enough that the read lands on something that still looks "valid." Touch the isa
instead (e.g. `NSStringFromClass([obj class]).length`) to force a class-table lookup that reliably
traps on freed/reused memory, and expect to need a higher iteration count — roughly 10x — to
reproduce as deterministically as the CFString case. That 10x is a crash margin, not slack (see §6),
so for a standing per-commit guard on a plain-object pointee, use the snapshot-retention check in
§3b instead. No standing test uses the plain-object variant; reach for it when you need to show
that a production crash is real. The NSString tests in `RaceTripwireTests.m` are the live
two-thread repros.

Make sure the writer's old values actually free inside the loop. A value that comes back from a
factory method or a collection literal (`@{…}`, `@[…]`) can sit in the writer thread's autorelease
pool, and the pool doesn't drain until the loop ends, so nothing frees during the race and the test
is a false green. Measured on the `test_race` lane (TSan) for `launchDataOperation`: a writer
assigning `[TeakLaunchDataOperation unattributed]` stayed green with the property nonatomic, and 999
of 1000 replaced operations were still alive after reassignment; with `alloc`/`init` it was 0 of
1000 and the repro crashes. `additionalData`'s and `stateChain`'s repros had the same false green
with a dictionary and an array literal. Allocate directly in the writer, and if a shape stays green
under a revert, check with a `__weak` reference that the replaced value is actually gone.

Minimal skeleton (drop into an XCTest case; `raceBlockA:blockB:` is the spin-barrier helper in
`RaceTripwireTests.m`):

```objc
// `property` is a nonatomic strong pointer whose pointee can be freed (e.g. TeakSession.serverSessionId).
// If it's internal, re-declare it in a class extension in the test file so the accessors compile.
- (void)testPropertyDynamicUAF {
  MyType* object = /* a live instance whose accessor you can drive — see the construction note below */;
  const int N = 500000;
  [self raceBlockA:^{
    for (int i = 0; i < N; i++) {
      // Real setter: objc_storeStrong releases the prior value. Fresh >15-char heap string each time.
      object.property = [[NSString alloc] initWithFormat:@"race-probe-value-%d", i];
    }
  }
            blockB:^{
              for (int i = 0; i < N; i++) {
                NSString* s = object.property;  // real getter: nonatomic load; ARC retains into s
                (void)s.length;                 // touch the pointee inside the load->retain window
              }
            }];
}
```

**Construction note:** you only need an instance whose accessors you can drive, not a fully wired
one. If the type's designated initializer has side effects, or its `dealloc` assumes init ran (e.g.
it removes an observer that only init registered), construct a bare instance and keep it alive for
the test's duration rather than letting it deinit — the synthesized accessors are the real
production code regardless of whether init ran.

Then apply the **revert check**: run it against the unfixed property and watch it crash; apply the
fix (§4) and watch the crash vanish. Red→green.

## 3a. The lost-update counter repro (scalar read-modify-write)

The scalar-RMW case from §1 doesn't fit either detector above: no crash to trap (the pointee can't
be freed), and TSan is commonly blind to it for the same reason it's blind to the nonatomic-strong
UAF — the increment's load and store typically resolve through the same kind of uninstrumented
runtime call. The repro instead drives the real increment method from two threads and asserts an
invariant that only holds if every single increment landed:

- **Ticket-set uniqueness** — have each thread collect the value its own increment call *returns*
  into its own set, union the two sets after both finish, and assert the union's size equals the
  total number of calls. A lost update surfaces as a missing or duplicate ticket.
- **Final-count check** — assert the field's value once both threads are done equals the total
  number of increments made across both.

`testSessionVectorClockDoesNotLoseIncrementsUnderConcurrency` in `RaceTripwireTests.m` does both,
driving `TeakSession`'s real `-incrementSessionVectorClock` /
`-markReportDurationSentAndIncrementSessionVectorClock` (each an `atomic_fetch_add` on the same
underlying `atomic_int`). No crash needed — reverting either method to a bare
`self.sessionVectorClock++` on the same atomic-typed property still reliably drops tickets at a few
hundred thousand iterations, same revert-check bar as everything else in this doc.

## 3b. The snapshot-retention check (deterministic, for the same UAF)

The crash repro samples the load→retain window. This check stands in it instead, on one thread, so
it needs no iterations and no particular pointee type:

1. Seed the property with a fresh heap object, so the property is its only owner.
2. Call the real getter through an `objc_msgSend` cast that returns `void*`. ARC adds no retain of
   its own, so this is the reader that has loaded the pointer but not yet retained it.
3. Call the real setter with a new value. That's the writer's release.
4. Assert that a `__weak` reference to the old value is still non-nil.

An atomic getter retains the value under the slot lock and hands back an autoreleased snapshot, so
the old value survives the setter (§4). A nonatomic synthesized getter returns the bare ivar, so the
setter frees it and the weak reference zeroes. That's red on revert as an assertion, not a crash.
The live helper is `-assertGetter:setter:on:keepsSnapshotAliveOf:` in
`AtomicPropertySnapshotTests.m`, which runs in the fast `test` lane since it needs no sanitizer.

Two things it needs to be honest:

- **A freeable value.** A tagged pointer or shared singleton (`@[]`, `+[TeakChannelStatus unknown]`)
  never frees, so it holds the weak reference forever and the test can't go red. The helper asserts
  that the old value is gone once the snapshot's pool drains, which catches this.
- **A synthesized accessor.** The check pins the accessor's contract, not the timing. A hand-written
  getter that loads the ivar and then retains it is still racy but would pass. Don't count on the
  compiler here: `-Watomic-property-with-user-defined-accessor` fires only when an atomic property
  pairs a hand-written getter with a synthesized setter (not when both are hand-written), and
  warnings aren't errors in this project.

## 4. Why `atomic` fixes the nonatomic-strong UAF

Declaring the property `atomic` (strong) routes reads through `objc_getProperty`, which **retains
the value under the property's per-slot spinlock and hands the reader a +1 snapshot.** The reader
now holds its own strong reference across the dereference, so the writer's concurrent release can't
free the object out from under it — the load→retain gap is closed.

This is a different mechanism from aligned-load atomicity. On arm64 the pointer read already doesn't
*tear*; that was never the problem. The problem is *free-during-use*, and only a retained snapshot
(or a lock held across both the read and the use) prevents it. So every read has to go **through
the accessor**: a direct ivar read bypasses the spinlock and reopens the gap.

Multi-read sites still **capture to a local** once and use the local, but that's for consistency,
not memory safety. Each atomic read hands back its own retained snapshot, so reading twice gives two
live objects, but possibly two *different* ones (e.g. `.isFinished` checked on one operation and
`.result` read from its replacement). No crash detector sees that; it's a logic bug, enforced in
review.

## 5. How crashes report, and the standing workflow

The dynamic crash repro takes down the test host — the CF trap is a hard crash, not an assertion
failure, and so is a TSan `halt_on_error` abort. That's fine: xcodebuild records the crash against
the running test, relaunches the host, and runs the remaining tests, so siblings still report. The
`test_race` lane builds `test_output/race/race.xml` from the `.xcresult` (not xcpretty, which drops
a crashed test), so the crash shows up as a failing testcase reading `Crash: Automated (<pid>) …`.
For a TSan abort that text is all the test tab shows; the `race on …` report itself is in the scan
log and the CI artifacts. A watchdog-caught deadlock is an ordinary assertion failure, and a test
that hangs is failed by the lane's per-test time allowance (`Test exceeded execution time
allowance`) — that covers a hang inside a test, not one in host launch or setup.

Standing tests still ship green:

**Each fix ships its own red→green test in the same PR as the fix.** We do not carry standing red
tests on a branch. The sequence for any concurrency fix is: add the failing test → watch it go red
(crash or assert) → apply the fix → watch the suite go green → ship both together. A green branch
stays green; a red appears only transiently, inside the fix PR that resolves it.

Some race classes don't fit a reliable in-process dynamic repro at all — forced lock-inversion
deadlocks (which hang rather than crash) and dropped-request ordering bugs (which have no data race
to detect and no crash) among them. Those need a different approach — a watchdog timeout, a
forced-interleaving barrier, or a static/structural assertion — chosen when the fix is tackled,
rather than a copy of the crash-repro pattern above.

Cross-object KVO observer add/remove is another: an unserialized add on one session racing a remove
on another for the shared `deviceConfiguration` corrupts KVO's per-object observation info, which
crashes somewhere later and nondeterministically, not at the racing site. The fix serializes all
add/remove under one lock and bounds the observer set by detaching at replacement; the guard is
structural — assert the removal is idempotent and that replacement deterministically detaches the
outgoing session (see `RaceTripwireTests`), rather than trying to trap the corruption. The revert
check still applies: drop the flag or the detach call and watch the structural assertions go red.

## 6. Iteration-bound vs margin-bound — classify before trimming

A slow race test is slow for one of two reasons, and only one of them can be trimmed.

- **Iteration-bound.** The collision is structural: any overlap of the two sides reds it, so
  iterations past the first overlap are waste. Trim N against a measured red rate: revert the fix,
  measure red at a few lower N, pick a value well above the floor, then validate the shipped
  constants end to end (§2). Exemplar: `TeakBatchedRequestRaceTests` — the mutate-while-enumerate
  test reds 50/50 at N=100 and ships at N=1000 (~0.4s, was ~16s).
- **Margin-bound.** N *is* the probability of landing in a sub-microsecond window. Every iteration
  is a lottery ticket, and trimming N trades revert-red reliability for time. Don't trim it; change
  the technique so the window is forced instead of sampled. Exemplar: the plain-object
  atomic-property guards. As two-thread repros at 2M iterations each, they take 2–4s per test under
  TSan; as snapshot-retention checks (§3b, `AtomicPropertySnapshotTests.m`) they're deterministic
  and take about a millisecond.

To tell them apart, ask what a single iteration needs in order to red. If the answer is "the two
threads overlap at all," it's iteration-bound. If it's "a free lands in a gap a few instructions
wide," it's margin-bound.

## 7. Quick reference

| Shared state | Detector | Signal | Example source |
|---|---|---|---|
| Mutable container (dict/array) | ThreadSanitizer | `race on NSMutableDictionary` | `userProfile` string-attributes dict |
| nonatomic-strong, freeable pointee | Dynamic crash repro (CF over-release trap) | `SIGTRAP` in `_CFRelease` | `TeakSession.serverSessionId` |
| nonatomic-strong, freeable pointee (deterministic) | Snapshot-retention check (§3b) | weak ref zeroed, assertion red | `TeakSession.userProfile`, `TeakSession.launchDataOperation`, `Teak.logListener` |
| static/ivar strong pointer, return outside lock | ThreadSanitizer (partial) + measured rounds multiplier | race report **or** crash, rate ≈ crash rate | `TeakTrackEventBatchedRequest.currentBatch` |
| Immortal scalar/pointer | Static atomic-declaration assertion | assertion red | state-machine fields |
| Cross-object KVO add/remove (shared observee) | Structural assertion (idempotent removal + detached-at-replacement) | assertion red | `TeakSession` deviceConfiguration observers |
| Scalar read-modify-write (`foo++` from >1 thread) | Ticket-set/final-count assertion | duplicate/missing ticket or wrong final count | `TeakSession.sessionVectorClock` |
| Deadlock / dropped-order | No in-process race signal | case-by-case: watchdog, barrier, structural | — |

Whatever the technique, it isn't a guard until you've run the **revert check** and watched it fail.
