# reviewer-answer.jq — whose answer a review session's is, read off its transcript.
#
#   driver_log_events <log> | jq -c -s --argjson want '["code-review"]' -f driver/reviewer-answer.jq
#
# The review brief runs its reviewer through a Skill call, and the CLI runs that skill
# in a context of its own: every event of it carries the Skill call's id in
# `parent_tool_use_id`. The session was started with `--json-schema`, so that context
# holds the answer tool too, and the reviewer usually ENDS on it — it answers the
# contract itself. The CLI hands the session only the reviewer's last TEXT, and a
# reviewer that ended on a tool call has none: the session is told "Skill execution
# completed", looks at the change for a minute by hand, and answers for itself.
#
# Measured over 1,770 stored review transcripts: the session was handed no review in
# 1,529 (86%). The reviewer had written 12,071 findings in those; 10,410 never reached
# the session's answer, 101 of them graded critical, and 496 reviews answered SHIP while
# the reviewer's own answer held a Critical or a Major.
#
# So the reviewer's own answer is the review, and the session's is used only when it IS
# the reviewer's. One object out:
#
#   {"how": "own", "answer": {…}}   the reviewer answered the contract in its own
#                                   context, and the answer tool accepted it. "typed" is
#                                   the verdict it typed; the answer's is read off its
#                                   findings (read_off, below), and its skills are the
#                                   session's own Skill calls, never the list it typed
#   {"how": "session"}              the reviewer ran in the session itself (no context
#                                   of its own), or ended on its review as text, which
#                                   the Skill call handed the session: its answer stands
#   {"how": "unread", "why": …}     the reviewer answered with no finding, and nothing
#                                   its context ran or read names a file the change
#                                   touches. A clean review of a change nobody opened is
#                                   no review. 41 stored reviews, 38 of them on one CLI
#                                   version: the brief named the trunk as the thing to
#                                   review, and the trunk against itself is empty. A
#                                   reviewer that opened the change and has a question
#                                   is "own": its question is handled as any other
#   {"how": "silent"}               the reviewer's context ended on neither: the Skill
#                                   call came back with no result, or with none of the
#                                   reviewer's words. The session had nothing to report
#                                   from, so its answer is no review
#   {"how": "none"}                 no reviewer was called at the session's own level
#
# $want: the skills that are the reviewer. Empty: any Skill call the session made.
# $files (optional): the paths the change touches, as the driver diffed it.
# The LAST such call is the review; an earlier one is a review the session ran again.

def blocks: (.message.content // []) | if type == "array" then .[] else empty end | select(type == "object");
def skill_name: [.input.skill, .input.name, .input.command]
  | map(select(type == "string" and length > 0)) | first // ""
  | sub("^\\s*/"; "") | sub("\\s.*$"; "");

# What a Skill call handed back, as text. The reviewer's last message is not an event
# of its own in the stream: it reaches the transcript only inside this result.
def result_text: (.content // "") | if type == "array" then [.[] | select(type == "object") | .text // ""] | join("\n")
  elif type == "string" then . else "" end;
# The reviewer's own words in it: the CLI's wrapper lines taken off. A reviewer that ended
# on a tool call leaves the CLI's "Skill execution completed" and nothing else.
def own_words: gsub("<tools-used-before-summary>[^<]*</tools-used-before-summary>"; "")
  | gsub("(?m)^Skill \"[^\"]*\" completed \\(forked execution\\)\\.\\s*$"; "")
  | gsub("(?m)^Result:\\s*$"; "") | gsub("(?m)^Skill execution completed\\s*$"; "");

# ITS VERDICT IS READ OFF ITS FINDINGS, and a finding it left untagged is this change's.
# The reviewer never reads the brief: it has the answer tool's schema, and the rules a
# schema sent to a model cannot carry (SHIP beside harm is refused, a panel tags every
# finding) are the ones its answer would be refused on. The session cannot mend the
# reviewer's answer when asked again, so the two facts the findings already decide are
# derived here, once, instead of typed beside them.
def read_off:
  if type != "object" then . else
    .findings = [(.findings // [])[] | if type == "object" and (has("tag") | not) then .tag = "important" else . end]
    | .verdict = (if ([.findings[] | select(type == "object" and .tag != "pre-existing")] | length) > 0 then "BLOCKED" else "SHIP" end)
  end;

# Everything the reviewer's context ran and was shown: its tool calls and their results.
def worked: [.[] | blocks | if .type == "tool_use" then (.input | tojson) elif .type == "tool_result" then result_text else empty end] | join("\n");
def opened($files): worked as $w | any($files[]; . as $f | ($f | type) == "string" and ($f | length) > 0 and ($w | contains($f)));

($ARGS.named.files // []) as $files
| [.[] | select(type == "object")] as $ev
| ([$ev[] | select(.type == "assistant" and (.parent_tool_use_id // null) == null) | blocks
    | select(.type == "tool_use" and .name == "Skill")
    | select(($want | length) == 0 or (skill_name as $n | $want | index($n)) != null)
    | .id] | last) as $call
| if $call == null then {how: "none"}
  else
    [$ev[] | select((.parent_tool_use_id // null) == $call)] as $own
    # The CLI's own field for the reviewer's last message first; the result's text, with
    # the CLI's wrapper lines taken off, where an older CLI wrote no such field.
    # THE SKILLS ARE READ OFF THE SESSION'S OWN SKILL CALLS, as the verdict is read off the
    # findings. The reviewer's context invoked none and cannot know which skill it is
    # running under: it answers `skills: []`, which is true there and refused by the
    # contract, and the review parked as unreadable on every run (#936).
    | ([$ev[] | select(.type == "assistant" and (.parent_tool_use_id // null) == null) | blocks
        | select(.type == "tool_use" and .name == "Skill") | skill_name | select(length > 0)] | unique) as $ran
    | ([$ev[] | select(.type == "user" and (.parent_tool_use_id // null) == null)
        | . as $e | blocks | select(.type == "tool_result" and .tool_use_id == $call)
        | (if ($e.tool_use_result | type) == "object" and ($e.tool_use_result.result | type) == "string"
           then $e.tool_use_result.result else result_text end)] | last // "" | own_words) as $said
    | if ($own | length) == 0 then {how: "session", why: "the reviewer ran in the session itself"}
      else
        # An answer the tool refused (it did not meet the contract) is not an answer.
        ([$own[] | select(.type == "user") | blocks
            | select(.type == "tool_result" and (.is_error // false) != true) | .tool_use_id]) as $accepted
        | ([$own[] | select(.type == "assistant") | blocks
            | select(.type == "tool_use" and .name == "StructuredOutput")
            | select(.id as $i | ($accepted | index($i)) != null) | .input] | last) as $answer
        | if $answer != null and (($answer.findings // []) | length) == 0 and ($files | length) > 0 and ($own | opened($files) | not)
          then {how: "unread", why: ("the reviewer reported nothing, and nothing it ran or read names a file this change touches"
                 + (($answer.question // $answer.notes // "" | tostring | .[0:300]) as $it | if ($it | test("\\S")) then "; it said: " + $it else "" end))}
          elif $answer != null then {how: "own", typed: ($answer.verdict // "" | tostring | ascii_upcase),
                 answer: ($answer | read_off | if type == "object" then .skills = $ran else . end)}
          elif ($said | test("\\S")) then {how: "session", why: "the reviewer ended on its review as text"}
          else {how: "silent"} end
      end
  end
