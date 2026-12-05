---
name: triage
description: Drain the fleet finding queue and the product board's Triage section - verify each finding held for automated triage against the current code, then dispatch only the clear and urgent ones, route the rest to the owner or the roadmap, and close the fixed or obsolete ones. Use when the session digest reports findings awaiting the triage drain, when the fleet is otherwise idle, or when the user invokes /triage. It is the judgment half of bin/fm-triage-findings.sh, which does the mechanics.
user-invocable: true
metadata:
  internal: true
---

# triage

A filed finding used to sit under a captain hold until a human read it, and almost none of them needed a human: a measured queue of 44 held every one for a review that 41 never required.
So the default flipped.
A finding is now filed under a machine-drainable **verify** hold, and this skill is what drains it: it verifies the finding against the code as it stands today and acts on what it finds.
Only clear and urgent work starts on its own, so the fleet and the developer pipeline do not overload.

The split is deliberate.
`bin/fm-triage-findings.sh` is the mechanical half - it lists the queue and applies a verdict, and it never opens the file a finding points at.
This skill is the judgment half - it reads the code and decides the verdict.
Neither half judges the other's job: the script does not guess whether a finding still reproduces, and this skill does not hand-edit holds.

## When this fires

- The session-start digest reports findings **awaiting the triage drain**, and the fleet is otherwise idle.
- The user invokes `/triage`.
- You have just filed a batch of findings and want them verified now rather than at the next session.

Draining competes with live supervision for one thread of attention, so drain when the fleet is quiet, not while you are steering crews.
The queue does not rot - a held finding waits safely - so there is no urgency that overrides supervision.

## The one thing this skill must never do

**Never dispatch a finding you have not verified in the current code.**
The whole point of the flip is that a machine verifies before work starts; skipping the read and dispatching on the finding's say-so re-creates the exact bug where unreviewed findings became work.
A finding is a claim made at some past moment about some past state of the code.
Your job is to decide whether it is still true now.

## Running a drain

### 1. Pull a bounded batch

```sh
bin/fm-triage-findings.sh list
```

It prints one JSON object per line - `id`, `title`, `repo`, `where` (the `file:line` the finding names), `why`, `expected`, `created`, `age_days` - capped at a handful so you verify a batch rather than the whole queue.
An empty list means the queue is drained; stop.
Pass `--limit N` to size the batch to how much verification you can give it in one pass.

### 2. Verify each finding against the code as it stands

This is the judgment, and it is a **fresh read of the current code**, not a re-reading of the finding.
Hand the batch to a verification agent whose whole task is: for each finding, open `where` in the repository it names, decide whether the defect the finding describes still reproduces there today, and return a verdict with the evidence that settles it.
Delegate it - the read is project-specific work and its file dumps do not belong in your context - and require one verdict per finding, each carrying the `file:line` and the fact that decided it.

The verdicts, and what each means:

- **fixed** - the code already does the right thing. The defect the finding describes is not present at `where` (or wherever it moved). Evidence names the code that fixes it. Filings that were already resolved between filing and now land here, and they must close on the evidence, not be dispatched as if still open.
- **obsolete** - the finding no longer applies at all: the code it pointed at is gone, the design changed out from under it, or a later correction in the finding's own body withdrew it. Evidence names what makes it moot.
- **duplicate** - another open finding already describes the same defect. Pass its id with `--duplicate-of`. Evidence names what makes them the same defect.
A finding that is still real gets one of four routes.
Apply these bars in order, and stop at the first that matches:

1. **roadmap** - really big work: more than one card of work, a new capability, or work one pull request cannot deliver. Do not split it.
2. **needs-decision** - unclear work: a choice is open, the finding has no observable result and you cannot write one, or it contradicts itself, the code, or the direction. It must carry the exact questions.
3. **real-urgent** - clear AND urgent. Clear: no open question, and an observable result. Urgent: S0, S1, or an S2 that breaks a real flow or corrupts data, numbers or verdicts. An S2 with an easy workaround that harms nobody's result is not urgent, and an S3 is never urgent. This is the only route that starts work.
4. **later** - clear but not urgent: very small, picky, polish, nice to have, cosmetic, or S3 that does not block quality. The owner decides when to build it; the script asks "When should this be built?". Do not close it as low value; close only a truly speculative idea with no user or runtime value, as **obsolete**.

