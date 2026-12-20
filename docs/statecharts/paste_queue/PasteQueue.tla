---- MODULE PasteQueue ----
EXTENDS Naturals, Sequences

CONSTANTS Tokens

VARIABLES phase, queue, sent, activeTap

vars == <<phase, queue, sent, activeTap>>

Phases == {"idle", "collecting", "dispensing", "done"}

HasToken(seq, t) == \E i \in 1..Len(seq) : seq[i] = t

Init ==
  /\ phase = "idle"
  /\ queue = <<>>
  /\ sent = <<>>
  /\ activeTap = FALSE

Toggle(t) ==
  LET remaining == SelectSeq(queue, LAMBDA x : x # t)
  IN
  /\ phase \in {"idle", "collecting"}
  /\ t \in Tokens
  /\ \/ /\ ~HasToken(queue, t)
        /\ queue' = Append(queue, t)
        /\ phase' = "collecting"
        /\ activeTap' = TRUE
     \/ /\ HasToken(queue, t)
        /\ queue' = remaining
        /\ phase' = IF remaining = <<>> THEN "idle" ELSE "collecting"
        /\ activeTap' = (remaining # <<>>)
  /\ sent' = sent

ToggleA == Toggle("a")
ToggleB == Toggle("b")

Start ==
  /\ phase = "collecting"
  /\ Len(queue) > 0
  /\ phase' = "dispensing"
  /\ activeTap' = TRUE
  /\ UNCHANGED <<queue, sent>>

Send ==
  /\ phase = "dispensing"
  /\ Len(queue) > 0
  /\ sent' = Append(sent, Head(queue))
  /\ queue' = Tail(queue)
  /\ phase' = IF Len(queue) = 1 THEN "done" ELSE "dispensing"
  /\ activeTap' = (Len(queue) > 1)

Skip ==
  /\ phase = "dispensing"
  /\ Len(queue) > 0
  /\ queue' = Tail(queue)
  /\ phase' = IF Len(queue) = 1 THEN "done" ELSE "dispensing"
  /\ activeTap' = (Len(queue) > 1)
  /\ UNCHANGED sent

Cancel ==
  /\ phase \in {"collecting", "dispensing"}
  /\ phase' = "idle"
  /\ queue' = <<>>
  /\ sent' = <<>>
  /\ activeTap' = FALSE

ReturnIdle ==
  /\ phase = "done"
  /\ phase' = "idle"
  /\ queue' = <<>>
  /\ sent' = <<>>
  /\ activeTap' = FALSE

Next == ToggleA \/ ToggleB \/ Start \/ Send \/ Skip \/ Cancel \/ ReturnIdle

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ phase \in Phases
  /\ \A i \in 1..Len(queue) : queue[i] \in Tokens
  /\ \A i \in 1..Len(sent) : sent[i] \in Tokens
  /\ activeTap \in BOOLEAN

QueueUnique ==
  \A i, j \in 1..Len(queue) : (i # j) => (queue[i] # queue[j])

CollectingHasItems ==
  (phase = "collecting") => (Len(queue) > 0)

DispensingHasItems ==
  (phase = "dispensing") => (Len(queue) > 0)

TerminalEmptyQueue ==
  (phase \in {"idle", "done"}) => (Len(queue) = 0)

SentNotRequeued ==
  \A i \in 1..Len(sent) :
    \A j \in 1..Len(queue) : sent[i] # queue[j]

TapFollowsPhase ==
  activeTap <=> (phase \in {"collecting", "dispensing"})
====
