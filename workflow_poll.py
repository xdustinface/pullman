"""Where each pull request stands, answered on the page's workflow poll.

Reads every live session once per poll, works out which pull requests have a
review, converge or work session running, and hands the account-move pass the
same facts. It also does the board's periodic tidying, throttled, because this
is the one request that keeps arriving while anyone is looking at the board.
"""

from __future__ import annotations

import os
import time
from concurrent.futures import ThreadPoolExecutor

import backends
import backlog
import conversations
import labels
import sessions
import todos
import trunkred
import workflow
from account_mover import advance_account_move
from actions.common import reap_detached

# How often the board tidies after itself. The reaping itself lives in
# sessions.py and terminals.py; this is only the cadence.
#
# There is deliberately no idle timeout by default. A session for an open pull
# request is held state, not garbage — an address-first review's conversation
# is what /fix acts on, so reaping it for being hours idle breaks the Fix
# button and loses the findings. The bounds are the ones that mean something:
# a session never outlives its pull request, and the keep-warm count caps how
# many exist. An operator who wants an idle timeout anyway can set
# PATCHLY_BOARD_SESSION_TTL in seconds.
MAINTENANCE_INTERVAL = 300.0
# How many sessions the workflow poll reads at once. Eight because the work is
# waiting on subprocesses rather than burning CPU, and because the machine this
# runs on is usually busy with the builds the board exists to watch.
SESSION_FACT_WORKERS = 8
# How long a converge session may be silent before it is reported as idle
# rather than running. Generous: a Claude between agent turns can be quiet for
# a few seconds, and calling a live run idle is the worse error of the two.
CONVERGE_QUIET_SECONDS = 45.0
# How long a live converge run may go without any of its transcripts being
# written before it is reported as stalled. Its session sits silent at the
# prompt while the workflow works, so silence there is normal; its agents write
# on every reply and tool result, and a single tool call is capped well under
# this, so an hour of nothing is a run that is no longer moving.
CONVERGE_STALL_SECONDS = 3600.0
SESSION_TTL = float(os.environ.get("PATCHLY_BOARD_SESSION_TTL", 0)) or None


def maintain(server) -> None:
    """Reap what nobody can still want, on the poll the page already does.

    It rides the workflow poll because that is the one request guaranteed
    to keep arriving while anyone is looking at the board, throttled so
    the steady state stays one zmx list every few minutes. What it reaps:
    anything past the keep-warm count, abandoned terminal bridges, and the
    detached runs and gates that have exited since the last pass.
    Idle age is not on that list — an idle session for an open pull
    request is held state. Neither is a closed pull request's session: a
    merge session keeps working after the merge (rebasing stacked
    children), so its pull stays on the board as a merged card and only
    the card's dismiss button reaps it.
    """
    now = time.time()
    if now - server.last_maintenance < MAINTENANCE_INTERVAL:
        return
    server.last_maintenance = now
    engine = backends.current()
    killed = engine.reap(ttl=SESSION_TTL)
    gone = server.terminals.sweep()
    exited = reap_detached()
    # Backlogs whose card can no longer be put back. Keyed on the same
    # question the session pool asks, so a card in the trash keeps its
    # queue for exactly as long as the undo that would want it.
    dropped = backlog.prune(todos.remembered_ids())
    if killed or gone or exited or dropped:
        ended = killed + gone + [f"pid {pid}" for pid in exited] + dropped
        print(f"board: reaped {', '.join(ended)}", flush=True)


def session_facts(engine, live_sessions: list) -> dict[str, tuple[bool, float | None, str]]:
    """`(exited, silent_for, screen)` per session, read concurrently.

    The work is a backend round trip per answer, so it is nearly all waiting
    and a small pool collapses it. Bounded rather than one thread per
    session: a fleet of sixty would otherwise launch sixty subprocesses at
    once on a machine already under the load that makes this slow.
    """
    if not live_sessions:
        return {}

    def read(sess) -> tuple[str, tuple[bool, float | None, str]]:
        return sess.name, (
            engine.exited(sess.name),
            engine.silent_for(sess.name),
            engine.screen(sess.name),
        )

    workers = min(SESSION_FACT_WORKERS, len(live_sessions))
    with ThreadPoolExecutor(max_workers=workers, thread_name_prefix="board-session") as pool:
        return dict(pool.map(read, live_sessions))