Judge the severity yourself from the code, and pass it with `--severity`; without it the script uses the filed one.
When the read is ambiguous - you cannot tell whether it reproduces without running it - treat it as real and route it by the bars: a wrongly-closed defect costs more than a routed one.

### 3. Apply each verdict

One call per finding, and the evidence is not optional - a closed finding must say why it closed:

```sh
bin/fm-triage-findings.sh apply <id> --verdict fixed    --evidence "<what makes it already-fixed, with file:line>"
bin/fm-triage-findings.sh apply <id> --verdict obsolete --evidence "<what makes it moot>"
bin/fm-triage-findings.sh apply <id> --verdict duplicate --duplicate-of <other-id> --evidence "<why they are the same defect>"
bin/fm-triage-findings.sh apply <id> --verdict real-urgent    --evidence "<the line and the failure, and why it is urgent>" --severity <S0|S1|S2>
bin/fm-triage-findings.sh apply <id> --verdict later          --evidence "<the line and the failure>" [--question "<any real question>"]
bin/fm-triage-findings.sh apply <id> --verdict roadmap        --evidence "<why it is more than one card>"
bin/fm-triage-findings.sh apply <id> --verdict needs-decision --evidence "<what you verified>" --question "<the exact call the captain must make>"
```

`apply` never drops a finding: a tracker failure leaves the finding on its hold, so a half-applied batch loses nothing.
Recover by re-running `list` and applying only what it still returns - `list` shows only open verify holds, so a finding you already resolved never comes back.
Do not re-apply from a saved id list: a re-apply is a no-op only while the finding is still visible, and closing more than ten findings prunes the oldest closed ones off the tracker, so a stale id then errors instead.

**The safety floor is the script's, not yours.**
`apply --verdict real-urgent` scans the finding's own text for anything destructive, irreversible, or security-sensitive - privilege, secrets, history rewrites, data deletion, production deploys - and on a match it escalates to the captain instead of dispatching, whatever your verdict.
So you verify honestly and let the floor catch the dangerous ones; you do not have to hand-hold them, and you cannot override it by calling something real-urgent.
When you see `escalated:` on a `real-urgent` verdict, that is the floor doing its job.
The script also applies `real-urgent` on an S3 finding as `later`.

### 4. Loop, then report the split

Repeat from step 1 until `list` is empty.
Then tell the captain the outcome in plain terms - how many findings became work, how many went to the roadmap, how many closed as already-fixed or obsolete, and every question that now needs their call, each with its finding.
Report the questions as questions, not as "the drain is done": the dispatched and closed findings are bookkeeping, but an escalated decision is the one thing that was actually waiting for them.

## Draining the product board

A finding about a product repository is filed as a card in the board's Triage section, not in the fleet backlog.
Drain it the same way, with `--asana` on every call, and `--repo <owner/repo>` for a repository that has its own board:

```sh
bin/fm-triage-findings.sh list --asana --repo <owner/repo>
bin/fm-triage-findings.sh apply <card-gid> --asana --repo <owner/repo> --verdict real-urgent --evidence "<the line and the failure>"
```

The verdicts and the safety floor are the same.
Each route lands in a board section that `config/product-tracker` names per board; the script's header owns which.
A `fixed`, `obsolete` or `duplicate` card is completed, and a duplicate's text is first copied onto the card it repeats.
Each record also carries `severity`; verify the S0 and S1 cards first.

## The first drain of an old queue

A queue filed before the default flipped is still held the old way - kind captain, the generic reason "unreviewed finding - triage before dispatching".
Move it onto the verify hold once, before the first drain:

```sh
bin/fm-triage-findings.sh migrate
```

It re-labels only the generically-held rows and leaves a real captain question alone, and it is idempotent.
A second run reports nothing left to migrate.
After that the queue drains like any other.
