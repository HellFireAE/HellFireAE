# jq definitions shared by compas.sh and agent-gate-compas.sh (re-gate 11: one validator, two readers). Anchors are \A and \z.
def lab_ok: type == "string" and test("\\A[A-Za-z0-9._:-]{1,64}\\z") and . != "." and . != "..";
def intnum: type == "number" and . >= 0 and floor == .;
def phase_ok: IN("explore","plan","execute","verify","grade","done","quarantine");
def flag_ok($k): (has($k) | not) or (.[$k] | type) == "boolean";
def entry_ok: type == "object"
  and (.phase | phase_ok)
  and (.explored | type) == "boolean" and (.planned | type) == "boolean" and (.executed | type) == "boolean"
  and (.recon_pending | type) == "boolean" and (.plan_pending | type) == "boolean"
  and (.strikes | intnum)
  and ((has("last_fail") | not) or .last_fail == null
       or ((.last_fail | type) == "object" and (.last_fail.class | IN("counted","learning")) and (.last_fail.open | type) == "boolean"))
  and ((has("legacy_label") | not) or (.legacy_label | type) == "string");
def state_ok: type == "object" and (.session_id | type) == "string" and (.repo_tier | type) == "string"
  and (.tracks | type) == "object" and ([.tracks | keys_unsorted[] | lab_ok] | all) and ([.tracks[] | entry_ok] | all);
def legacy_ok: type == "object" and (has("tracks") | not) and (.phase | phase_ok) and (.strikes | intnum)
  and ((has("repo_tier") | not) or (.repo_tier | type) == "string")
  and flag_ok("explored") and flag_ok("planned") and flag_ok("executed") and flag_ok("recon_pending") and flag_ok("plan_pending");