def poll(server) -> dict:
    """Where each pull request stands: reviews running, verdicts, gates.

    Pane text is only captured for review sessions that have not settled a
    verdict for the current head yet, so the steady state costs one zmx
    list per poll rather than a capture per session.
    """
    maintain(server)
    pulls = server.board.snapshot().get("pulls") or []
    engine = backends.current()
    live: dict[str, str] = {}
    converge: dict[str, str] = {}
    idle: set[str] = set()
    # Pull requests with a session still printing, whatever kind it is. A
    # merged card's only exit kills its sessions, and the session that
    # matters there is the merge run — which keeps working long after the
    # merge itself, rebasing stacked children and closing resolved issues.
    # Offering that exit mid-rebase is offering to kill the work, so the
    # button waits for silence. Deliberately not asked of the kind: whatever
    # is printing is work somebody is waiting on.
    #
    # "Printing" means on this poll *and* the one before, not "printed at
    # some point in the last threshold". A session that prints once is not
    # working, and one thing that prints once is opening it: attaching
    # repaints the screen, the resize announces itself, and Claude redraws
    # its prompt. Read as "printed recently" that made looking at an idle
    # session mark it busy for the whole window — so checking whether a
    # session was safe to remove was what took the button away. A working
    # Claude prints continuously, its own spinner included, so it satisfies
    # both polls and stays protected.
    busy: set[str] = set()
    printing: set[str] = set()
    work: dict[str, str] = {}
    # Todo id -> the pull request its `/pr` run opened, for the work cards
    # the page may fold into that pull request's card. Positive attribution
    # only: every way the link can fail leaves the id out of here, and the
    # page reads an absent id as "keep the work card where it is".
    folded: dict[str, str] = {}
    printed_before = server.printed_last
    by_pr = {str(p.get("number")): p for p in pulls}
    # Who is waiting on a person, gathered over every session the board owns
    # rather than only the ones that reach a card. A work session's card is
    # its todo, and the pull request it may also be attributed to is a
    # different card; both are answered from this one pass.
    watch = server.attention
    now = time.time()
    live_sessions = engine.live()
    # Every per-session fact this poll needs, read exactly once each.
    #
    # `exited` and `silent_for` were asked twice per session — once here and
    # again inside the state helper — and on this backend neither is a cheap
    # lookup: `exited` reads the whole session table and `silent_for` dumps
    # the session's entire scrollback to measure how much of it is new. At 29
    # sessions that was well over a hundred processes and a full history dump
    # per session on every poll, which is what made the board slow to answer
    # and slow to list its sessions at all.
    #
    # Gathered inside one batch and on a small pool. Each of these answers
    # costs a round trip to the backend, and on zmx two of them are answered
    # by dumping the session's scrollback — so the fleet was walked serially
    # at two dumps a session. The batch collapses that to one dump each and
    # the pool overlaps the waiting, which is nearly all of it. At 66
    # sessions the pair went from about 1.3s to under 0.2s, on a poll the
    # page repeats every two seconds.
    with engine.batch():
        facts = session_facts(engine, live_sessions)
    ended = {name: f[0] for name, f in facts.items()}
    quiet_for = {name: f[1] for name, f in facts.items()}
    waiting: dict[str, float | None] = {}
    for sess in live_sessions:
        watch.observe(sess.name, facts[sess.name][2], now)
        waiting[sess.name] = watch.waiting_since(sess.name, now)
    watch.forget({s.name for s in live_sessions})
    account_move = advance_account_move(server, engine, live_sessions, facts, waiting)
    work_attention = {
        s.pr: waiting[s.name]
        for s in live_sessions
        if s.kind == sessions.WORK_KIND and waiting[s.name] is not None
    }
    pr_waiting: dict[str, list[float | None]] = {}
    for sess in live_sessions:
        # Which pull request this session is really about, which for a `/pr`
        # run started from the todo list is not what it is keyed by. Resolved
        # before anything else in the loop so every answer below — busy,
        # liveness, the card's session state — is about the same pull
        # request rather than about a todo id nothing on the board matches.
        pr = attributed_pr(sess, by_pr)
        if pr is None:
            continue
        # A pull request may hold several sessions — its own, a converge, a
        # review — and it is only waiting on somebody when none of them is
        # working. One session still going is the pull request progressing,
        # whatever the others are parked on.
        pr_waiting.setdefault(pr, []).append(waiting[sess.name])
        quiet = quiet_for[sess.name]
        # Zero means the output grew since this was last asked, which is the
        # only reading that says anything happened *between* polls.
        if not ended[sess.name] and quiet == 0.0:
            printing.add(sess.name)
            if sess.name in printed_before:
                busy.add(pr)
        if sess.kind == sessions.WORK_KIND:
            work[pr] = session_state(ended[sess.name], quiet)
            folded[sess.pr] = pr
            continue
        if sess.kind == "converge":
            state_now = session_state(ended[sess.name], quiet)
            if state_now == "idle" and (by_pr[pr].get("pr_run") or {}).get("running"):
                state_now = quiet_run_state(workflow.claude_id(pr, "converge"), now)
            converge[pr] = state_now
            continue
        if not sess.is_review:
            continue
        record = workflow._load(pr)
        review = record.get("review") or {}
        head = str(by_pr[pr].get("head_sha") or "")
        if review.get("verdict") and review.get("sha") == head:
            # Settled for this head: report the record, skip the capture.
            continue
        # A session whose Claude has exited is not a review in progress.
        # Reporting one as running is how a card sat on "review running…"
        # for hours after the review had actually finished or died.
        if ended[sess.name]:
            continue
        live[pr] = engine.text(sess.name)
        # Same rule as converge: a review whose pane has stopped printing
        # is a session sitting at its prompt, not a review in progress.
        if quiet is not None and quiet >= CONVERGE_QUIET_SECONDS:
            idle.add(pr)
    # Recorded after the whole pass, so every session is compared against the
    # same previous poll rather than against a set being rewritten under it.
    server.printed_last = printing
    # Only where every one of the pull request's sessions is waiting, and
    # timed from the one that has waited longest, since that is how long the
    # pull request as a whole has been stalled.
    # Never a card whose converge stopped `base-broken`: its session sits at
    # its prompt because the board restarts it once the trunk is fixed, so there
    # is nothing for a person to answer there.
    attention_by_pr = {
        pr: min(held)
        for pr, held in pr_waiting.items()
        if held
        and all(h is not None for h in held)
        and not trunkred.waiting_on_trunk(by_pr.get(pr))
    }
    snapshot = workflow.snapshot(pulls, live, converge, idle, work, attention_by_pr)
    return {
        "workflow": snapshot,
        # Read off the snapshot rather than re-opening every record: it
        # was just built from them. The page has always consumed this
        # key; nothing ever sent it, so every pin was written and then
        # dropped on the floor.
        "pins": sorted(pr for pr, entry in snapshot.items() if entry.get("pinned")),
        "busy": sorted(busy),
        "work_attention": work_attention,
        "work_folded": folded,
        "account_move": account_move,
    }


