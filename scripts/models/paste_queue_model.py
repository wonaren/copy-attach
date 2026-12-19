from dataclasses import dataclass
from itertools import product
import sys


TOKENS = ("a", "b", "c")
ACTIONS = ("toggle_a", "toggle_b", "toggle_c", "start", "send", "skip", "cancel")


@dataclass(frozen=True)
class State:
    phase: str = "idle"
    queue: tuple = ()
    sent: tuple = ()
    active_tap: bool = False


def transition(state, action):
    if action.startswith("toggle_"):
        token = action[-1]
        if state.phase not in ("idle", "collecting"):
            return None
        queue = list(state.queue)
        if token in queue:
            queue.remove(token)
        else:
            queue.append(token)
        return State("collecting", tuple(queue), state.sent, True) if queue else State()
    if action == "start" and state.phase == "collecting" and state.queue:
        return State("dispatching", state.queue, state.sent, True)
    if action in ("send", "skip") and state.phase == "dispatching" and state.queue:
        queue = state.queue[1:]
        sent = state.sent + (state.queue[0],) if action == "send" else state.sent
        return State("dispatching", queue, sent, bool(queue)) if queue else State("done", (), sent, False)
    if action == "cancel" and state.phase in ("collecting", "dispatching"):
        return State("cancelled", (), state.sent, False)
    return None


def check(state):
    assert len(state.queue) == len(set(state.queue))
    assert all(token in TOKENS for token in state.queue + state.sent)
    assert state.phase in {"idle", "collecting", "dispatching", "done", "cancelled"}
    assert state.active_tap == (state.phase in {"collecting", "dispatching"})
    assert state.phase in {"idle", "done", "cancelled"} or state.queue
    assert state.phase in {"idle", "collecting"} or not any(token in state.queue for token in state.sent)
    if state.phase in {"done", "cancelled"}:
        implies_not_queue(state)


def implies_not_queue(state):
    assert not state.queue


def explore(depth=8):
    frontier = {State()}
    visited = set(frontier)
    for _ in range(depth):
        next_frontier = set()
        for state in frontier:
            check(state)
            for action in ACTIONS:
                result = transition(state, action)
                if result is not None:
                    check(result)
                    if result not in visited:
                        visited.add(result)
                        next_frontier.add(result)
        frontier = next_frontier
    return len(visited)


if __name__ == "__main__":
    count = explore()
    print(f"paste queue state model: {count} states, invariants PASS")
