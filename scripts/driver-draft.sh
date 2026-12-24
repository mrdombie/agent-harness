#!/usr/bin/env bash
# driver-draft.sh — the mark that tells a draft the machine made from a person's draft.
#
#   . driver-draft.sh           DRIVER_DRAFT_JQ
#
# person-stop.sh reads a PR whose last convert_to_draft is a person's login as a person
# saying "not yet", and a build and a person can share one token. So a machine that puts a
# PR back to draft posts a comment carrying the mark below right after its own
# conversion: a draft whose last conversion has a mark at or after it is the machine's. A
# person's later conversion is newer than every mark, so it still stops the machine.
# plain-build.sh never drafts a PR; the mark is read on pull requests that carry one.

# def driver_draft($c; $pc): $c is the last convert_to_draft event, $pc the PR's comments.
DRIVER_DRAFT_JQ='
  def driver_draft($c; $pc): $c != null
    and any($pc[]?; ((.body // "") | contains("<!-- harness:driver-draft -->"))
                    and ((.created_at // "") >= ($c.created_at // "~")));
'