def session_state(ended: bool, quiet: float | None) -> str:
    """`running`, `idle` or `ended`, from facts the caller already has.

    The distinction the card depends on: a session existing is NOT its
    command running. Stopping converge leaves its Claude sitting at a
    prompt, which reported "running" for ever. A working Claude prints
    continuously — its spinner is output — so silence past the threshold is
    a session at its prompt.

    Takes the two readings rather than the backend, because asking for them
    here meant asking twice per session for facts the poll had already
    gathered, and on this backend neither is cheap.
    """
    if ended:
        return "ended"
    return "running" if quiet is not None and quiet < CONVERGE_QUIET_SECONDS else "idle"


def quiet_run_state(cid: str | None, now: float) -> str:
    """`running` or `stalled`, for a live run whose session has gone quiet.

    Only an hour of nothing written is called stalled. A transcript that
    cannot be found is no evidence, and calling a working run stuck is the
    worse error of the two.
    """
    written = conversations.last_written(cid)
    if written is not None and now - written >= CONVERGE_STALL_SECONDS:
        return "stalled"
    return "running"


def attributed_pr(sess: sessions.Session, by_pr: dict[str, dict]) -> str | None:
    """The pull request on the board this session belongs to, or None.

    For every kind but one that is what the session is keyed by. The
    exception is a `/pr` run started from the todo list: it is keyed by the
    todo id because no pull request existed when it began, and nothing
    re-keys it when the run opens one. So its own Claude is asked instead —
    `/pr` labels its session with the number the moment `gh pr create`
    returns, and the board already remembers which conversation that is.

    The branch is the fallback, and it is a fact rather than a guess. That
    second label is written when the worktree is made and the pull request
    one only once `gh pr create` returns, so a run that drops the later call
    leaves a session and a pull request that both name the same branch and
    nothing joining them — which is exactly what happened to the card this
    was written for. Matched only when *one* open pull request has that head
    branch: two would make it a choice, and choosing is the guessing this
    refuses to do.

    A work session naming no pull request and no branch on the board is
    attributed to nothing rather than guessed at: the card saying less is
    the state it was already in, and the card saying the wrong thing is the
    fault being fixed. Nothing is inferred from a title, a topic or a
    timestamp — a session claiming the wrong pull request is worse than one
    claiming none.

    Failing is safe because nothing is ever removed on the strength of a
    failure. The page folds a work card into a pull request's card only on
    a positive answer here, so every way this can return None — no label
    written yet, a pull request the board has not polled, a conversation id
    that no longer resolves — leaves both cards exactly where they are.
    """
    if sess.kind != sessions.WORK_KIND:
        return sess.pr if sess.pr in by_pr else None
    cid = workflow.claude_id(sess.pr, sessions.WORK_KIND)
    if not cid:
        return None
    named = next((pr for pr in labels.pull_requests(cid) if pr in by_pr), None)
    if named is not None:
        return named
    wanted = labels.branch(cid)
    if not wanted:
        return None
    on_branch = [pr for pr, pull in by_pr.items() if str(pull.get("branch") or "") == wanted]
    return on_branch[0] if len(on_branch) == 1 else None
