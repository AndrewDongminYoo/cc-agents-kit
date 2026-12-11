#!/usr/bin/env bash
# PreToolUse hook (matcher: Bash): scans the staged diff for credentials before
# a `git commit` runs. This is the commit-time counterpart to
# secrets-path-guard.sh, which blocks *reading* secret files — a value can
# still reach a diff by being typed, pasted, or written by a generator, and
# review is too late once it is in a commit.
# High-confidence patterns only: a guard that cries wolf gets switched off.
# It is not a replacement for a full scanner — run trufflehog or gitleaks in CI
# for entropy-based detection. Must fail open (exit 0) on any empty/malformed
# input so unrelated tool calls are never blocked.

set -euo pipefail

HOOK_INPUT=$(cat 2>/dev/null || echo '{}')

# Opt-out: set CC_GUARD_DISABLE_STAGED_SECRET=1 to disable this hook. Checked after stdin is
# drained so a disabled hook never leaves the harness writing to a closed pipe.
[[ -n "${CC_GUARD_DISABLE_STAGED_SECRET:-}" ]] && exit 0
COMMAND=$(printf '%s' "$HOOK_INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null || true)
[[ -z "$COMMAND" ]] && exit 0

block_unparsed() {
  echo "Blocked: could not safely parse this git commit command. Run a single git commit with explicit, conventionally quoted arguments so the effective commit candidate can be scanned." >&2
  exit 2
}

# Separate message for the same reason as block_config_override below: the
# command that lands here is usually not a commit, and naming one sends the
# reader hunting for a commit that is not there. It is reached when an unquoted
# expansion sits where the subcommand could be -- `git -C $R log`, or a git call
# inside a `for` loop over an unquoted path -- so the actionable fix is quoting,
# not rewriting a commit. 0.2.7 already narrowed which `-C` expansions are
# judged, and read-only calls kept being refused after it: over 2026-09-04..12,
# 18 refusals carried no `commit` token at all, on status, log, rev-parse,
# diff, ls-files, branch and worktree. Refusal is correct -- an unquoted
# expansion can still carry `commit` in words this parser never sees -- so only
# the advice changes here.
block_unquoted_expansion() {
  echo "Blocked: an unquoted expansion sits where git's subcommand could be, so this hook cannot tell whether the command commits — it is not necessarily a commit at all. Quote the expansion (\"\$VAR\") so it cannot split into extra words, or write the value literally." >&2
  exit 2
}

# Separate message: the command above is usually not a commit at all, and the
# parse advice would send the reader looking for one that is not there.
block_config_override() {
  echo "Blocked: this command sets git configuration with -c or --config-env before a subcommand this hook cannot identify. Command-scoped config can rename commit through an alias, directly or through an include, so the staged diff cannot be cleared. Drop the -c override, or name the subcommand's real work in a separate command." >&2
  exit 2
}

# Separate message: the program itself is what cannot be read. `g=git; $g commit`
# and `$(command -v git) commit` run a commit, but only `commit` is visible here,
# and a word that expands to git can carry its own -C or -c as well, so there is
# no candidate to scan. The fix is to name git, not to requote anything.
block_indirect_commit() {
  echo "Blocked: \`commit\` follows a program name this hook cannot read — a variable, a command substitution, or a shell function it could not follow — so this may be a git commit whose repository and options are unknown. Call git by name (git commit ...) so the staged diff can be scanned." >&2
  exit 2
}

# Separate message: no `commit` need be visible (`G=git; $G log`). The program
# word expands a variable the same command assigns git or commit to (#71).
block_assigned_program() {
  echo "Blocked: a word that may run as the program expands a variable this command assigns a value holding git or commit, so it is a program name this hook cannot read, and it may be a git commit whose repository and options are unknown. It is not necessarily a commit: a read-only git through such a variable is refused too. Call git by name (git commit ..., git log ...) so the staged diff can be scanned." >&2
  exit 2
}

# A redirection this parse does not follow (a process substitution target, one
# where -C's value should be, one whose quoting is unsure) sits where git's
# words are read, so the words after it cannot be placed. Rather than guess,
# git itself is refused: its subcommand can be spelled many ways (`-c
# alias.ci=commit ci`). A program this hook cannot read is judged, as
# elsewhere, only on a `commit` later in the same command; the search crosses
# parentheses and stops at the next ;, | or & outside them (one inside, as in
# `> >(cat | cat) commit`, does not end the outer command).
refuse_commit_ahead() {
  local ahead depth=0
  [[ -n "$indirect" ]] || block_unparsed
  for ((ahead = $1; ahead < token_count; ahead++)); do
    case "${TOKENS[ahead]}" in
      "$BOUNDARY_PREFIX(" | "$BOUNDARY_PREFIX\$(") depth=$((depth + 1)) ;;
      "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$)" | "$BOUNDARY_PREFIX\$)+") ((depth == 0)) || depth=$((depth - 1)) ;;
      "$BOUNDARY_PREFIX;" | "$BOUNDARY_PREFIX|" | "$BOUNDARY_PREFIX&") ((depth > 0)) || return 0 ;;
      commit)
        [[ -z "$indirect" ]] || block_indirect_commit
        block_unparsed
        ;;
    esac
  done
}

# Where the program itself cannot be placed (the name exec -a gives it, a
# process substitution before it), a git or a program this hook cannot read
# anywhere later in the same command is refused, over the same span. With a
# second argument, only a git named outright is.
refuse_git_ahead() {
  local ahead depth=0
  for ((ahead = $1; ahead < token_count; ahead++)); do
    case "${TOKENS[ahead]}" in
      "$BOUNDARY_PREFIX(" | "$BOUNDARY_PREFIX\$(") depth=$((depth + 1)) ;;
      "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$)" | "$BOUNDARY_PREFIX\$)+") ((depth == 0)) || depth=$((depth - 1)) ;;
      "$BOUNDARY_PREFIX;" | "$BOUNDARY_PREFIX|" | "$BOUNDARY_PREFIX&") ((depth > 0)) || return 0 ;;
      # git with a redirection glued on (`git>/dev/null`) is git too.
      git | */git | git[\<\>]* | */git[\<\>]*) block_unparsed ;;
    esac
    [[ -n "${2-}" || -z "${TOKEN_EXPANSION[ahead]-}" || "${TOKEN_EXPANSION[ahead]}" == literal ]] || block_unparsed
  done
}

# Whether a runner's value word is a redirection that the shell removes whole:
# one that starts with < or >, or whose text before the first < or > is &, a
# file descriptor number or a {name} (`5>out`, `{fd}>out`). After any other
# text (`KILL>out`), that text stays as the word and only the rest is removed.
# A quoted or escaped prefix is such text too (`'5'>out` is the word 5), so it
# takes the token's index rather than its text, whose quotes are gone.
runner_redirection() {
  local prefix word=${TOKENS[$1]-}
  [[ "$word" == *[\<\>]* && -z "${TOKEN_PREFIX_QUOTED[$1]-}" ]] || return 1
  prefix=${word%%[<>]*}
  [[ "$prefix" == "&" || "$prefix" != *[!0-9]* || "$prefix" =~ $FD_VARNAME ]]
}

# Split arg_word into the word before its first unquoted < or > and the
# operator text after it, at the offset plus one that TOKEN_PREFIX_QUOTED holds.
# The tokenizer counted that offset in bytes, under LC_ALL=C, so the cut is made
# in bytes too: under a UTF-8 locale ${arg_word:n} counts characters, and
# `f 'éé'>x commit` would be cut past the >, reading commit as its target.
cut_call_word() {
  local LC_ALL=C
  redirect_op=${arg_word:$1}
  arg_word=${arg_word:0:$1-1}
}

# Read only the option grammars whose arity is known. Unknown syntax never
# clears a visible git command. These runners execute external programs, so
# their command operand must bypass same-named shell functions.
parse_runner() {
  local kind=$1 word take duration="" value_index
  runner_next=$((token_index + 1))
  [[ "$kind" != timeout ]] || duration=1
  while ((runner_next < token_count)); do
    word=${TOKENS[runner_next]}
    [[ "$word" != "$BOUNDARY_PREFIX"* ]] || break
    if [[ -n "${TOKEN_EXPANSION[runner_next]-}" || "$word" == *[\<\>]* ]]; then
      refuse_git_ahead "$runner_next"
      runner_next=-1
      return
    fi
    take=0
    case "$kind:$word" in
      *:--)
        runner_next=$((runner_next + 1))
        break
        ;;
      nohup:--help | nohup:--version | nice:--help | nice:--version \
        | timeout:--help | timeout:--version | xargs:--help | xargs:--version \
        | sudo:--help | sudo:--version | sudo:-V)
        runner_next=-1
        return
        ;;
      nice:-n | nice:--adjustment | timeout:-s | timeout:--signal | timeout:-k | timeout:--kill-after \
        | sudo:-u | sudo:--user | sudo:-g | sudo:--group | sudo:-h | sudo:--host \
        | sudo:-p | sudo:--prompt | sudo:-C | sudo:--close-from | sudo:-T | sudo:--command-timeout \
        | sudo:-R | sudo:--chroot | sudo:-D | sudo:--chdir | sudo:-r | sudo:--role | sudo:-t | sudo:--type \
        | sudo:-a | sudo:--auth-type | sudo:-c | sudo:--login-class | sudo:-U | sudo:--other-user \
        | xargs:-a | xargs:--arg-file | xargs:-d | xargs:--delimiter | xargs:-E | xargs:-I \
        | xargs:-J | xargs:-R | xargs:-S \
        | xargs:-L | xargs:-n | xargs:--max-args | xargs:-P | xargs:--max-procs \
        | xargs:-s | xargs:--max-chars | xargs:--process-slot-var)
        take=1
        ;;
      # GNU xargs --eof, --replace and --max-lines take an optional value,
      # which binds only when attached (--max-lines=2): the bare word takes
      # nothing, and the word after it is the program.
      nice:--adjustment=* | nice:-n?* | nice:-[0-9]* | nice:--[0-9]* \
        | timeout:--signal=* | timeout:--kill-after=* | timeout:-s?* | timeout:-k?* \
        | timeout:--foreground | timeout:--preserve-status | timeout:--verbose | timeout:-v \
        | sudo:--*=* | sudo:-[acCDghpRrTtUu]?* | sudo:-[AbEHnPS] | sudo:--non-interactive \
        | sudo:--preserve-env | sudo:--set-home | sudo:--stdin | sudo:--background \
        | xargs:--*=* | xargs:-[adEIJLnPRSs]?* | xargs:-[0prtx] | xargs:--null \
        | xargs:--no-run-if-empty | xargs:--interactive | xargs:--verbose | xargs:--exit \
        | xargs:--eof | xargs:--replace | xargs:--max-lines \
        | xargs:-i* | xargs:-l* | xargs:-e*) ;;
      *:-*)
        refuse_git_ahead "$runner_next"
        runner_next=-1
        return
        ;;
      *)
        # sudo permits environment assignments between options. An absolute
        # executable path containing '=' is still a command operand.
        [[ "$kind" == sudo && "$word" == *=* && "$word" != [=/]* ]] || break
        ;;
    esac
    value_index=$((runner_next + take))
    # A redirection where the value should be is removed by the shell, and the
    # runner takes its value from a later word (`nice -n >out 5 git commit`).
    # Which word is not followed: a git later in the command is refused. A
    # value glued before a redirection (`-s KILL>out`) is kept as the value,
    # and a quoted < or > is marked literal, which the expansion test refuses.
    if ((take)) && { [[ -n "${TOKEN_EXPANSION[value_index]-}" || "${TOKENS[value_index]-}" == "$BOUNDARY_PREFIX"* ]] \
      || runner_redirection "$value_index"; }; then
      refuse_git_ahead "$runner_next"
      runner_next=-1
      return
    fi
    runner_next=$((value_index + 1))
  done
  # timeout's first operand is a duration, even after --. A quoted expansion
  # still cannot be trusted here because the tokenizer may split a substitution,
  # and a redirection there (`timeout -- >out 5`) leaves the duration unplaced.
  if [[ -n "$duration" ]]; then
    if [[ -n "${TOKEN_EXPANSION[runner_next]-}" || "${TOKENS[runner_next]-}" == "$BOUNDARY_PREFIX"* ]] \
      || runner_redirection "$runner_next"; then
      refuse_git_ahead "$runner_next"
      runner_next=-1
      return
    fi
    runner_next=$((runner_next + 1))
  fi
}

unsafe_value() {
  [[ "$1" == *'$'* || "$1" == *'`'* || "$1" == *'<'* || "$1" == *'>'* ]]
}

# Tokenize the full input once without eval, expansion, or command execution.
# Shell operators and newlines become boundary tokens. A malformed quote blocks
# only if the token stream identifies an actual git commit invocation.
TOKENS=()
token=""
quote=""
escaped=""
token_started=""
# What kind of expansion the token being built carries: "" for none, "quoted"
# for one that cannot add words, "split" for one outside quotes that can. Both
# matter and they matter in different places -- "$x" is a single argument but
# can still BE the subcommand, while $x can also carry extra words after it. An
# escaped \$ and a '$x' in single quotes expand to nothing and stay empty.
# "split-words" is "split" for an unquoted $@ or $*, whose parameters each split
# in turn, where "$@" keeps them whole and "$*" joins them into one word: in a
# function body they differ once the call's words replace them, and everywhere
# else it is read as "split".
token_expansion=""
TOKEN_EXPANSION=()
TOKENIZATION_ERROR=""
BOUNDARY_PREFIX=$'\034'
FD_VARNAME='^[{][A-Za-z_][A-Za-z0-9_]*[}]$'
# A parenthesis opened straight after an unquoted `$` is a command substitution,
# not a subshell, and the parser needs to know which one closed: `$(echo git)
# commit` runs the substitution's output with `commit` as its first argument,
# where `(git status) commit` is not valid shell at all. So `$(` and its closing
# `)` get their own boundary spellings, `$)` and `$)+`, the second when a word
# follows with no space and so continues the substitution's word
# (`$(npm bin)/eslint`). A stack pairs these with ordinary parentheses and
# records the quote context to restore for quoted and backtick substitutions.
subst_stack=""
PARAMETER_LEVEL=()
PARAMETER_QUOTE=()
parameter_count=0
# ${...} may contain literal parentheses in its pattern/default word. Match
# its own braces at the same substitution and quote level; a quoted/escaped
# '}' or a brace inside a nested command must not close the outer expansion.
note_parameter_brace() {
  if [[ "$char" == '{' && -n "$prev_dollar" ]]; then
    PARAMETER_LEVEL[parameter_count]=$subst_stack
    PARAMETER_QUOTE[parameter_count]=$quote
    parameter_count=$((parameter_count + 1))
  elif [[ "$char" == '}' ]] && ((parameter_count > 0)) \
    && [[ "${PARAMETER_LEVEL[parameter_count - 1]}" == "$subst_stack" \
      && "${PARAMETER_QUOTE[parameter_count - 1]}" == "$quote" ]]; then
    parameter_count=$((parameter_count - 1))
  fi
  return 0
}
last_unquoted_dollar=""
# q restores double quotes after $(...), b/d close unquoted/quoted backticks;
# e/f track their nested escaped backticks.
backtick_depth=0
# The data-heredoc exception below is deliberately limited to a final quoted
# word of a literal data consumer; executable output is always still parsed.
data_subst_token=-1
DATA_SUBST_END='^[[:space:]]*\)"[[:space:]]*$'
# Whether any part of the token being built was quoted or escaped. The quotes
# themselves are dropped, so a lone `"{"` or `\}` would read as a reserved word;
# it is marked "literal" instead, and only an unmarked brace opens or closes a
# group or a function body.
token_quoted=""
# The tokenizer keeps < and > inside words. Whether any of them was unquoted is
# what makes a word hold a redirection: one whose every < and > was quoted is
# marked "literal", so that `g ">" x` passes > as an argument. An & straight
# after an unquoted < or > belongs to it (`2>&1`), not a background job.
token_redirect=""
last_unquoted_redirect=""
# Set at the index of each token that had any quoted or escaped part (an array,
# not a growing string, so recording one does not copy all the others).
# Quote removal loses which < or > was quoted, so only a token with none is
# trusted to be a redirection where git's subcommand is looked for.
TOKEN_QUOTED=()
# Set, the same way, at the index of each token that had a quoted or escaped
# part before its first unquoted < or >. That part is a word, never a file
# descriptor or {name}, where a quoted target after it (`5>'out'`) is not. A
# backslash-newline is removed before the word is read and quotes nothing, so
# `5\<newline>>out` is still descriptor 5: unlike token_quoted, this is set
# only where a quote opens or an escape keeps a character. Its value is q until
# the first unquoted < or > arrives, then that character's offset in the token
# plus one, since quote removal also hides where the prefix ends (`'5>x'>out`
# is the word 5>x).
token_prefix_quoted=""
TOKEN_PREFIX_QUOTED=()
# An unquoted # at the start of a word opens a comment that runs to the end of
# the line. Read as words, `git commit -m x # note` passed # and note as
# pathspecs, scanned a candidate git never commits, and let the commit through.
NEWLINE=$'\n'
# Case patterns use unmatched ')' at the same nesting level as their case.
# Keep that level until esac, so a pattern cannot restore an outer quote or
# pop a substitution. Keywords are recognized only in their shell positions;
# quoted words and arguments such as `echo case` do not open a case clause.
LEX_CASE_LEVEL=()
LEX_CASE_STATE=()
lex_case_count=0
note_case_word() {
  local index=$((lex_case_count - 1)) previous="" start=1 begin=${#TOKENS[@]} cursor timed="" compound_name="" depth=0
  if ((index >= 0)) && [[ "${LEX_CASE_LEVEL[index]}" == "$subst_stack" ]]; then
    case "${LEX_CASE_STATE[index]}" in
      word) LEX_CASE_STATE[index]=in; return 0 ;;
      in)
        [[ "$token" != in || -n "$token_quoted$token_expansion" ]] || LEX_CASE_STATE[index]=pattern
        return 0
        ;;
      pattern | pattern-word)
        if [[ "${LEX_CASE_STATE[index]}" == pattern && "$token" == 'esac' && -z "$token_quoted$token_expansion" ]]; then
          lex_case_count=$index
        else
          LEX_CASE_STATE[index]=pattern-word
        fi
        return 0
        ;;
    esac
  fi
  [[ -z "$token_quoted$token_expansion" ]] || return 0
  case "$token" in case | 'esac') ;; *) return 0 ;; esac
  # Walk just this command prefix when a keyword is possible. Looking only at
  # the last word would misread `echo then case` as a nested case clause.
  while ((begin > 0)); do
    previous=${TOKENS[begin - 1]}
    case "$previous" in
      "$BOUNDARY_PREFIX\$)"*) depth=$((depth + 1)) ;;
      "$BOUNDARY_PREFIX)") ((depth > 0)) || break; depth=$((depth + 1)) ;;
      "$BOUNDARY_PREFIX(" | "$BOUNDARY_PREFIX\$(") ((depth > 0)) || break; depth=$((depth - 1)) ;;
      "$BOUNDARY_PREFIX"*) ((depth > 0)) || break ;;
    esac
    begin=$((begin - 1))
  done
  for ((cursor = begin; cursor < ${#TOKENS[@]}; cursor++)); do
    # coproc has an optional name; function requires one before its body.
    # An anonymous coproc can start its compound body at this word. `time`
    # remains a possible name: `coproc time -p case ...` is a simple command.
    if [[ "$compound_name" == optional && -z "${TOKEN_QUOTED[cursor]-}${TOKEN_EXPANSION[cursor]-}" ]]; then
      case "${TOKENS[cursor]}" in '{' | if | while | until | for | select) compound_name="" ;; esac
    fi
    # Skip nested substitutions and glued suffixes in the name as one word,
    # but never consume additional arguments to a simple command.
    if [[ -n "$compound_name" ]]; then
      while [[ "${TOKENS[cursor + 1]-}" == "$BOUNDARY_PREFIX\$(" ]]; do
        cursor=$((cursor + 2))
        depth=1
        while ((cursor < ${#TOKENS[@]} && depth > 0)); do
          case "${TOKENS[cursor]}" in
            "$BOUNDARY_PREFIX(" | "$BOUNDARY_PREFIX\$(") depth=$((depth + 1)) ;;
            "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$)"*) depth=$((depth - 1)) ;;
          esac
          ((depth == 0)) || cursor=$((cursor + 1))
        done
        [[ "${TOKENS[cursor]-}" != "$BOUNDARY_PREFIX\$)+" ]] || cursor=$((cursor + 1))
      done
      compound_name=""
      if ((cursor == ${#TOKENS[@]} - 1)); then continue; fi
      # After a name, only a compound body can introduce another keyword;
      # ordinary command arguments must not turn `case` into shell syntax.
      [[ -z "${TOKEN_QUOTED[cursor + 1]-}${TOKEN_EXPANSION[cursor + 1]-}" ]] || { start=""; break; }
      case "${TOKENS[cursor + 1]}" in
        '{' | if | while | until | for | select) continue ;;
        *) start=""; break ;;
      esac
    fi
    [[ -z "${TOKEN_QUOTED[cursor]-}${TOKEN_EXPANSION[cursor]-}" ]] || { start=""; break; }
    case "${TOKENS[cursor]}" in
      if | then | elif | else | do | while | until | '!' | '{') ;;
      for | select)
        # Positional loops allow `for name do` without a separator. Explicit
        # `in` lists require one, so their values cannot introduce a keyword.
        if [[ ! "${TOKENS[cursor + 1]-}" =~ ^[a-zA-Z_][a-zA-Z_0-9]*$ \
          || "${TOKENS[cursor + 2]-}" != 'do' \
          || -n "${TOKEN_QUOTED[cursor + 1]-}${TOKEN_EXPANSION[cursor + 1]-}${TOKEN_QUOTED[cursor + 2]-}${TOKEN_EXPANSION[cursor + 2]-}" ]]; then
          start=""; break
        fi
        cursor=$((cursor + 2))
        ;;
      time) timed=start ;;
      -p) [[ "$timed" == start ]] || { start=""; break; }; timed=format ;;
      --)
        case "$timed" in
          start | format) timed=end ;;
          end) timed=ended ;;
          *) start=""; break ;;
        esac
        ;;
      coproc) compound_name=optional ;;
      function) compound_name=required ;;
      *) start=""; break ;;
    esac
  done
  [[ "$compound_name" != required ]] || start=""
  [[ -n "$start" ]] || return 0
  if [[ "$token" == case ]]; then
    LEX_CASE_LEVEL[lex_case_count]=$subst_stack
    LEX_CASE_STATE[lex_case_count]=word
    lex_case_count=$((lex_case_count + 1))
  elif ((index >= 0)) && [[ "${LEX_CASE_LEVEL[index]}" == "$subst_stack" ]]; then
    lex_case_count=$index
  fi
  return 0
}
flush_token() {
  if [[ -n "$token_started" ]]; then
    if ((lex_case_count > 0)) || [[ "$token" == case ]]; then note_case_word; fi
    if [[ -n "$token_quoted" ]] && [[ "$token" == "{" || "$token" == "}" ]]; then
      token_expansion="literal"
    fi
    if [[ -z "$token_redirect$token_expansion" && "$token" == *[\<\>]* ]]; then
      token_expansion="literal"
    fi
    if [[ -z "$token_quoted" && "$token_expansion" == split ]]; then
      # shellcheck disable=SC2016  # literal spellings of positional parameters
      case "$token" in
        '$'[@*] | '${'[@*]'}' | '${'[@*]':'[1-9]'}') token_expansion="split-words" ;;
      esac
    fi
    [[ -z "$token_quoted" ]] || TOKEN_QUOTED[${#TOKENS[@]}]=1
    [[ -z "$token_prefix_quoted" ]] || TOKEN_PREFIX_QUOTED[${#TOKENS[@]}]=$token_prefix_quoted
    TOKENS+=("$token")
    TOKEN_EXPANSION+=("$token_expansion")
    token=""
    token_started=""
    token_expansion=""
    token_quoted=""
    token_redirect=""
    token_prefix_quoted=""
  fi
}

open_substitution() {
  local kind=$1 index safe=""
  if [[ "$kind" == q && -z "$subst_stack" && "$token" == '$' && -n "$heredoc_skip_ok" ]]; then
    case "${TOKENS[0]-}:${TOKENS[1]-}:${TOKENS[2]-}" in
      echo:*) safe=1 ;;
      git:commit:*)
        case "${TOKENS[${#TOKENS[@]} - 1]-}" in -m | --message) safe=1 ;; esac
        ;;
      gh:pr:create | gh:pr:edit | gh:pr:comment | gh:issue:create | gh:issue:edit | gh:issue:comment)
        [[ "${TOKENS[${#TOKENS[@]} - 1]-}" != --body ]] || safe=1
        ;;
    esac
    for ((index = 0; index < ${#TOKENS[@]}; index++)); do
      if [[ -n "${TOKEN_EXPANSION[index]-}" || "${TOKENS[index]}" == "$BOUNDARY_PREFIX"* \
        || "${TOKENS[index]}" == *[\<\>]* ]]; then safe=""; break; fi
    done
  fi
  flush_token
  if [[ -n "$safe" ]]; then
    data_subst_token=${#TOKENS[@]}
  elif [[ "$kind" != s ]]; then
    heredoc_skip_ok=""
  fi
  subst_stack="$subst_stack$kind"
  TOKENS+=("$BOUNDARY_PREFIX\$(")
  TOKEN_EXPANSION+=("")
  quote=""
}

close_substitution() {
  local kind=$1
  flush_token
  subst_stack="${subst_stack%?}"
  if [[ "$kind" == q || "$kind" == d || "$kind" == f ]]; then
    TOKENS+=("$BOUNDARY_PREFIX\$)+")
    quote='"'
    token_started=1
    token_quoted=1
  else
    case "${COMMAND:command_pos+1:1}" in
      "" | " " | $'\t' | $'\n' | ";" | "|" | "&" | "(" | ")") TOKENS+=("$BOUNDARY_PREFIX\$)") ;;
      *) TOKENS+=("$BOUNDARY_PREFIX\$)+") ;;
    esac
  fi
  TOKEN_EXPANSION+=("")
}

# One escape layer is removed from a legacy backtick body before its inner
# shell reads it. Dispatch only when the lexer actually sees a backtick, so
# ordinary syntax does not pay for these checks on every byte (Bash 3.2).
read_backtick() {
  local pos=$((command_pos - 1)) slashes=0 period kind closing="" retained remove
  while ((pos >= 0)) && [[ "${COMMAND:pos:1}" == "\\" ]]; do
    slashes=$((slashes + 1))
    pos=$((pos - 1))
  done
  # Each surrounding backtick parser removes one escape layer. At depth n,
  # a closer has 2^(n-1)-1 slashes modulo 2^n; an inner opener needs one more
  # layer. Other runs leave a literal backtick in the current command.
  period=$((1 << backtick_depth))
  if ((backtick_depth > 0 && slashes % period == period / 2 - 1)) \
    && [[ "$subst_stack" == *[bdef] ]]; then
    closing=${subst_stack#"${subst_stack%?}"}
  else
    period=$((period * 2))
  fi
  # The byte lexer already retained one slash per raw pair. Remove only the
  # extra layers, keeping literal slash pairs before an opener or closer.
  retained=$((slashes / period))
  # A closer also ends the extracted body. Its final slash pairs are parsed
  # once more; an odd last slash at end of input remains a literal byte.
  if [[ -n "$closing" ]]; then retained=$(((retained + 1) / 2)); fi
  remove=$((slashes / 2 - retained))
  if ((remove > 0)); then token=${token:0:${#token}-remove}; fi
  if [[ -n "$closing" ]]; then
    close_substitution "$closing"
    backtick_depth=$((backtick_depth - 1))
  elif ((slashes % period == period / 2 - 1)); then
    token="$token"'$'
    token_started=1
    if [[ "$quote" == '"' ]]; then
      [[ "$token_expansion" == split* ]] || token_expansion=quoted
      if ((backtick_depth)); then kind=f; else kind=d; fi
    else
      token_expansion="split"
      if ((backtick_depth)); then kind=e; else kind=b; fi
    fi
    open_substitution "$kind"
    backtick_depth=$((backtick_depth + 1))
  else
    token="$token"'`'
    token_started=1
    token_quoted=1
  fi
}

# A heredoc body is data, not commands, but only where nothing can run it.
# Parsing `cat > r.sh <<'X'` / `$GIT commit` / `X` as commands refused a file
# that is only being written. Skipping every body would be the opposite error:
# `bash <<X`, `cat <<X | sh`, `eval $(cat <<X` and `cat <<X > >(sh)` run their
# body, and reading it as commands is what catches a commit there today. So a
# body is skipped only when every heredoc opened on the line is fed to a literal
# `cat` or `tee` at the top level, the line has no pipe, parenthesis or fd
# duplication, each delimiter is quoted and parses completely, and each
# terminator line is found. Any doubt reads the bodies as before, where the cost
# is a refusal. An unquoted delimiter leaves the body's $(...) and backticks to
# run. Top level is checked on the tokens before the heredoc, against a short
# allowlist rather than a list of dangers: every command there has to be one of
# a few programs that cannot change how the shell finds `cat` (after any
# NAME=value whose name does not end in PATH), and no token may hold a
# parenthesis or substitution boundary, a backtick, `${` or a newline, or name
# PATH. Reviews found a new way in each round while this was a denylist:
# `{ cat <<'X' … } | bash`, `` eval ` ``, `hash -p /bin/bash cat`, `cat ${v:-
# <<'X'}`, `read -r PATH`, zsh's `autoload cat` from FPATH. Checking tokens
# rather than the raw text also keeps prose in a body from counting.
heredoc_skip_ok=1
HEREDOC_DELIMS=()
HEREDOC_TABS=()
heredoc_doubt=""
heredoc_start=""
# Both searches below resume where the last heredoc left them, so a command of
# many heredocs costs one pass, not one pass per heredoc: rescanning from the
# start took 500 small `cat` heredocs past the hook's 10 s timeout, where it
# fails open. Tokens are only ever appended, and the lines are split once.
prefix_index=0
prefix_at_start=1
HEREDOC_LINES=()
HEREDOC_LINE_STARTS=()
line_cursor=0
# Called at an unquoted `<<` that is not `<<<`. Reads the delimiter bash would
# read -- the whole word up to a blank or metacharacter, quotes removed -- and
# the simple command the heredoc belongs to.
note_heredoc() {
  local pos=$((command_pos + 2)) c delim="" q="" tabs="" first_index quoted="" word
  if [[ -z "$heredoc_skip_ok" ]]; then
    heredoc_doubt=1
    return
  fi
  if [[ "${COMMAND:pos:1}" == "-" ]]; then
    tabs=1
    pos=$((pos + 1))
  fi
  while [[ "${COMMAND:pos:1}" == " " || "${COMMAND:pos:1}" == $'\t' ]]; do pos=$((pos + 1)); done
  while ((pos < command_len)); do
    c=${COMMAND:pos:1}
    if [[ -n "$q" ]]; then
      [[ "$c" != $'\n' ]] || break
      # Inside double quotes bash still removes some backslashes; rather than
      # model which, such a delimiter is not trusted.
      if [[ "$q" == '"' ]] && [[ "$c" == "\\" || "$c" == '$' || "$c" == '`' ]]; then
        heredoc_doubt=1
        return
      fi
      if [[ "$c" == "$q" ]]; then q=""; else delim="$delim$c"; fi
    else
      case "$c" in
        "'" | '"')
          q=$c
          quoted=1
          ;;
        "\\")
          quoted=1
          pos=$((pos + 1))
          c=${COMMAND:pos:1}
          if [[ -z "$c" || "$c" == $'\n' ]]; then
            heredoc_doubt=1
            return
          fi
          delim="$delim$c"
          ;;
        '$' | '`')
          heredoc_doubt=1
          return
          ;;
        " " | $'\t' | $'\n' | ";" | "&" | "|" | "(" | ")" | "<" | ">") break ;;
        *) delim="$delim$c" ;;
      esac
    fi
    pos=$((pos + 1))
  done
  if [[ -n "$q" || -z "$delim" || -z "$quoted" ]] \
    || { [[ -n "$subst_stack" ]] && ! [[ "$subst_stack" == q && "$data_subst_token" -ge 0 ]]; }; then
    heredoc_doubt=1
    return
  fi
  if [[ "$subst_stack" == q ]] && ((prefix_index <= data_subst_token)); then
    prefix_index=$((data_subst_token + 1))
    prefix_at_start=1
  fi
  # Only a quoted string holds a newline, and one that spans lines is where a
  # drifted quote state would show. A doubt found here is about the prefix,
  # which only grows, so it turns skipping off for the rest of the command.
  for ((; prefix_index < ${#TOKENS[@]}; prefix_index++)); do
    word=${TOKENS[prefix_index]}
    # shellcheck disable=SC2016  # a literal ${ to match, not an expansion
    case "$word" in
      *"$NEWLINE"* | *'`'* | *'${'* | "$BOUNDARY_PREFIX("* | "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$"* \
        | PATH | path | PATH=* | path=* | PATH+=* | path+=*)
        heredoc_skip_ok=""
        heredoc_doubt=1
        return
        ;;
      "$BOUNDARY_PREFIX"*)
        prefix_at_start=1
        continue
        ;;
    esac
    [[ -n "$prefix_at_start" ]] || continue
    if [[ -z "${TOKEN_EXPANSION[prefix_index]-}" && "$word" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
      # A variable the shell looks commands up through (PATH, FPATH, zsh's
      # path and fpath) can make `cat` something else.
      case "${word%%=*}" in
        *[Pp][Aa][Tt][Hh])
          heredoc_skip_ok=""
          heredoc_doubt=1
          return
          ;;
      esac
      continue
    fi
    if [[ -n "${TOKEN_EXPANSION[prefix_index]-}" ]]; then
      heredoc_skip_ok=""
      heredoc_doubt=1
      return
    fi
    # Only programs that cannot change how this shell finds `cat` may run before
    # the heredoc: external ones, and builtins that change no state. A list of
    # the shell features that can (alias, hash, rehash, autoload with FPATH,
    # enable, read or printf -v into PATH, …) kept growing under review, so
    # anything not named here, including `!`, a redirection or `[[`, keeps the
    # body read.
    case "$word" in
      cat | tee | mkdir | touch | rm | ls | git | echo | pwd | true) ;;
      *)
        heredoc_skip_ok=""
        heredoc_doubt=1
        return
        ;;
    esac
    prefix_at_start=""
  done
  # The command's first word is the first token after the last boundary; one
  # still being built (`cat<<X`) has not been flushed, and is not trusted.
  first_index=${#TOKENS[@]}
  while ((first_index > 0)) && [[ "${TOKENS[first_index - 1]}" != "$BOUNDARY_PREFIX"* ]]; do
    first_index=$((first_index - 1))
  done
  if ((first_index == ${#TOKENS[@]})) || [[ -n "${TOKEN_EXPANSION[first_index]}" ]] \
    || [[ "${TOKENS[first_index]}" != cat && "${TOKENS[first_index]}" != tee ]]; then
    heredoc_doubt=1
    return
  fi
  [[ -n "$heredoc_start" ]] || heredoc_start=$first_index
  HEREDOC_DELIMS+=("$delim")
  HEREDOC_TABS+=("$tabs")
}
# Called at the unquoted newline that ends a line which opened heredocs. On a
# skip, command_pos moves to the newline that ends the last terminator line, so
# the loop's own increment starts the next command after it.
skip_heredoc_bodies() {
  local index=0 offset=0 line raw count=${#HEREDOC_DELIMS[@]} token skipped="" total line_index suffix
  if [[ -n "$heredoc_skip_ok" && -z "$heredoc_doubt" ]]; then
    for ((index = heredoc_start; index < ${#TOKENS[@]}; index++)); do
      token=${TOKENS[index]}
      # A ${ left open on the heredoc's line can span lines, so the newline the
      # body seems to start after may be inside it (`cat <<'X' ${v:-`).
      # shellcheck disable=SC2016  # a literal ${ to match, not an expansion
      case "$token" in
        "$BOUNDARY_PREFIX|" | "$BOUNDARY_PREFIX("* | "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$"*) heredoc_doubt=1 ;;
        *'>&'* | *'<&'* | *'`'* | *'${'* | *"$NEWLINE"*) heredoc_doubt=1 ;;
      esac
    done
    index=0
    if [[ -z "$heredoc_doubt" ]]; then
      # Split the command into lines once, with each line's start in the same
      # units as command_pos, then walk forward from the line after this one.
      if ((${#HEREDOC_LINE_STARTS[@]} == 0)); then
        while IFS= read -r raw; do
          HEREDOC_LINES+=("$raw")
          HEREDOC_LINE_STARTS+=("$offset")
          offset=$((offset + ${#raw} + 1))
        done <<<"$COMMAND"
      fi
      total=${#HEREDOC_LINE_STARTS[@]}
      while ((line_cursor < total)) && ((HEREDOC_LINE_STARTS[line_cursor] <= command_pos)); do
        line_cursor=$((line_cursor + 1))
      done
      for ((line_index = line_cursor; line_index < total; line_index++)); do
        line=${HEREDOC_LINES[line_index]}
        [[ -z "${HEREDOC_TABS[index]}" ]] || line=${line#"${line%%[!$'\t']*}"}
        if [[ "$line" == "${HEREDOC_DELIMS[index]}" ]]; then
          index=$((index + 1))
          if ((index == count)); then
            if [[ -n "$subst_stack" ]]; then
              suffix=${COMMAND:HEREDOC_LINE_STARTS[line_index]+${#HEREDOC_LINES[line_index]}}
              [[ "$suffix" =~ $DATA_SUBST_END ]] || break
            fi
            skipped=1
            command_pos=$((HEREDOC_LINE_STARTS[line_index] + ${#HEREDOC_LINES[line_index]}))
            line_cursor=$((line_index + 1))
            break
          fi
        fi
      done
    fi
  fi
  # A body read as commands may itself open a heredoc (`bash <<'X' | bash` over
  # `cat <<'Y'`), and that one runs in the outer body's context, not at the top
  # level. Where the outer body ends is not tracked, so once any body is read,
  # none after it is skipped.
  [[ -n "$skipped" ]] || heredoc_skip_ok=""
  HEREDOC_DELIMS=()
  HEREDOC_TABS=()
  heredoc_doubt=""
  heredoc_start=""
}
# The loop below reads one character at a time with ${COMMAND:pos:1}, and under
# a multibyte locale, the macOS default, each read walks the string from its
# start: a 59 KB command took 45 s under en_US.UTF-8 against 10 s under C, well
# past the hook's 10 s timeout, where it fails open. Every delimiter the loop
# looks for is ASCII and no byte of a multibyte UTF-8 character equals one, so
# reading bytes finds the same tokens. The locale is restored after the loop.
lc_all_was_set=${LC_ALL+set}
saved_lc_all=${LC_ALL-}
LC_ALL=C
command_len=${#COMMAND}
command_pos=0
# Keep substring reads and pattern matching bounded. Reading one byte from the
# full command, and adding it to a long token, copied growing strings on every
# iteration: even under C a 60 KB quoted word passed the hook's 10 s timeout.
# Ordinary bytes cannot change the tokenizer state, so append their whole run
# from a small window. Syntax still goes through the same single-byte branches
# below. Exclude `(` in double quotes too: after `$` it opens a substitution.
word_special=$' \t\n\'"\\$`<>;|&()#{}'
double_special=$'"\\$`({}'
# shellcheck disable=SC2016  # a literal $ to match, not an expansion
DOLLAR_NAME_RUN='^([$][A-Za-z_][A-Za-z0-9_]*)+'
chunk_start=0
chunk_end=0
while ((command_pos < command_len)); do
  # Comments and safe heredocs can advance command_pos beyond the window.
  if ((command_pos >= chunk_end)); then
    chunk_start=$command_pos
    chunk=${COMMAND:command_pos:1024}
    chunk_end=$((command_pos + ${#chunk}))
  fi
  chunk_pos=$((command_pos - chunk_start))
  chunk_remaining=${chunk:chunk_pos}
  char=${chunk_remaining:0:1}
  prev_dollar=$last_unquoted_dollar
  last_unquoted_dollar=""
  prev_redirect=$last_unquoted_redirect
  last_unquoted_redirect=""
  if [[ -z "$escaped" ]]; then
    case "$quote" in
      "'") ordinary=${chunk_remaining%%"'"*} ;;
      '"') ordinary=${chunk_remaining%%["$double_special"]*} ;;
      *) ordinary=${chunk_remaining%%["$word_special"]*} ;;
    esac
    if [[ -n "$ordinary" ]]; then
      token="$token$ordinary"
      token_started=1
      command_pos=$((command_pos + ${#ordinary}))
      continue
    fi
    # A run of simple references ($a$b$c) changes nothing the single-byte path
    # would not: each `$` marks the token as an expansion and the name after it
    # is ordinary. Byte by byte, a 64 KB word made of `$a` took 8 s, near the
    # hook's 10 s timeout (#72), so append the whole run in one step. Every
    # other `$` form (${, $(, $', $", $1, $@, $$, a lone $) takes the path below.
    if [[ "$char" == '$' && "$quote" != "'" && "$chunk_remaining" =~ $DOLLAR_NAME_RUN ]]; then
      dollar_run=${BASH_REMATCH[0]}
      token="$token$dollar_run"
      token_started=1
      if [[ -z "$quote" ]]; then
        token_expansion="split"
      elif [[ -z "$token_expansion" ]]; then
        token_expansion="quoted"
      fi
      # The run ends on a name byte, so last_unquoted_dollar stays empty, as
      # the reset above left it.
      command_pos=$((command_pos + ${#dollar_run}))
      continue
    fi
  fi
  if [[ -n "$escaped" ]]; then
    if [[ "$char" == '`' && "$subst_stack" == *[bd]* ]]; then
      read_backtick
    elif [[ "$char" != $'\n' ]]; then
      token="$token$char"
      token_started=1
      [[ -n "$token_redirect" ]] || token_prefix_quoted=q
    fi
    escaped=""
  elif [[ "$quote" == "'" ]]; then
    if [[ "$char" == "'" ]]; then quote=""; else token="$token$char"; fi
  elif [[ "$quote" == '"' ]]; then
    if [[ "$char" == '"' ]]; then
      quote=""
    elif [[ "$char" == "\\" ]]; then
      escaped=1
    elif [[ "$char" == '`' ]]; then
      read_backtick
    elif [[ "$char" == '(' && -n "$prev_dollar" ]]; then
      open_substitution q
    elif [[ "$char" == '{' || "$char" == '}' ]]; then
      if ((parameter_count > 0)) || [[ -n "$prev_dollar" ]]; then note_parameter_brace; fi
      token="$token$char"
    else
      token="$token$char"
      if [[ "$char" == '$' || "$char" == '`' ]] && [[ -z "$token_expansion" ]]; then
        token_expansion="quoted"
      fi
      [[ "$char" != '$' ]] || last_unquoted_dollar=1
    fi
  else
    case "$char" in
      "'" | '"')
        quote="$char"
        token_started=1
        token_quoted=1
        [[ -n "$token_redirect" ]] || token_prefix_quoted=q
        # $'…' honours \' where plain single quotes do not, so the quote state
        # can drift from bash's after it. No case was found where that drift
        # hides a body the shell runs; this is hardening, not a known leak.
        [[ "$char" != "'" || -z "$prev_dollar" ]] || heredoc_skip_ok=""
        ;;
      "#")
        if [[ -n "$token_started" ]]; then
          token="$token$char"
        else
          # Jump to the end of the line in one step, leaving the newline to
          # separate the command; a test per character cost a fifth of the
          # time on a large heredoc.
          comment=${COMMAND:command_pos}
          comment=${comment%%"$NEWLINE"*}
          command_pos=$((command_pos + ${#comment} - 1))
        fi
        ;;
      "\\") escaped=1; token_quoted=1 ;;
      " " | $'\t')
        flush_token
        ;;
      $'\n')
        flush_token
        # After &&, || or |, the command continues on the next line, and the
        # operator is what joins what follows it: `false &&` then a newline
        # still makes the next line conditional.
        last_token=""
        before_last=""
        ((${#TOKENS[@]} < 1)) || last_token=${TOKENS[${#TOKENS[@]} - 1]}
        ((${#TOKENS[@]} < 2)) || before_last=${TOKENS[${#TOKENS[@]} - 2]}
        if [[ "$last_token" != "$BOUNDARY_PREFIX|" ]] \
          && [[ "$last_token" != "$BOUNDARY_PREFIX&" || "$before_last" != "$BOUNDARY_PREFIX&" ]]; then
          TOKENS+=("$BOUNDARY_PREFIX;")
          TOKEN_EXPANSION+=("")
        fi
        [[ -z "${HEREDOC_DELIMS[*]-}$heredoc_doubt" ]] || skip_heredoc_bodies
        ;;
      ";" | "|" | "&")
        # `>|` is the clobber redirection, not a pipe, as `>&` is not a job, and
        # `&>` and `&>>` redirect both streams, and end the word before them
        # (`commit&>x` is `commit` then `&>x`). `&&>x` then reads as `&` and
        # `&>x`, which starts the next command with a redirection all the same.
        if [[ "$char" == "&" && -n "$prev_redirect" ]] \
          || [[ "$char" == "|" && -n "$prev_redirect" && "${COMMAND:command_pos-1:1}" == ">" ]]; then
          token="$token$char"
        elif [[ "$char" == "&" && "${COMMAND:command_pos+1:1}" == ">" ]]; then
          flush_token
          token="$char"
          token_started=1
        else
          flush_token
          if ((lex_case_count > 0)) && [[ "${LEX_CASE_LEVEL[lex_case_count - 1]}" == "$subst_stack" ]] \
            && [[ "$char" == ';' && "${COMMAND:command_pos+1:1}" == [\;\&] ]]; then
            LEX_CASE_STATE[lex_case_count - 1]=pattern
          fi
          TOKENS+=("$BOUNDARY_PREFIX$char")
          TOKEN_EXPANSION+=("")
        fi
        ;;
      "(")
        if ((parameter_count > 0)) && [[ "${PARAMETER_LEVEL[parameter_count - 1]}" == "$subst_stack" \
          && -z "$prev_dollar$prev_redirect" ]]; then
          token="$token$char"
          token_started=1
          command_pos=$((command_pos + 1))
          continue
        fi
        flush_token
        if [[ -n "$prev_dollar" ]]; then
          subst_stack="${subst_stack}s"
          TOKENS+=("$BOUNDARY_PREFIX\$(")
        else
          subst_stack="${subst_stack}p"
          TOKENS+=("$BOUNDARY_PREFIX(")
        fi
        TOKEN_EXPANSION+=("")
        ;;
      ")")
        if ((parameter_count > 0)) && [[ "${PARAMETER_LEVEL[parameter_count - 1]}" == "$subst_stack" ]]; then
          token="$token$char"
          token_started=1
          command_pos=$((command_pos + 1))
          continue
        fi
        flush_token
        closing="${subst_stack#"${subst_stack%?}"}"
        if ((lex_case_count > 0)) && [[ "${LEX_CASE_LEVEL[lex_case_count - 1]}" == "$subst_stack" ]]; then
          # There is no matching '(' at this case's level. This is a pattern
          # delimiter, not a substitution closer; use a non-pairing boundary.
          LEX_CASE_STATE[lex_case_count - 1]=body
          TOKENS+=("$BOUNDARY_PREFIX;")
          TOKEN_EXPANSION+=("")
        elif [[ "$closing" == s || "$closing" == q ]]; then
          close_substitution "$closing"
        else
          subst_stack="${subst_stack%?}"
          if ((lex_case_count > 0)) && [[ "${LEX_CASE_LEVEL[lex_case_count - 1]}" == "$subst_stack" ]] \
            && [[ "${LEX_CASE_STATE[lex_case_count - 1]}" == pattern* ]]; then
            LEX_CASE_STATE[lex_case_count - 1]=body
          fi
          TOKENS+=("$BOUNDARY_PREFIX)")
          TOKEN_EXPANSION+=("")
        fi
        ;;
      '`') read_backtick ;;
      '{' | '}')
        if ((parameter_count > 0)) || [[ -n "$prev_dollar" ]]; then note_parameter_brace; fi
        token="$token$char"
        token_started=1
        ;;
      *)
        token="$token$char"
        token_started=1
        # Unquoted wins over a quoted expansion seen earlier in the token:
        # "$base"$d splits, however the first half was written.
        [[ "$char" == '$' || "$char" == '`' ]] && token_expansion="split"
        [[ "$char" != '$' ]] || last_unquoted_dollar=1
        # The first `<` of exactly two opens a heredoc; `<<<` is a here-string.
        # Only at the start of a word, or after a descriptor number: mid-word,
        # as in ${v:-<<X}, it is not an operator, and a body left unnoted is
        # read as commands.
        if [[ "$char" == '<' && -z "$prev_redirect" && "${COMMAND:command_pos+1:1}" == '<' ]] \
          && [[ "${COMMAND:command_pos+2:1}" != '<' ]]; then
          if [[ "${token%?}" != *[!0-9]* ]]; then
            note_heredoc
          else
            # `cat<<B` is a heredoc to bash too, and one that is not noted
            # leaves where its body ends unknown for everything after it.
            heredoc_skip_ok=""
          fi
        fi
        if [[ "$char" == '<' || "$char" == '>' ]]; then
          # The token already holds this character, so its length is the
          # character's offset plus one.
          [[ -n "$token_redirect" || -z "$token_prefix_quoted" ]] || token_prefix_quoted=${#token}
          token_redirect=1
          last_unquoted_redirect=1
        fi
        ;;
    esac
  fi
  ((command_pos += 1))
done
if [[ -n "$lc_all_was_set" ]]; then LC_ALL=$saved_lc_all; else unset LC_ALL; fi
[[ -z "$quote" && -z "$escaped" ]] || TOKENIZATION_ERROR=1
flush_token

# "quoted" was shorthand for "one word", and for two forms that is wrong: "$@"
# and "${name[@]}" emit one word per element even inside quotes, so
# `args=(/repo commit -m x --); git -C "${args[@]}" log` really runs a commit.
# "$*" and "${name[*]}" do join to a single word and stay as they are. Upgrading
# here rather than mid-tokenizer keeps it one pass over finished tokens, where
# the whole form is visible instead of one character at a time.
#
# The array form has to be matched as ${...[@]...}, and inside ONE expansion. A
# bare [@] also appears in ordinary paths, so "$root/project[@]" was refused;
# requiring [@] immediately before the closing brace then missed every modified
# form, since "${args[@]:0}", "${args[@]%x}" and "${args[@]/a/b}" still emit one
# word per element; and a glob anchored on ${ and } separately took its opening
# brace from one expansion and its closing brace from a later one, refusing
# "$root/${x}dir[@]${suffix}". The regex says what all three attempts meant: a
# [@] reached from a ${ without passing a } on the way.
ARRAY_AT_RE='\$\{[^}]*\[@\]'
for ((token_index = 0; token_index < ${#TOKENS[@]}; token_index++)); do
  [[ "${TOKEN_EXPANSION[token_index]-}" == "quoted" ]] || continue
  # shellcheck disable=SC2016  # the single quotes are the point: these are
  # literal spellings to match in the token, not expansions to perform.
  case "${TOKENS[token_index]}" in
    *'$@'* | *'${@'*) TOKEN_EXPANSION[token_index]="split" ;;
    *) [[ "${TOKENS[token_index]}" =~ $ARRAY_AT_RE ]] && TOKEN_EXPANSION[token_index]="split" ;;
  esac
done

# Pair each `{` with the `}` that closes it, in one pass over the tokens, into
# BRACE_MATCH (opening index -> closing index). A function body is skipped up to
# its pair, so an error here decides what goes unread, and the two directions are
# not equally safe. Closing too early leaves the rest of a body to be read as
# though it ran: a refusal at worst. Closing too late skips whatever real
# commands follow the body, and a heredoc's prose (`if (!ready) { return }`,
# `module.exports = {`) is parsed as commands here, so its braces pair up with
# anything. So every unquoted `}` closes, and `{` opens only where a command
# could start: after a separator, a keyword, another `{`, or `function NAME`.
match_braces() {
  local index prev stack=""
  BRACE_MATCH=()
  for ((index = 0; index < token_count; index++)); do
    [[ -z "${TOKEN_EXPANSION[index]-}" ]] || continue
    case "${TOKENS[index]}" in
      "{")
        prev=""
        ((index == 0)) || prev=${TOKENS[index - 1]}
        case "$prev" in
          "" | "$BOUNDARY_PREFIX"* | "{" | if | then | elif | else | do | while | until | "!" | time) stack="$stack $index" ;;
          *) if ((index >= 2)) && [[ "${TOKENS[index - 2]}" == "function" ]]; then stack="$stack $index"; fi ;;
        esac
        ;;
      "}")
        # Glued to a closing substitution, as in `${ROOT:-$(pwd)}`, the brace
        # ends a parameter expansion, which is part of a word, not a body.
        if ((index > 0)) && [[ "${TOKENS[index - 1]}" == "$BOUNDARY_PREFIX\$)+" ]]; then
          continue
        fi
        if [[ -n "$stack" ]]; then
          BRACE_MATCH[${stack##* }]=$index
          stack=${stack% *}
        fi
        ;;
    esac
  done
  braces_stale=""
}

# A word the call passes in is an expanded parameter inside the body, and an
# expansion is never a reserved word: in `g }`, the } closes nothing in g. Nor
# is it ever a redirection, whatever < or > it holds.
inline_word() {
  local word_expansion=$2
  [[ "$1" != "{" && "$1" != "}" ]] || word_expansion="literal"
  [[ -n "$word_expansion" || "$1" != *[\<\>]* ]] || word_expansion="literal"
  INLINE_TOKENS+=("$1")
  INLINE_EXPANSION+=("$word_expansion")
}

# The call's words from position $1 up to $2 (from 0, in CALL_WORDS), as an
# unquoted parameter expansion ($1, $@) standing for them in the body, spelled
# $3 there, makes them: each word split as the default IFS splits it, so `step
# "git commit -m x"` with a body of `$1` runs a commit. A word that is itself an
# expansion has a value unknown here, which can split however it is quoted in
# the call.
#
# bash never takes IFS from the environment, but the command can set it, and
# then how a value splits is unknown: `f() { IFS=:; git $1; }; f commit:-m:x`
# commits. So in a command that names IFS at all, the expansion is left
# unresolved for the parse to refuse where git reads its subcommand, and a
# literal word holding commit is refused outright: some IFS makes that a word of
# its own wherever the expansion stands. The name is looked for in the words as
# the shell reads them, where `I\F\S` and `"I"FS` are IFS too.
IFS_NAMED=""
[[ "${TOKENS[*]-}" != *IFS* ]] || IFS_NAMED=1
inline_unquoted() {
  local arg_index split_word
  local split_words=()
  if [[ -n "$IFS_NAMED" ]]; then
    for ((arg_index = $1; arg_index < $2; arg_index++)); do
      case "${CALL_KINDS[arg_index]}" in
        "" | literal) [[ "${CALL_WORDS[arg_index]}" != *commit* ]] || block_unquoted_expansion ;;
      esac
    done
    INLINE_TOKENS+=("$3")
    INLINE_EXPANSION+=(split)
    return 0
  fi
  for ((arg_index = $1; arg_index < $2; arg_index++)); do
    case "${CALL_KINDS[arg_index]}" in
      "" | literal)
        split_words=()
        IFS=$' \t\n' read -r -d '' -a split_words <<<"${CALL_WORDS[arg_index]}" || true
        for split_word in ${split_words[@]+"${split_words[@]}"}; do
          inline_word "$split_word" ""
        done
        ;;
      *) inline_word "${CALL_WORDS[arg_index]}" split ;;
    esac
  done
}

# The output continues its parent word. Git's option/candidate scans skip that
# output, but the main loop still reads every command inside the substitution.
# A split expansion in the glued suffix can add options and is never skipped.
advance_substitution() {
  local depth=1 end=$(($1 + 1)) closing=""
  while ((end < token_count)); do
    case "${TOKENS[end]}" in
      "$BOUNDARY_PREFIX(" | "$BOUNDARY_PREFIX\$(") depth=$((depth + 1)) ;;
      "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$)" | "$BOUNDARY_PREFIX\$)+")
        depth=$((depth - 1))
        if ((depth == 0)); then closing=${TOKENS[end]}; break; fi
        ;;
    esac
    end=$((end + 1))
  done
  ((depth == 0)) || block_unparsed
  subst_next=$((end + 1))
  if [[ "$closing" == "$BOUNDARY_PREFIX\$)+" ]]; then
    [[ "${TOKEN_EXPANSION[subst_next]-}" != split* ]] || block_unparsed
    subst_next=$((subst_next + 1))
  fi
}

REPO_ARGS=()
commit_index=-1
commit_count=0
token_count=${#TOKENS[@]}
orig_end=$token_count
token_index=0
at_command_start=1
command_prefix=""
env_prefix=""
exec_prefix=""
runner_risk=""
runner_appends=""
# An env option value that runs into a command substitution (`env -C "$(pwd)"
# git commit`) is still that value: the substitution is read as a command of
# its own, and on closing it restores env and its option state. Its marker on
# paren_stack: e for env alone, E with runner_risk, A with runner_appends too.
env_value_subst=""
env_value_continues=""
env_restore=""
note_env_value_subst() {
  env_value_subst=e
  [[ -z "$runner_risk" ]] || env_value_subst=E
  [[ -z "$runner_appends" ]] || env_value_subst=A
  return 0
}
# Bash 3.2 copies the rest of the string for each match of ${x//p/r}, and under
# a multibyte locale it walks the string from its start as well: a 3.2 KB env
# -S word holding 1,600 quotes took 1.9 s per replacement under en_US.UTF-8, and
# a 16 KB one ran past 60 s, well over the hook's 10 s timeout, where it fails
# open. The words an env -S string is read from are rewritten by splitting on
# IFS instead, with globbing off, which takes time linear in their length.
# Replace each character of $2 in $1 with $3, which is empty or one character,
# into `replaced`.
replace_chars() {
  local LC_ALL=C IFS
  replaced=$1
  case "$replaced" in
    *["$2"]*) ;;
    *) return 0 ;;
  esac
  split_word "$1" "$2"
  IFS=$3
  replaced="${WORD_PARTS[*]-}"
}
# Read each \_ and \c in $1 as a space, as env -S does, into `replaced`. Every
# other backslash is kept.
replace_env_escapes() {
  local LC_ALL=C IFS part first=1
  local out=()
  replaced=$1
  case "$replaced" in
    *\\[_c]*) ;;
    *) return 0 ;;
  esac
  split_word "$1" "\\"
  for part in ${WORD_PARTS[@]+"${WORD_PARTS[@]}"}; do
    if [[ -n "$first" ]]; then
      first=""
      out+=("$part")
      continue
    fi
    case "$part" in
      [_c]*) out+=(" ${part#?}") ;;
      *) out+=("\\$part") ;;
    esac
  done
  IFS=""
  replaced="${out[*]-}"
}
# Split an env -S string into ENV_WORDS as env does. An unquoted # that starts a
# word begins a comment to the end of the string, so the string is cut there,
# but only when nothing before that # is quoted, escaped or expanded (an
# expansion can supply a \ that hides the #): otherwise every word is kept.
# Quote characters are dropped, and \_ and \c (which ends the string) are read
# as spaces, which can only add words.
split_env_string() {
  local env_string=$1 env_head
  env_head=" $env_string"
  env_head=${env_head%%[$' \t\n']\#*}
  if [[ "$env_head" != " $env_string" && "$env_head" != *[\'\"\\\$\`]* ]]; then
    env_string=$env_head
  fi
  replace_env_escapes "$env_string"
  replace_chars "$replaced" "'\"" ""
  env_string=$replaced
  ENV_WORDS=()
  IFS=$' \t\n' read -r -d '' -a ENV_WORDS <<<"$env_string" || true
}
# Where env may read an -S string from a word this parse does not place (after
# a redirection in the value slot, or after an -S string that starts with an
# option, which GNU env re-parses so it can supply another -S, or with an
# expansion, which can supply that option), every later
# word of the same command is read as an -S string, and a git word in one is
# refused. The search crosses parentheses and stops at the next ;, | or &
# outside them. Each word is read as split_env_string reads it (the comment cut,
# then \_ and \c as word breaks and quotes dropped), but by parameter expansion
# alone: its here-string writes a temporary file on bash 3.2, once per word.
refuse_env_strings_ahead() {
  local ahead depth=0 probe head expanded=""
  for ((ahead = $1; ahead < token_count; ahead++)); do
    case "${TOKENS[ahead]}" in
      "$BOUNDARY_PREFIX(" | "$BOUNDARY_PREFIX\$(")
        depth=$((depth + 1))
        continue
        ;;
      "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$)" | "$BOUNDARY_PREFIX\$)+")
        ((depth == 0)) || depth=$((depth - 1))
        continue
        ;;
      "$BOUNDARY_PREFIX;" | "$BOUNDARY_PREFIX|" | "$BOUNDARY_PREFIX&")
        ((depth > 0)) || break
        continue
        ;;
      "$BOUNDARY_PREFIX"*) continue ;;
    esac
    probe=${TOKENS[ahead]}
    # A later -S can carry its string glued to it (`--split-string=git ...`,
    # `-Sgit ...`, `-iSgit ...`), and env splits each glued layer again
    # (`-S-Sgit`, `-S--split-string=git`), also inside the current string
    # (`-S '-i -Sgit'`), so where any word of it starts with - a word also
    # starts after every = and every S. That can only refuse more.
    replace_env_escapes "$probe"
    replace_chars "$replaced" "'\"" ""
    head=" $replaced"
    if [[ "$head" == *[$' \t\n']-* ]]; then
      replace_chars "$probe" "=S" " "
      probe=$replaced
    fi
    head=" $probe"
    head=${head%%[$' \t\n']\#*}
    if [[ "$head" != " $probe" && "$head" != *[\'\"\\\$\`]* ]]; then
      probe=$head
    fi
    replace_env_escapes "$probe"
    replace_chars "$replaced" "'\"" ""
    probe=" $replaced "
    case "$probe" in
      *[$' \t\n']git[$' \t\n']* | */git[$' \t\n']*) block_unparsed ;;
    esac
    # A word that holds a $ (env's own ${NAME}, or the shell's) can be the
    # program, or supply another -S, and is not read: a commit word after it in
    # the same string, or a later word that is commit, is refused, also with a
    # redirection glued on (`commit>/dev/null`) that the shell removes. The
    # value can end in whitespace (`X='-Sgit ' env -S '${X}commit'`), and quote
    # removal hides where a shell expansion ended (`"$X"commit`), so after the $
    # a word that only ends in commit counts too.
    if [[ "$probe" == *\$* ]]; then
      [[ "${probe#*\$}" != *commit[$' \t\n']* ]] || block_indirect_commit
      # A name marked git, read from the word itself (the probe has lost
      # every S), as a git word is above (#71). A commit mark is not: a word
      # this deep is an argument unless a layer before it supplies -S, and
      # the program then comes from a word that is read in turn.
      refuse_assigned_names "${TOKENS[ahead]}" git
      expanded=1
    elif [[ -n "$expanded" ]]; then
      case "${TOKENS[ahead]}" in
        commit) block_indirect_commit ;;
        commit[\<\>]*) [[ "${TOKEN_EXPANSION[ahead]-}" == literal ]] || block_indirect_commit ;;
      esac
    fi
  done
}
# Variables the command assigns where it can be read (#71). Values are not
# evaluated, and where an assignment stands relative to the word that expands
# it is not followed: a name is marked once any word anywhere in the command
# assigns it a value that holds a git, /git or commit word, and a word that may
# run as the program and expands a marked name is refused as a program this
# hook cannot read. A value is read for those words as an env -S string is,
# glued -S layers included: its quotes are dropped, and a word also starts
# after every =, S, \ and _ (`-Sgit`, `--split-string=git`, `\_git`), which can
# only mark more. Every word shaped NAME=, NAME+=, NAME[..]= or NAME[..]+=
# counts, wherever it stands, which takes in a prefix or plain assignment,
# export, declare, typeset, local and readonly with or without options, and an
# array's words (`C=(git commit)`): following where each command starts would
# tie this to the parse, and a word that assigns nothing (`echo C=git`) can
# only refuse more. A value that expands a name an earlier word marked takes
# that mark (`G='git commit'; C=$G`). A value inherited from the environment
# stays unseen. A mark keeps its kind, git for a value with a git or /git word
# and commit for one with only a commit word, and marked names use
# lookup_function's keying: an index into VAR_MARKED behind a key with its own
# prefix, so an imported variable of that name marks nothing.
# Bash 3.2 copies the rest of the string for each match of ${x//p/r} and each
# ${x#*p}, so reading a dense word that way costs time in the square of its
# length and can pass the hook's 10 s timeout, where it fails open. Words are
# matched against whole patterns, or split into an array on IFS with globbing
# off for the split, instead.
VAR_MARKED=()
VAR_KIND=()
ASSIGNMENT_HEAD='^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?[+]?='
REFERENCE_NAME='^[{]?([A-Za-z_][A-Za-z0-9_]*)'
marked_at=-1
name_marked() {
  local key="_cc_var_$1" mark
  mark=${!key-}
  [[ "$mark" =~ ^[0-9]{1,9}$ ]] || return 1
  mark=$((10#$mark))
  if ((mark < ${#VAR_MARKED[@]})) && [[ "${VAR_MARKED[mark]}" == "$1" ]]; then
    marked_at=$mark
    return 0
  fi
  return 1
}
# Split $1 at every character of $2 into WORD_PARTS.
split_word() {
  local IFS=$2 noglob=""
  [[ "$-" == *f* ]] || { noglob=1; set -f; }
  # shellcheck disable=SC2206  # the split is the point, and globbing is off
  WORD_PARTS=($1)
  [[ -z "$noglob" ]] || set +f
}
# Whether a word expands, as $NAME or ${NAME...}, a marked name, or with a
# second argument a name marked git. With few marks, each marked name is matched
# against the word as a pattern; with many, the word is split at every $ and
# each name after one is looked up.
MARKS_MATCHED_BY_PATTERN=16
expands_marked() {
  ((${#VAR_MARKED[@]} > 0)) || return 1
  [[ "$1" == *\$* ]] || return 1
  local index count name part LC_ALL=C
  if ((${#VAR_MARKED[@]} <= MARKS_MATCHED_BY_PATTERN)); then
    for ((index = 0; index < ${#VAR_MARKED[@]}; index++)); do
      [[ -z "${2-}" || "${VAR_KIND[index]}" == git ]] || continue
      name=${VAR_MARKED[index]}
      case "$1" in
        *"\$$name" | *"\$$name"[!A-Za-z0-9_]* | *"\${$name"[!A-Za-z0-9_]*) return 0 ;;
      esac
    done
    return 1
  fi
  # Walked in order, not by index: bash 3.2 finds an element by index from the
  # start of the array, which is again the square of the length. The text
  # before the first $ is not a reference.
  split_word "$1" '$'
  count=0
  for part in "${WORD_PARTS[@]}"; do
    ((count++ > 0)) || continue
    [[ "$part" =~ $REFERENCE_NAME ]] || continue
    name_marked "${BASH_REMATCH[1]}" || continue
    [[ -z "${2-}" || "${VAR_KIND[marked_at]}" == git ]] || continue
    return 0
  done
  return 1
}
# The kind of mark a value earns, in value_kind: git, commit, or empty.
read_value_kind() {
  local value=$1 IFS=""
  value_kind=""
  [[ "$value" == *git* || "$value" == *commit* || "$value" == *[\'\"]* ]] || return 0
  if [[ "$value" == *[\'\"]* ]]; then
    split_word "$value" "'\""
    value="${WORD_PARTS[*]-}"
  fi
  split_word "$value" $' \t\n=S\\_'
  IFS=" "
  value=" ${WORD_PARTS[*]-} "
  case "$value" in
    *" git "* | *"/git "*) value_kind=git ;;
    *" commit "*) value_kind=commit ;;
  esac
}
# The command's assignments are read the first time a word is checked, so a
# command that never expands a variable where one is checked pays nothing.
assignments_read=""
read_assignments() {
  [[ -n "$assignments_read" ]] && return 0
  assignments_read=1
  mark_assignments
}
# A word in an env -S string, or one env may read as one. With a second
# argument, only a name marked git counts.
refuse_assigned_names() {
  read_assignments
  ! expands_marked "$1" "${2-}" || block_assigned_program
}
# The word at token_index, which may run as the program; $2 is set when a
# command substitution continues it. One with an expansion outside quotes can
# split into a program and its arguments, so any mark refuses it. One whose
# expansions are all quoted stays one word, which runs git only when it ends in
# git or /git: a commit mark is not read there, and nor is any mark when the
# text after its last expansion is plain and cannot end the word that way
# (`"$G/bin/tool"`, `"./scripts/$KIND.sh"`).
refuse_program_word() {
  local tail
  read_assignments
  if [[ "${TOKEN_EXPANSION[token_index]}" != quoted || -n "${2-}" ]]; then
    ! expands_marked "$1" || block_assigned_program
    return 0
  fi
  expands_marked "$1" git || return 0
  # What follows the word's last $.
  split_word "$1" '$'
  tail=${WORD_PARTS[${#WORD_PARTS[@]} - 1]}
  if [[ "$tail" == \{* ]]; then
    tail=${tail#*\}}
  else
    tail=${tail#"${tail%%[!A-Za-z0-9_]*}"}
  fi
  if [[ -n "$tail" && "$tail" != *[\{\}\`]* && "/git" != *"$tail" && "$tail" != */git ]]; then
    return 0
  fi
  block_assigned_program
}
mark_assignments() {
  local index word name value depth member existing LC_ALL=C
  local members=()
  for ((index = 0; index < orig_end; index++)); do
    word=${TOKENS[index]}
    [[ "$word" == [A-Za-z_]*=* && "$word" =~ $ASSIGNMENT_HEAD ]] || continue
    value=${word:${#BASH_REMATCH[0]}}
    name=${word%%[[+=]*}
    existing=-1
    if name_marked "$name"; then
      [[ "${VAR_KIND[marked_at]}" != git ]] || continue
      existing=$marked_at
    fi
    if [[ -z "$value" && "${TOKENS[index + 1]-}" == "$BOUNDARY_PREFIX(" ]]; then
      # An array's words, up to its closing parenthesis, as one value
      # (collected in an array, so a long one is not copied word by word).
      depth=1
      member=$((index + 2))
      members=()
      while ((member < orig_end && depth > 0)); do
        case "${TOKENS[member]}" in
          "$BOUNDARY_PREFIX(" | "$BOUNDARY_PREFIX\$(") depth=$((depth + 1)) ;;
          "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$)" | "$BOUNDARY_PREFIX\$)+") depth=$((depth - 1)) ;;
          *) members+=("${TOKENS[member]}") ;;
        esac
        member=$((member + 1))
      done
      value=" ${members[*]-}"
    fi
    read_value_kind "$value"
    if [[ -z "$value_kind" ]] && expands_marked "$value"; then
      value_kind=commit
      ! expands_marked "$value" git || value_kind=git
    fi
    [[ -n "$value_kind" ]] || continue
    if ((existing >= 0)); then
      VAR_KIND[existing]=$value_kind
      continue
    fi
    printf -v "_cc_var_$name" '%s' "${#VAR_MARKED[@]}"
    VAR_MARKED+=("$name")
    VAR_KIND+=("$value_kind")
  done
}
# `command` runs a builtin or a program, never a shell function, so a name behind
# it is not looked up among the functions defined below.
function_lookup=1
# The main loop's own record of open parentheses, one character each: p for a
# subshell, c for a command substitution that is (part of) the program name, and
# 0 or 1 for any other substitution -- the command-start state to restore once it
# closes. `echo $(date) git commit` passes git as an argument to echo, while
# `out=$(date) git commit` runs git behind an assignment.
paren_stack=""
# Set when a substitution closes glued to the next word, which then continues
# that word rather than starting a new one: the program name for
# `$(npm bin)/eslint`, the assignment for `out=$(date)x git commit`.
cmdword_continues=""
assignment_continues=""
# Functions defined earlier in the same command: name and body token range. A
# call is replaced by its body with the call's words in place of "$@" and $1..$9,
# so the git parse below judges what the call actually runs -- the same verdict
# the body would get written out inline. Definitions themselves run nothing.
FUNC_NAMES=()
FUNC_BODY_START=()
FUNC_BODY_END=()
FUNC_CERTAIN=()
# Bash 3.2 has no associative arrays. Its variable table supplies the name
# index instead: validated identifiers get a literal key; other names get a
# disjoint, byte-encoded key. Only printf -v and indirect expansion access it,
# never eval. A same-name chain preserves uncertain/redefined bodies.
FUNC_PREVIOUS=()
lookup_function() {
  local name=$1 byte offset LC_ALL=C
  if [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    func_key="_cc_func_l_$name"
  else
    func_key="_cc_func_x_"
    for ((offset = 0; offset < ${#name}; offset++)); do
      printf -v byte '%02x' "'${name:offset:1}"
      func_key="$func_key$byte"
    done
  fi
  func_head=${!func_key-}
  # Ignore imported variables, including arithmetic-looking text. A stored
  # index must name an existing definition of this exact function. Every new
  # definition overwrites its key before a subsequent lookup can use it.
  if [[ "$func_head" =~ ^[0-9]{1,9}$ ]]; then
    func_head=$((10#$func_head))
    if ((func_head < ${#FUNC_NAMES[@]})) && [[ "${FUNC_NAMES[func_head]}" == "$name" ]]; then
      return
    fi
  fi
  func_head=-1
}
# Open if/while/until/for/case/select constructs, and open brace groups, so that
# a definition inside one is known not to be certain to run: a group can itself
# be conditional (`false && { ...; }`), backgrounded or piped. And whether a
# heredoc has been opened: its text is parsed as commands here, so a definition
# after one may be only prose.
cond_depth=0
group_depth=0
heredoc_seen=""
BRACE_MATCH=()
braces_stale=1
# A call is inlined by appending the body after everything read so far and
# reading it there, then returning to just after the call: the regions being
# read form a stack of function, end and return index. Appending costs the size
# of the body, where splicing it into place copied the whole token list on every
# call and passed the hook's 10 s timeout for a few hundred calls in a long
# command. Inlining is bounded twice. Recursion (`f() { f; }; f`) stops at a
# depth of 8 calls of one function inside its own body, so that a helper called
# twenty times in a row is not mistaken for one calling itself. And the tokens
# inlining may add are capped, which bounds the work in all, and stops a body
# that multiplies its arguments (`f() { f "$@" "$@"; }`) from doubling them at
# every level. Past a bound a call is not read; what it may still not do is
# described where it is judged, below.
RECURSION_LIMIT=8
inline_budget=$((token_count + 4096))
REGION_FUNC=()
REGION_END=()
REGION_RETURN=()
region_depth=0
while :; do
  while ((region_depth > 0)) && ((token_index >= REGION_END[region_depth - 1])); do
    token_index=${REGION_RETURN[region_depth - 1]}
    region_depth=$((region_depth - 1))
  done
  ((region_depth > 0 || token_index < orig_end)) || break
  current="${TOKENS[token_index]}"
  scan_start=-1
  indirect=""
  case "$current" in
    *'<<<'*) ;;
    *'<<'*) heredoc_seen=1 ;;
  esac
  if [[ "$current" == "$BOUNDARY_PREFIX"* ]]; then
    resume=1
    cmdword_continues=""
    assignment_continues=""
    env_value_continues=""
    env_restore=""
    case "$current" in
      "$BOUNDARY_PREFIX(")
        # A process substitution (`<(`, `>(`) is a word of the command around
        # it, as `$(` is: when it closes, that command resumes where it was, so
        # `cat <(a) <(b "$x")` does not read the second < as a redirection
        # before a program. A subshell `(` closes at a command start.
        if ((token_index > 0)) && [[ "${TOKENS[token_index - 1]}" == [\<\>] \
          && -z "${TOKEN_QUOTED[token_index - 1]-}${TOKEN_EXPANSION[token_index - 1]-}" ]]; then
          paren_stack="${paren_stack}${at_command_start}"
        else
          paren_stack="${paren_stack}p"
        fi
        ;;
      "$BOUNDARY_PREFIX\$(")
        if [[ -n "$env_value_subst" ]]; then
          paren_stack="${paren_stack}${env_value_subst}"
          env_value_subst=""
        else
          paren_stack="${paren_stack}${at_command_start}"
        fi
        ;;
      "$BOUNDARY_PREFIX)" | "$BOUNDARY_PREFIX\$)" | "$BOUNDARY_PREFIX\$)+")
        opener="${paren_stack#"${paren_stack%?}"}"
        paren_stack="${paren_stack%?}"
        case "$opener" in
          0) resume=0 ;;
          1) [[ "$current" != "$BOUNDARY_PREFIX\$)+" ]] || assignment_continues=1 ;;
          # An env option value that ran into this substitution: env and what
          # its options set so far still hold once it closes.
          [eEA])
            env_restore=$opener
            [[ "$current" != "$BOUNDARY_PREFIX\$)+" ]] || env_value_continues=1
            ;;
          c)
            resume=0
            if [[ "$current" == "$BOUNDARY_PREFIX\$)+" ]]; then
              cmdword_continues=1
            else
              scan_start=$((token_index + 1))
              indirect=1
            fi
            ;;
        esac
        ;;
    esac
    at_command_start=$resume
    command_prefix=""
    env_prefix=""
    exec_prefix=""
    runner_risk=""
    runner_appends=""
    function_lookup=1
    if [[ -n "$env_restore" ]]; then
      env_prefix=1
      [[ "$env_restore" == e ]] || runner_risk=1
      [[ "$env_restore" != A ]] || runner_appends=1
    fi
    if ((scan_start < 0)); then
      token_index=$((token_index + 1))
      continue
    fi
  elif [[ -n "$env_value_continues" ]]; then
    # The rest of the env option value in `-C "$(pwd)"x`: the word after it is
    # still env's, unless another substitution continues the value.
    env_value_continues=""
    [[ "${TOKENS[token_index + 1]-}" != "$BOUNDARY_PREFIX\$(" ]] || note_env_value_subst
    token_index=$((token_index + 1))
    continue
  elif [[ -n "$assignment_continues" ]]; then
    # The rest of `out=$(date)x`: still the assignment, so the next word is still
    # the command.
    assignment_continues=""
    token_index=$((token_index + 1))
    continue
  elif [[ -n "$cmdword_continues" ]]; then
    # The word glued to a closing command-name substitution: `$(npm bin)/eslint`.
    # It may open another one (`$(a)$(b)`); otherwise the arguments follow it.
    cmdword_continues=""
    if [[ "${TOKENS[token_index + 1]-}" == "$BOUNDARY_PREFIX\$(" ]]; then
      paren_stack="${paren_stack}c"
      at_command_start=1
      token_index=$((token_index + 2))
      continue
    fi
    scan_start=$((token_index + 1))
    indirect=1
  fi
  if ((at_command_start)) && [[ "$current" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
    token_index=$((token_index + 1))
    continue
  fi
  if ((at_command_start)); then
    case "$current" in
      "if" | "while" | "until" | "for" | "case" | "select") cond_depth=$((cond_depth + 1)) ;;
      "fi" | "done" | "esac") ((cond_depth == 0)) || cond_depth=$((cond_depth - 1)) ;;
      "{") [[ -n "${TOKEN_EXPANSION[token_index]-}" ]] || group_depth=$((group_depth + 1)) ;;
      "}") [[ -n "${TOKEN_EXPANSION[token_index]-}" ]] || ((group_depth == 0)) || group_depth=$((group_depth - 1)) ;;
    esac
  fi
  # A shell keyword introduces a command rather than being one, so the word after
  # it is still at a command start. Without this, `if git commit ...` and the
  # body of a `for ... do` loop are never recognised as git invocations at all.
  # `{` is in the list because a function body never reaches it: a definition is
  # recognised by its name, below, and skipped whole, so a `{` seen here opens a
  # group, which runs where it stands.
  if ((at_command_start)); then
    case "$current" in
      if | then | elif | else | do | while | until | "!" | "{")
        token_index=$((token_index + 1))
        continue
        ;;
    esac
  fi
  if ((at_command_start)) && [[ "$current" == "command" || "$current" == "time" || "$current" == "builtin" ]]; then
    command_prefix=1
    [[ "$current" == "time" ]] || function_lookup=""
    token_index=$((token_index + 1))
    continue
  fi
  if ((at_command_start)) && [[ -n "$command_prefix" ]]; then
    case "$current" in
      -p) token_index=$((token_index + 1)); continue ;;
      --) command_prefix=""; token_index=$((token_index + 1)); continue ;;
    esac
  fi
  if ((at_command_start)) && [[ "$current" == exec ]]; then lookup_function exec; fi
  # `exec` runs its words as a program, in place of the shell, as `command` does:
  # never a shell function. Its own options are -c and -l, which take nothing,
  # and -a, which takes the name to give the program. A function may itself be
  # named exec, and then a definition is not a call and a call runs the body,
  # unless `command` or `builtin` came first, which skip functions.
  if ((at_command_start)) && [[ "$current" == "exec" && -z "${TOKEN_EXPANSION[token_index]-}" ]] \
    && [[ "${TOKENS[token_index + 1]-}" != "$BOUNDARY_PREFIX(" ]] \
    && { [[ -z "$function_lookup" ]] || ((func_head < 0)); }; then
    exec_prefix=1
    function_lookup=""
    token_index=$((token_index + 1))
    continue
  fi
  # A redirection before the program (`>/dev/null git commit`, `exec 3>&1 git
  # commit`) is removed by the shell, target and all, and the words after it
  # are read as if it were not there. Where the target cannot be placed (a
  # process substitution, or a last operator that may be quoted), a git or a
  # program this hook cannot read after it is refused.
  if ((at_command_start)) && [[ "${TOKEN_EXPANSION[token_index]-}" != literal && "$current" == *[\<\>]* ]]; then
    redirect_word=${current%%[<>]*}
    if [[ -z "$redirect_word" || "$redirect_word" == "&" || "$redirect_word" != *[!0-9]* ]] \
      || [[ "$redirect_word" =~ $FD_VARNAME ]]; then
      next_index=$((token_index + 1))
      if [[ "$current" == *[\<\>] || "$current" == *[\<\>]\& || "$current" == *\>\| || "$current" == *\<\<- ]]; then
        case "${TOKENS[next_index]-}" in
          "$BOUNDARY_PREFIX("* | "$BOUNDARY_PREFIX\$("* | "<" | ">") refuse_git_ahead "$next_index" ;;
          "$BOUNDARY_PREFIX"*) ;;
          *)
            [[ -z "${TOKEN_QUOTED[token_index]-}" ]] || refuse_git_ahead "$next_index"
            next_index=$((next_index + 1))
            ;;
        esac
      fi
      # A target that runs on into a command substitution (`> $(echo f)`).
      case "${TOKENS[next_index]-}" in
        "$BOUNDARY_PREFIX\$("*) refuse_git_ahead "$next_index" ;;
      esac
      token_index=$next_index
      continue
    fi
    # A program glued to a redirection (`git>out commit`) is that program, and
    # its target is glued too unless the word ends in an operator or runs on
    # into a command substitution (`git>$(echo f)`).
    if [[ -n "${TOKEN_QUOTED[token_index]-}" || "$current" == *[\<\>] || "$current" == *[\<\>]\& || "$current" == *\>\| || "$current" == *\<\<- ]] \
      || [[ "${TOKENS[token_index + 1]-}" == "$BOUNDARY_PREFIX\$("* ]]; then
      [[ "${redirect_word##*/}" != git && "$redirect_word" != *'$'* ]] || block_unparsed
    else
      current=$redirect_word
    fi
  fi
  if ((at_command_start)) && [[ -n "$exec_prefix" ]]; then
    case "$current" in
      --)
        exec_prefix=""
        token_index=$((token_index + 1))
        continue
        ;;
      -?*)
        # Any cluster of c and l (`-clc`), then, if an a follows, the name:
        # the rest of this word after that a (`-afoo`, `-afooa`), or the next
        # word when nothing follows it. Any other letter makes exec fail, so
        # reading it as an option only errs toward a scan.
        exec_opts=${current#-}
        if [[ "$exec_opts" != *a* ]]; then
          token_index=$((token_index + 1))
          continue
        fi
        name_index=$token_index
        exec_name=${exec_opts#*a}
        if [[ -z "$exec_name" ]]; then
          name_index=$((token_index + 1))
          exec_name=${TOKENS[name_index]-}
        fi
        if [[ "$exec_name" != "$BOUNDARY_PREFIX"* ]]; then
          # Run under a name starting git-, git takes the rest as its
          # subcommand, so `exec -a git-commit git -m x` commits. Under such a
          # name, or one this hook cannot read, a git (or a program this hook
          # cannot read) is refused.
          # A redirection where the name should be is not followed either.
          if [[ -n "${TOKEN_EXPANSION[name_index]-}" || "$exec_name" == *[\<\>]* || "${exec_name##*/}" == git-* ]]; then
            refuse_git_ahead "$((name_index + 1))"
          fi
          token_index=$((name_index + 1))
          continue
        fi
        ;;
    esac
    exec_prefix=""
  fi
  if ((at_command_start)) && [[ "$current" == "env" || "$current" == */env ]]; then
    env_prefix=1
    token_index=$((token_index + 1))
    continue
  fi
  if ((at_command_start)) && [[ -n "$env_prefix" && "$current" == -* ]]; then
    if [[ "$current" == -- ]]; then
      env_prefix=""
      token_index=$((token_index + 1))
      continue
    fi
    # Which option this word is, as the letter of its short form: "" for one
    # that takes no value, ? for one this hook does not know, h for one that
    # ends env before any command runs. -i and -v (and a lone -, which is -i)
    # take nothing; -0 (--null) is h, because both GNU env and macOS env exit
    # 125 rather than run a command given with it; -u, -C, -P, -S and -a take a
    # value, the rest of a short cluster (`-uNAME`, `-iuNAME`) or after = in a
    # long option, else the next word. F stands for --env0-from, which has no
    # short form.
    env_letter="?"
    env_value=""
    env_attached=""
    case "$current" in
      -) env_letter="" ;;
      --*)
        # GNU env 9.x long options, each with the letter of its class: a value
        # letter as above, "" for none or a value only after = (the
        # *-signal[=SIG] options), h for --help, --version and --null. getopt_long
        # takes an exact name, else a unique prefix (`--deb`, `--un=FOO`); an
        # ambiguous (`--de`, `--i`) or unknown one stays ?.
        env_name=${current%%=*}
        env_name=${env_name#--}
        env_match=""
        for env_row in argv0:a block-signal: chdir:C debug: default-signal: env0-from:F help:h \
          ignore-environment: ignore-signal: list-signal-handling: null:h split-string:S unset:u version:h; do
          if [[ "${env_row%%:*}" == "$env_name" ]]; then
            env_match=$env_row
            break
          fi
          if [[ "${env_row%%:*}" == "$env_name"* ]]; then
            if [[ -z "$env_match" ]]; then env_match=$env_row; else env_match="?"; fi
          fi
        done
        case "$env_match" in
          "" | "?") ;;
          *:h)
            # --help and --version print and exit, or fail on an =value, and
            # --null refuses a command: the words after them never run, as
            # after `nohup --help`.
            at_command_start=0
            token_index=$((token_index + 1))
            continue
            ;;
          *:)
            # An =value on an option that takes none (all but the
            # *-signal[=SIG] ones) makes GNU env exit 125, and macOS env has
            # no long options: the words after it never run.
            if [[ "$current" == --*=* && "$env_match" != *-signal: ]]; then
              at_command_start=0
              token_index=$((token_index + 1))
              continue
            fi
            env_letter=""
            ;;
          *) env_letter=${env_match#*:} ;;
        esac
        ;;
      *)
        env_opts=${current#-}
        while [[ -n "$env_opts" ]]; do
          env_letter=${env_opts:0:1}
          env_opts=${env_opts#?}
          case "$env_letter" in
            [iv]) env_letter="" ;;
            0)
              env_letter=h
              break
              ;;
            [uCPSa]) break ;;
            *)
              env_letter="?"
              break
              ;;
          esac
        done
        if [[ "$env_letter" == h ]]; then
          # -0 anywhere in a short cluster: env runs no command.
          at_command_start=0
          token_index=$((token_index + 1))
          continue
        fi
        if [[ -n "$env_opts" ]]; then
          env_value=$env_opts
          env_attached=1
        fi
        ;;
    esac
    if [[ "$current" == --*=* ]]; then
      env_value=${current#*=}
      env_attached=1
    fi
    if [[ -z "$env_letter" ]]; then
      token_index=$((token_index + 1))
      continue
    fi
    # An option this hook does not know may take the next word, so the program
    # cannot be placed: a git, or a program this hook cannot read, is refused.
    [[ "$env_letter" != "?" ]] || refuse_git_ahead "$token_index"
    env_value_index=$token_index
    if [[ -z "$env_attached" ]]; then
      env_value_index=$((token_index + 1))
      env_value=${TOKENS[env_value_index]-}
      # A redirection where the value should be is removed by the shell, and
      # env takes its value from a later word (`env -S >out 'git commit'`).
      # Which word is not followed: a git, or a program this hook cannot read,
      # later in the command is refused, and after -S so is a git word inside
      # any later string, as -S itself reads it. A quoted < or > is part of
      # the value, not a redirection.
      if [[ "${TOKEN_EXPANSION[env_value_index]-}" != literal && "$env_value" == *[\<\>]* ]]; then
        [[ "$env_letter" != S ]] || refuse_env_strings_ahead "$env_value_index"
        refuse_git_ahead "$env_value_index"
        token_index=$((token_index + 1))
        continue
      fi
    fi
    # A value that is missing makes env fail: the word is read as before.
    if [[ "$env_letter" != "?" ]] && ((env_value_index < token_count)) && [[ "$env_value" != "$BOUNDARY_PREFIX"* ]]; then
      env_value_kind=${TOKEN_EXPANSION[env_value_index]-}
      [[ "$env_value_kind" != literal ]] || env_value_kind=""
      case "$env_letter" in
        # -C runs the program in another directory, so this index is not the
        # one a commit there would record, and --env0-from reads variables,
        # GIT_* among them, from a file: a visible commit is refused, as
        # through sudo. -u and -P (which only picks where the program is
        # found) leave the commit to be scanned.
        C | F) runner_risk=1 ;;
        a)
          # Run under a name starting git-, git takes the rest as its
          # subcommand, so `env -a git-commit git status` commits, as with
          # exec -a. A quoted < or > (literal) is part of the name, not a
          # redirection.
          if [[ -n "$env_value_kind" || ("${TOKEN_EXPANSION[env_value_index]-}" != literal && "$env_value" == *[\<\>]*) \
            || "$env_value" == git-* || "${env_value##*/}" == git-* ]]; then
            refuse_git_ahead "$((env_value_index + 1))"
          fi
          ;;
        S)
          # -S splits its value into words and runs them, with the words after
          # it as arguments. A git among them is refused. Only whole words
          # count: `legit.py` names no git, and a git in a comment is not run.
          split_env_string "$env_value"
          for env_word in ${ENV_WORDS[@]+"${ENV_WORDS[@]}"}; do
            [[ "$env_word" != git && "$env_word" != */git ]] || block_unparsed
          done
          token_index=$((env_value_index + 1))
          # An empty string adds no words: the next word is still env's.
          ((${#ENV_WORDS[@]} > 0)) || continue
          # A string that starts with an option or an assignment leaves the
          # program to the words after it, and one whose first word holds an
          # expansion (the shell's, or env's own ${NAME}) names a program this
          # hook cannot read. As after any such program, a git after the
          # string, or a commit in or after it, is refused. GNU env re-parses
          # the options a string supplies, so one that starts with an option
          # can supply another -S (`env -S '-S' 'git commit'`, `env -S
          # '-Sgit commit'`): the string itself and each later word are then
          # read for glued -S layers too. So are they after a first word that
          # holds an expansion, which can supply that option (`X=-S env -S
          # '${X}' 'git commit'`).
          case "${ENV_WORDS[0]}" in
            -* | *=* | *[\$\`]*)
              # A ${NAME} in the string that the command visibly assigns git
              # or commit to is read as that value (#71), after an assignment
              # too: `X=git; env -S 'FOO=1 ${X}' -c alias.ci=commit ci`.
              for env_word in "${ENV_WORDS[@]}"; do
                [[ "$env_word" != commit ]] || block_indirect_commit
                [[ "$env_word" != *\$* ]] || refuse_assigned_names "$env_word"
              done
              if [[ "${ENV_WORDS[0]}" == -* || "${ENV_WORDS[0]}" == *[\$\`]* ]]; then
                refuse_env_strings_ahead "$env_value_index"
              fi
              refuse_git_ahead "$token_index" named
              indirect=1
              refuse_commit_ahead "$token_index"
              ;;
          esac
          at_command_start=0
          continue
          ;;
      esac
      token_index=$((env_value_index + 1))
      [[ "${TOKENS[token_index]-}" != "$BOUNDARY_PREFIX\$(" ]] || note_env_value_subst
      continue
    fi
  fi
  # A function definition: `name() {`, `function name {` or `function name() {`,
  # with any newlines before the brace. Record the body and step over all of it;
  # defining a function runs nothing, so nothing in the body is judged here. A
  # body that is not a brace group, or a brace that never closes, is left to the
  # ordinary parse, which reads it as though it ran.
  if ((at_command_start)) && [[ -z "$command_prefix$env_prefix" && -z "${TOKEN_EXPANSION[token_index]-}" ]]; then
    def_name=""
    def_open=-1
    if [[ "$current" == "function" ]] && ((token_index + 1 < token_count)) \
      && [[ "${TOKENS[token_index + 1]}" != "$BOUNDARY_PREFIX"* && -z "${TOKEN_EXPANSION[token_index + 1]-}" ]]; then
      def_name=${TOKENS[token_index + 1]}
      def_open=$((token_index + 2))
      if [[ "${TOKENS[def_open]-}" == "$BOUNDARY_PREFIX(" && "${TOKENS[def_open + 1]-}" == "$BOUNDARY_PREFIX)" ]]; then
        def_open=$((def_open + 2))
      fi
    elif [[ "${TOKENS[token_index + 1]-}" == "$BOUNDARY_PREFIX(" && "${TOKENS[token_index + 2]-}" == "$BOUNDARY_PREFIX)" ]]; then
      def_name=$current
      def_open=$((token_index + 3))
    fi
    if [[ -n "$def_name" ]]; then
      while [[ "${TOKENS[def_open]-}" == "$BOUNDARY_PREFIX;" ]]; do def_open=$((def_open + 1)); done
    fi
    if [[ -n "$def_name" && "${TOKENS[def_open]-}" == "{" ]]; then
      [[ -z "$braces_stale" ]] || match_braces
      def_close=${BRACE_MATCH[def_open]--1}
      # And never outside the command's own tokens, or the inlined body, that
      # holds the definition: a closing brace from another region would skip
      # everything between.
      region_limit=$orig_end
      ((region_depth == 0)) || region_limit=${REGION_END[region_depth - 1]}
      ((def_close < region_limit)) || def_close=-1
      # A heredoc inside the range means prose was parsed as commands, and its
      # braces may have paired with the wrong ones, so the range is not trusted
      # to be a body: it is read as though it ran instead.
      for ((brace_index = def_open + 1; brace_index < def_close; brace_index++)); do
        case "${TOKENS[brace_index]}" in
          *'<<<'*) ;;
          *'<<'*) def_close=-1; break ;;
        esac
      done
      if ((def_close >= 0)); then
        # Certain means this definition replaces any earlier one in the shell that
        # runs the command: not in a subshell or substitution, not inside a
        # conditional or a loop, not in a function body, and not joined to its
        # neighbours by `&&`, `||`, `|` or `&`. `( f() { :; } ); f` still runs the
        # outer f, and `if false; then f() { :; }; fi` defines nothing.
        def_certain=1
        if [[ -n "$paren_stack$heredoc_seen" ]] || ((region_depth > 0 || cond_depth > 0 || group_depth > 0)); then
          def_certain=""
        fi
        def_prev=""
        ((token_index == 0)) || def_prev=${TOKENS[token_index - 1]}
        case "$def_prev" in
          "" | "$BOUNDARY_PREFIX;") ;;
          *) def_certain="" ;;
        esac
        case "${TOKENS[def_close + 1]-}" in
          "" | "$BOUNDARY_PREFIX;") ;;
          *) def_certain="" ;;
        esac
        lookup_function "$def_name"
        FUNC_PREVIOUS+=("$func_head")
        printf -v "$func_key" '%s' "${#FUNC_NAMES[@]}"
        FUNC_NAMES+=("$def_name")
        FUNC_BODY_START+=("$((def_open + 1))")
        FUNC_BODY_END+=("$def_close")
        FUNC_CERTAIN+=("$def_certain")
        at_command_start=0
        token_index=$((def_close + 1))
        continue
      fi
    fi
  fi
  # `unset` removes a function (with -f, or when no variable has the name), so
  # after it no earlier definition of that name is certain to be in effect: the
  # call may run the program of that name instead.
  if ((at_command_start)) && [[ "$current" == "unset" && -z "${TOKEN_EXPANSION[token_index]-}" ]]; then
    unset_functions=1
    for ((unset_index = token_index + 1; unset_index < token_count; unset_index++)); do
      unset_word=${TOKENS[unset_index]}
      case "$unset_word" in
        "$BOUNDARY_PREFIX"*) break ;;
        -*)
          # -v alone unsets variables only.
          if [[ "$unset_word" == *v* && "$unset_word" != *f* ]]; then
            unset_functions=""
          fi
          ;;
        *)
          [[ -n "$unset_functions" ]] || continue
          # A name that is an expansion may be any function's: `x=git; unset
          # -f "$x"` removes git.
          unset_expansion=${TOKEN_EXPANSION[unset_index]-}
          if [[ "$unset_expansion" == quoted || "$unset_expansion" == split* ]]; then
            for ((lookup_index = 0; lookup_index < ${#FUNC_NAMES[@]}; lookup_index++)); do
              FUNC_CERTAIN[lookup_index]=""
            done
          else
            lookup_function "$unset_word"
            for ((lookup_index = func_head; lookup_index >= 0; lookup_index = FUNC_PREVIOUS[lookup_index])); do
              FUNC_CERTAIN[lookup_index]=""
            done
          fi
          ;;
      esac
    done
  fi
  # A call to a function defined above; a name called before its definition is
  # not yet a function. The call is read as every definition that may be the one
  # in effect: the latest, and each earlier one back to the latest that is
  # certain, since an uncertain definition may never have replaced it. As in the
  # shell, a certain definition replaces everything before it.
  func_index=-1
  call_certain=""
  call_unplaced=""
  CALL_DEFS=()
  if ((at_command_start)) && [[ -n "$function_lookup" && -z "$env_prefix" && -z "${TOKEN_EXPANSION[token_index]-}" ]]; then
    lookup_function "$current"
    for ((lookup_index = func_head; lookup_index >= 0; lookup_index = FUNC_PREVIOUS[lookup_index])); do
      ((func_index >= 0)) || func_index=$lookup_index
      CALL_DEFS+=("$lookup_index")
      if [[ -n "${FUNC_CERTAIN[lookup_index]}" ]]; then
        call_certain=1
        break
      fi
    done
  fi
  recursion=0
  if ((func_index >= 0)); then
    for ((region_index = 0; region_index < region_depth; region_index++)); do
      ((REGION_FUNC[region_index] != func_index)) || recursion=$((recursion + 1))
    done
  fi
  if ((func_index >= 0 && recursion < RECURSION_LIMIT)); then
    call_end=$((token_index + 1))
    while ((call_end < token_count)) && [[ "${TOKENS[call_end]}" != "$BOUNDARY_PREFIX"* ]]; do
      call_end=$((call_end + 1))
    done
    # The call's words, which become its positional parameters. A redirection
    # is not one of them: bash sets it up and removes it, target and all,
    # wherever it stands, so `g >/dev/null commit -m x` runs g with `commit -m
    # x`. A word is cut at its first < or >, and what came before stays unless
    # it only names a descriptor (`2>err`, `{fd}>err`) or is the & of `&>`; an
    # operator with nothing after it (`>`, `>&`, `>|`) takes the next word as
    # its target. A quoted or escaped prefix names no descriptor: `f '5'>out x`
    # passes 5 and x, as `f ''>out x` passes an empty word and x. Such a word is
    # cut where its first unquoted < or > stood, not at a quoted one (`f
    # '5>x'>out` passes 5>x), and one with none is no redirection at all.
    CALL_WORDS=()
    CALL_KINDS=()
    redirect_target=""
    redirect_last=""
    for ((arg_index = token_index + 1; arg_index < call_end; arg_index++)); do
      arg_word=${TOKENS[arg_index]}
      arg_kind=${TOKEN_EXPANSION[arg_index]-}
      if [[ -n "$redirect_target" ]]; then
        redirect_target=""
        redirect_last=$arg_index
        continue
      fi
      redirect_at=${TOKEN_PREFIX_QUOTED[arg_index]-}
      if [[ "$arg_kind" != literal && "$arg_word" == *[\<\>]* && "$redirect_at" != q ]]; then
        redirect_last=$arg_index
        if [[ -n "$redirect_at" ]]; then
          cut_call_word "$redirect_at"
        else
          redirect_op=${arg_word#*[<>]}
          arg_word=${arg_word%%[<>]*}
        fi
        [[ "$redirect_op" == *[!\<\>\&\|]* && "$redirect_op" != "<-" ]] || redirect_target=1
        if [[ -z "$redirect_at" ]] \
          && { [[ "$arg_word" != *[!0-9]* || "$arg_word" == "&" ]] || [[ "$arg_word" =~ $FD_VARNAME ]]; }; then
          continue
        fi
      fi
      CALL_WORDS+=("$arg_word")
      CALL_KINDS+=("$arg_kind")
    done
    call_count=${#CALL_WORDS[@]}
    # A substitution ends this collection, even in a quoted message argument:
    # `g -m "$(printf message)" -a` still passes -a to g. Its trailing words
    # cannot be dropped or substituted as missing positional parameters. Keep
    # body expansions unresolved, just as for an unplaced redirection target.
    case "${TOKENS[call_end]-}" in
      "$BOUNDARY_PREFIX\$("*) call_unplaced=1 ;;
      "$BOUNDARY_PREFIX("*)
        [[ -z "$redirect_target" && "$redirect_last" != $((call_end - 1)) ]] || call_unplaced=1
        ;;
    esac
    # The first of the call's words that can split into several. Up to it each
    # word is exactly one positional parameter; from it on, which word lands in
    # which parameter is unknown.
    first_split=0
    for ((arg_index = 0; arg_index < call_count; arg_index++)); do
      if [[ "${CALL_KINDS[arg_index]}" == split* ]]; then
        first_split=$((arg_index + 1))
        break
      fi
    done
    inline_room=$((inline_budget - token_count))
    # Each body starts at a separator, so that no scan of the command before it
    # runs on into the body.
    INLINE_TOKENS=("$BOUNDARY_PREFIX;")
    INLINE_EXPANSION=("")
    # Where in INLINE_TOKENS a body token with a quoted redirection prefix
    # landed, and its mark, so that its copy keeps the mark the original has.
    INLINE_PREFIX_QUOTED=()
    for def_index in "${CALL_DEFS[@]}"; do
      body_start=${FUNC_BODY_START[def_index]}
      body_end=${FUNC_BODY_END[def_index]}
      # The call's words replace the positional parameters only where they are
      # sure to line up. `shift` and `set` renumber them partway through the
      # body, and a function defined inside the body has positional parameters
      # of its own. In any of those the expansions are left unresolved, and the
      # parse refuses what it cannot place.
      substitute=1
      [[ -z "$call_unplaced" ]] || substitute=""
      for ((body_index = body_start; body_index < body_end; body_index++)); do
        case "${TOKENS[body_index]}" in
          shift | function) substitute="" ;;
          set)
            # Options, then words, and the words become the positional
            # parameters. The word after an -o or +o is an option name, so
            # `set -euo pipefail` leaves them alone. After a bare - or +, any
            # word is a parameter however it is spelled (`set - --amend`), while
            # either one alone changes nothing; a bare -- alone clears them.
            set_index=$((body_index + 1))
            while ((set_index < body_end)); do
              case "${TOKENS[set_index]}" in
                "$BOUNDARY_PREFIX"*) break ;;
                - | +)
                  case "${TOKENS[set_index + 1]-}" in
                    "" | "$BOUNDARY_PREFIX"*) ;;
                    *) substitute="" ;;
                  esac
                  break
                  ;;
                --) substitute=""; break ;;
                [-+]*o) set_index=$((set_index + 1)) ;;
                [-+]*) ;;
                *) substitute=""; break ;;
              esac
              set_index=$((set_index + 1))
            done
            ;;
          "$BOUNDARY_PREFIX(") [[ "${TOKENS[body_index + 1]-}" != "$BOUNDARY_PREFIX)" ]] || substitute="" ;;
        esac
      done
      for ((body_index = body_start; body_index < body_end; body_index++)); do
        ((${#INLINE_TOKENS[@]} <= inline_room)) || break
        body_token=${TOKENS[body_index]}
        body_expansion=${TOKEN_EXPANSION[body_index]-}
        if [[ -n "$substitute" && -n "$body_expansion" ]]; then
          # shellcheck disable=SC2016  # literal spellings of positional parameters
          case "$body_token" in
            '$'[@*] | '${'[@*]'}' | '${'[@*]':'[1-9]'}')
              # "$@": the call's words, one word each. "${@:2}": the same from
              # the second on, once the words before it are known to be one
              # parameter each. Unquoted, $@ and $* alike split each of those
              # words in turn: `run git commit -m x` with a body of `$*` runs a
              # commit. "$*" joins them into one word, and is left as it is.
              position=1
              [[ "$body_token" != '${'[@*]':'* ]] || position=${body_token//[^0-9]/}
              if ((first_split == 0 || position <= first_split)); then
                if [[ "$body_expansion" == split-words ]]; then
                  inline_unquoted "$((position - 1))" "$call_count" "$body_token"
                  continue
                elif [[ "$body_token" == *@* ]]; then
                  for ((arg_index = position - 1; arg_index < call_count; arg_index++)); do
                    inline_word "${CALL_WORDS[arg_index]}" "${CALL_KINDS[arg_index]}"
                  done
                  continue
                fi
              fi
              ;;
            '$'[1-9] | '${'[1-9]'}')
              position=${body_token//[^1-9]/}
              arg_index=$((position - 1))
              if ((first_split > 0 && position >= first_split)); then
                # A word that can split sits at or before this parameter, so its
                # value is unknown. Quoted it is still exactly one word, and a
                # quoted expansion is what the parse makes of it: `"$1"` given
                # `$d` is a single path to `-C`, never an extra subcommand.
                INLINE_TOKENS+=("$body_token")
                INLINE_EXPANSION+=("$body_expansion")
              elif ((arg_index >= call_count)); then
                # "$3" with no third argument is still one, empty, word; $3 is none.
                if [[ "$body_expansion" == quoted ]]; then
                  INLINE_TOKENS+=("")
                  INLINE_EXPANSION+=("")
                fi
              elif [[ "$body_expansion" == quoted ]]; then
                inline_word "${CALL_WORDS[arg_index]}" "${CALL_KINDS[arg_index]}"
              else
                inline_unquoted "$arg_index" "$((arg_index + 1))" "$body_token"
              fi
              continue
              ;;
          esac
        fi
        [[ -z "${TOKEN_PREFIX_QUOTED[body_index]-}" ]] \
          || INLINE_PREFIX_QUOTED+=("${#INLINE_TOKENS[@]}:${TOKEN_PREFIX_QUOTED[body_index]}")
        INLINE_TOKENS+=("$body_token")
        INLINE_EXPANSION+=("$body_expansion")
      done
      INLINE_TOKENS+=("$BOUNDARY_PREFIX;")
      INLINE_EXPANSION+=("")
    done
    if [[ -z "$call_certain" ]] && [[ "${current##*/}" == git || "$current" == exec || "${current##*/}" == nohup || "${current##*/}" == nice || "${current##*/}" == timeout || "${current##*/}" == sudo || "${current##*/}" == xargs ]]; then
      # An uncertain definition can leave git, exec or a runner in effect.
      # Read that external/builtin fallback with the original arguments too.
      if [[ -n "$call_unplaced" ]]; then
        # The substitution target cut off the call's words. After reading its
        # possible bodies, return to the original call behind `command`, which
        # skips function lookup. The regular git/exec parse then sees the whole
        # redirection and refuses what it cannot place, while an already known
        # read-only subcommand still passes. Never rebuild this fallback from
        # truncated CALL_WORDS or replay the substitution's commands twice.
        INLINE_TOKENS+=(command)
        INLINE_EXPANSION+=("")
        call_end=$token_index
      else
        INLINE_TOKENS+=(command "$current")
        INLINE_EXPANSION+=("" "")
        for ((arg_index = 0; arg_index < call_count; arg_index++)); do
          inline_word "${CALL_WORDS[arg_index]}" "${CALL_KINDS[arg_index]}"
        done
        INLINE_TOKENS+=("$BOUNDARY_PREFIX;")
        INLINE_EXPANSION+=("")
      fi
    fi
    if ((${#INLINE_TOKENS[@]} <= inline_room)); then
      for inline_offset in ${INLINE_PREFIX_QUOTED[@]+"${INLINE_PREFIX_QUOTED[@]}"}; do
        TOKEN_PREFIX_QUOTED[${#TOKENS[@]} + ${inline_offset%%:*}]=${inline_offset#*:}
      done
      TOKENS+=("${INLINE_TOKENS[@]}")
      TOKEN_EXPANSION+=("${INLINE_EXPANSION[@]}")
      REGION_FUNC[region_depth]=$func_index
      REGION_RETURN[region_depth]=$call_end
      token_index=$token_count
      token_count=${#TOKENS[@]}
      REGION_END[region_depth]=$token_count
      region_depth=$((region_depth + 1))
      braces_stale=1
      continue
    fi
  fi
  if ((at_command_start && func_index >= 0)); then
    # A call past the inlining bounds is not read, but its words may not say
    # commit.
    for ((arg_index = token_index + 1; arg_index < token_count; arg_index++)); do
      [[ "${TOKENS[arg_index]}" != "$BOUNDARY_PREFIX"* ]] || break
      [[ "${TOKENS[arg_index]}" != commit ]] || block_indirect_commit
    done
    # Past the recursion bound nothing more is needed: the same bodies were
    # inlined and parsed at every level above this one.
    if ((recursion < RECURSION_LIMIT)); then
      # Past the token cap, a body may never have been read at all, and
      # neither may the functions it calls: `c() { g; }` commits through g. So
      # nothing the call can reach, function by function, may name git or commit.
      CLOSURE=("${CALL_DEFS[@]}")
      closure_seen=" ${CALL_DEFS[*]} "
      closure_index=0
      while ((closure_index < ${#CLOSURE[@]})); do
        def_index=${CLOSURE[closure_index]}
        body_end=${FUNC_BODY_END[def_index]}
        for ((body_index = FUNC_BODY_START[def_index]; body_index < body_end; body_index++)); do
          body_token=${TOKENS[body_index]}
          case "$body_token" in
            git | */git | *commit*) block_indirect_commit ;;
          esac
          lookup_function "$body_token"
          for ((lookup_index = func_head; lookup_index >= 0; lookup_index = FUNC_PREVIOUS[lookup_index])); do
            if [[ "$closure_seen" != *" $lookup_index "* ]]; then
              CLOSURE+=("$lookup_index")
              closure_seen="$closure_seen$lookup_index "
            fi
          done
        done
        closure_index=$((closure_index + 1))
      done
    fi
    # Even if no room remains for bodies, an uncertain external program or
    # builtin exec still needs its original arguments checked. Re-enter once
    # without function lookup; the inlining bounds themselves stay unchanged.
    if [[ -z "$call_certain" && -n "$call_unplaced" ]] && [[ "${current##*/}" == git || "$current" == exec || "${current##*/}" == nohup || "${current##*/}" == nice || "${current##*/}" == timeout || "${current##*/}" == sudo || "${current##*/}" == xargs ]]; then
      function_lookup=""
      continue
    fi
    at_command_start=0
    token_index=$((token_index + 1))
    continue
  fi
  if ((at_command_start && scan_start < 0)) && [[ -z "${TOKEN_EXPANSION[token_index]-}" ]]; then
    runner_kind=${current##*/}
    case "$runner_kind" in
      nohup | nice | timeout | sudo | xargs)
        # sudo can select another cwd/config/user; xargs can append -a or
        # pathspecs. Neither can be cleared by scanning this process's index.
        [[ "$runner_kind" != sudo && "$runner_kind" != xargs ]] || runner_risk=1
        [[ "$runner_kind" != xargs ]] || runner_appends=1
        parse_runner "$runner_kind"
        function_lookup=""
        if ((runner_next >= 0)); then
          token_index=$runner_next
          continue
        fi
        at_command_start=0
        ;;
    esac
  fi
  # What runs is git itself, or a program name this hook cannot read: an
  # expansion (`$g`, "${GIT:-git}") or a command substitution. The second kind
  # is judged only on whether `commit` turns up where git would read its
  # subcommand; anything else is left alone, since `$PYTHON -c ...` and
  # `"$EDITOR" "$f"` are ordinary work. Backticks use the same substitution
  # boundaries, while literal backticks carry no expansion marker.
  if ((at_command_start && scan_start < 0)); then
    if [[ "$current" == "git" || "$current" == */git ]]; then
      scan_start=$((token_index + 1))
    elif [[ -n "${TOKEN_EXPANSION[token_index]-}" ]]; then
      # An expansion of a name the command visibly assigns git or commit to
      # (#71): `C='git commit'; $C -m x`, `G=git; "$G" -c alias.ci=commit ci`.
      # A word marked literal expands nothing, whatever $ it holds ('$C>x').
      if [[ "${TOKEN_EXPANSION[token_index]}" != literal && "$current" == *\$* ]]; then
        program_continued=""
        [[ "${TOKENS[token_index + 1]-}" != "$BOUNDARY_PREFIX\$(" ]] || program_continued=1
        refuse_program_word "$current" "$program_continued"
      fi
      if [[ "${TOKENS[token_index + 1]-}" == "$BOUNDARY_PREFIX\$(" ]]; then
        # `$(echo git) commit`: the program name is still being built. Its
        # arguments start where the substitution closes.
        paren_stack="${paren_stack}c"
        command_prefix=""
        env_prefix=""
        exec_prefix=""
        function_lookup=1
        token_index=$((token_index + 2))
        continue
      fi
      scan_start=$((token_index + 1))
      indirect=1
    fi
  fi
  if ((scan_start >= 0)); then
    scan_index=$scan_start
    candidate_repo_args=()
    # A global option this parser cannot resolve (-c, --no-pager, a -C value
    # with shell syntax) is only a problem when the subcommand turns out to be
    # `commit`. Defer the verdict: remember it, keep scanning for `commit`, and
    # let `git -C "$d" log` / `git --no-pager log` through untouched.
    pending_block=""
    config_override=""
    split_risk=""
    opaque_option=""
    option_value_index=-1
    scanned_past_commit=1
    while ((scan_index < token_count)); do
      current="${TOKENS[scan_index]}"
      if [[ "$current" == "$BOUNDARY_PREFIX\$(" ]]; then
        advance_substitution "$scan_index"
        scan_index=$subst_next
        continue
      fi
      [[ "$current" == "$BOUNDARY_PREFIX"* ]] && break
      # One splittable token anywhere ahead of the subcommand is enough: the
      # words it expands to are git's arguments and never reach this parser, so
      # nothing read after it can be trusted to be the subcommand.
      [[ "${TOKEN_EXPANSION[scan_index]-}" != split* ]] || split_risk=1
      # A redirection is set up and removed by the shell, target and all,
      # wherever it stands, so `git >/dev/null commit` and `git 2>&1 commit`
      # still run commit: step over it. An operator with nothing after it takes
      # the next word as its target. Only a word with no quoted part, read from
      # the command itself rather than an inlined body, is trusted to be one:
      # quote removal loses which < or > was quoted, so `-C"/a>b">/dev/null`
      # would be cut in the wrong place and `>"${sink}>"` would seem to take the
      # next word; those are left to the scan below, as before. A word that
      # starts with the operator, or with a descriptor number, is stepped over;
      # one glued to a word before it is that word (`commit>out.txt`, `-C.>x`)
      # when its target is glued too. When the target is the next word, reading
      # the word alone would leave that target to be read as the subcommand
      # (`-C.> commit commit`), so such a word is also left as before. A word
      # that starts like a redirection but has a quoted part (`>"/tmp/out"`) is
      # still stepped over, but its last operator may be part of a quoted name
      # (`>"${sink}>"`), and then the next word is git's, not a target: a
      # `commit` anywhere after it is refused, and otherwise the next word is
      # stepped over as the target it would be if the operator was real.
      if [[ "${TOKEN_EXPANSION[scan_index]-}" != literal && "$current" == *[\<\>]* ]]; then
        redirect_word=${current%%[<>]*}
        redirect_unsure=""
        if ((scan_index >= orig_end)) || [[ -n "${TOKEN_QUOTED[scan_index]-}" ]]; then
          redirect_unsure=1
        fi
        # A descriptor is a number or, since bash 4.1, a `{varname}` the shell
        # allocates (`{fd}>out`).
        if [[ -z "$redirect_word" || "$redirect_word" == "&" || "$redirect_word" != *[!0-9]* ]] \
          || [[ "$redirect_word" =~ $FD_VARNAME ]]; then
          # Several can share a word (`2>"$sink">`): whether the next word is a
          # target depends on how the word ends, not on its first operator.
          scan_index=$((scan_index + 1))
          if [[ "$current" == *[\<\>] || "$current" == *[\<\>]\& || "$current" == *\>\| || "$current" == *\<\<- ]]; then
            # A target that is a process or command substitution
            # (`> >(cat)`, tokenized as `>` then a parenthesis) spans several
            # tokens; where it ends is not followed here.
            case "${TOKENS[scan_index]-}" in
              "$BOUNDARY_PREFIX("* | "$BOUNDARY_PREFIX\$("*)
                refuse_commit_ahead "$scan_index"
                break
                ;;
              "<" | ">")
                if [[ "${TOKENS[scan_index + 1]-}" == "$BOUNDARY_PREFIX("* ]]; then
                  refuse_commit_ahead "$scan_index"
                  break
                fi
                ;;
              "$BOUNDARY_PREFIX"*) continue ;;
            esac
            # Unsure, both readings stand: the next word is a target, or it
            # starts git's own words (`-C . commit`). Any commit later in the
            # command is refused rather than guessed at.
            [[ -z "$redirect_unsure" ]] || refuse_commit_ahead "$scan_index"
            scan_index=$((scan_index + 1))
          fi
          # A target that runs on into a command substitution (`> $(echo f)`,
          # tokenized as `$` then the substitution) ends where this parse does
          # not follow.
          case "${TOKENS[scan_index]-}" in
            "$BOUNDARY_PREFIX\$("*)
              refuse_commit_ahead "$scan_index"
              break
              ;;
          esac
          continue
        elif [[ -z "$redirect_unsure" && "$current" != *[\<\>] && "$current" != *[\<\>]\& && "$current" != *\>\| && "$current" != *\<\<- ]]; then
          current=$redirect_word
        fi
      fi
      case "$current" in
        -C)
          # A redirection where -C's path should be (`-C >out . commit`) is
          # removed by the shell, and the path is the word after it.
          if [[ "${TOKEN_EXPANSION[scan_index + 1]-}" != literal && "${TOKENS[scan_index + 1]-}" == *[\<\>]* ]]; then
            refuse_commit_ahead "$((scan_index + 1))"
          fi
          if ((scan_index + 1 < token_count)) && [[ "${TOKENS[scan_index + 1]}" != "$BOUNDARY_PREFIX"* ]]; then
            unsafe_value "${TOKENS[scan_index + 1]}" && pending_block=1
            [[ "${TOKEN_EXPANSION[scan_index + 1]-}" != split* ]] || split_risk=1
            candidate_repo_args+=("$current" "${TOKENS[scan_index + 1]}")
            scan_index=$((scan_index + 2))
          else
            pending_block=1
            scan_index=$((scan_index + 1))
          fi
          ;;
        -C?*)
          unsafe_value "${current:2}" && pending_block=1
          candidate_repo_args+=("${current:0:2}" "${current:2}")
          scan_index=$((scan_index + 1))
          ;;
        --version) break ;;
        # `git --help` lists exactly two global options that take a separate
        # value token: -C <path> and -c <name>=<value>. Every other long option
        # carries its value with `=`. Consuming -c's value is what keeps the
        # subcommand search honest: without it, `core.pager=cat` looks like the
        # subcommand and the scan runs on into the subcommand's own arguments.
        -c)
          pending_block=1
          config_override=1
          scan_index=$((scan_index + 2))
          ;;
        -c?* | --config-env*)
          pending_block=1
          config_override=1
          scan_index=$((scan_index + 1))
          [[ "$current" != --config-env ]] || option_value_index=$scan_index
          ;;
        # The global options that take no value, from git's own synopsis. Naming
        # the flags rather than the value-takers is the direction that fails
        # safe: an option git adds later is unrecognised, and unrecognised means
        # refuse rather than mistake its value for the subcommand.
        -p | -P | --paginate | --no-pager | --bare | --exec-path | --html-path \
          | --man-path | --info-path | --no-replace-objects | --no-lazy-fetch \
          | --no-optional-locks | --no-advice | --literal-pathspecs \
          | --no-literal-pathspecs | --glob-pathspecs | --noglob-pathspecs \
          | --icase-pathspecs | --no-icase-pathspecs)
          pending_block=1
          scan_index=$((scan_index + 1))
          ;;
        --*=*)
          # The value rides along with the =, so nothing extra is consumed.
          pending_block=1
          scan_index=$((scan_index + 1))
          ;;
        --*)
          # Unrecognised and without an =, so the next token may be its value.
          # `git --git-dir /repo/.git commit -m x` is accepted by git and would
          # otherwise read /repo/.git as the subcommand.
          pending_block=1
          opaque_option=1
          scan_index=$((scan_index + 1))
          # Behind a program name this hook cannot read, only the options git
          # itself gives a separate value are assumed to take one: `$g --git-dir
          # .git commit` commits, where `"$SCRIPT" --since HEAD~1 commit` need
          # not be git at all. (--super-prefix is gone from git 2.43, not from
          # the 2.39 that Xcode ships.)
          case "$current" in
            --git-dir | --work-tree | --namespace | --attr-source | --super-prefix) option_value_index=$scan_index ;;
          esac
          ;;
        commit)
          [[ -z "$indirect" ]] || block_indirect_commit
          [[ -z "$pending_block$runner_risk" ]] || block_unparsed
          scanned_past_commit=""
          ((commit_count += 1))
          if ((commit_count == 1)); then
            commit_index=$scan_index
            if [[ -n "${candidate_repo_args[*]-}" ]]; then
              REPO_ARGS=("${candidate_repo_args[@]}")
            fi
          fi
          break
          ;;
        *)
          # The first token that is not a global option is the subcommand -- if
          # it is a literal. An expansion here resolves to a word this hook
          # cannot see, and `git "$cmd" -m x` with cmd=commit is a commit, so it
          # is refused whether or not it could also split. main has this hole
          # too; it is closed here because this branch owns the question of when
          # the scan may trust a token. Only a splittable expansion earns the
          # quoting advice: `git "$sub"` is already quoted and still cannot be
          # identified, so telling it to quote would send it in a circle.
          #
          # None of that applies behind a program name this hook cannot read:
          # nothing says it is git, and `"$EDITOR" "$f"` is not a commit. What
          # still applies is the value one of git's options takes: if the
          # program is git, `$g --git-dir .git commit -m x` commits.
          if [[ -n "$indirect" ]]; then
            ((scan_index == option_value_index)) || break
            scan_index=$((scan_index + 1))
            continue
          fi
          case "${TOKEN_EXPANSION[scan_index]-}" in
            split*) block_unquoted_expansion ;;
            quoted) block_unparsed ;;
          esac
          # Scanning past it would read its own arguments, where a value such as
          # `--grep commit` is a search term rather than an invocation.
          #
          # Unless command-scoped config was set: then this token's expansion is
          # unknown and could be commit. Deciding that from the config key loses
          # a race it cannot win — `alias.ci=commit` is the obvious spelling,
          # `include.path` and `includeIf.*.path` reach the same place through a
          # file, and the next key is one review away. So -c before an
          # unidentified subcommand is refused whatever it sets.
          break
          ;;
      esac
    done
    # Reached without identifying a commit. Command-scoped config could rename
    # one, and an unquoted expansion could carry one in words this parser never
    # saw, so neither may end the scan quietly. Behind an unreadable program
    # name they may: `$PYTHON -c ...` sets no git config.
    if [[ -n "$scanned_past_commit" && -z "$indirect" ]]; then
      if [[ -n "$runner_appends" ]] && { ((scan_index >= token_count)) || [[ "${TOKENS[scan_index]}" == "$BOUNDARY_PREFIX"* ]]; }; then
        block_unparsed
      fi
      [[ -z "$config_override" ]] || block_config_override
      [[ -z "$split_risk" ]] || block_unquoted_expansion
      [[ -z "$opaque_option" ]] || block_unparsed
    fi
  fi
  at_command_start=0
  token_index=$((token_index + 1))
done
((commit_index >= 0)) || exit 0
[[ -z "$TOKENIZATION_ERROR" ]] || block_unparsed
((commit_count == 1)) || block_unparsed

ALL_MODE=""
PATHS=()
after_separator=""
token_index=$((commit_index + 1))
while ((token_index < token_count)); do
  current="${TOKENS[token_index]}"
  if [[ "$current" == "$BOUNDARY_PREFIX\$(" ]]; then
    advance_substitution "$token_index"
    token_index=$subst_next
    continue
  fi
  [[ "$current" == "$BOUNDARY_PREFIX"* ]] && break
  # A token that can add words is as dangerous here as before the subcommand:
  # it can introduce -a, which commits tracked files the index scan never saw.
  [[ "${TOKEN_EXPANSION[token_index]-}" != split* ]] || block_unparsed
  if [[ -n "$after_separator" ]]; then
    unsafe_value "$current" && block_unparsed
    [[ "$current" == *'*'* || "$current" == *'?'* || "$current" == *'['* ]] && block_unparsed
    PATHS+=("$current")
    token_index=$((token_index + 1))
    continue
  fi
  case "$current" in
    --) after_separator=1 ;;
    -a | --all) ALL_MODE=1 ;;
    -am | -ma) ALL_MODE=1; token_index=$((token_index + 1)) ;;
    -m | --message | -F | --file | -C | --reuse-message | -c | --reedit-message | --author | --date | --cleanup | --fixup | --squash | -t | --template | --trailer)
      ((token_index + 1 < token_count)) || block_unparsed
      # Checked here rather than at the top of the loop, because consuming the
      # value is exactly what stops it from being seen there.
      [[ "${TOKEN_EXPANSION[token_index + 1]-}" != split* ]] || block_unparsed
      token_index=$((token_index + 1))
      ;;
    --message=* | --file=* | --reuse-message=* | --reedit-message=* | --author=* | --date=* | --cleanup=* | --fixup=* | --squash=* | --template=* | --trailer=* | --untracked-files=* | --gpg-sign=*) ;;
    # -u and -S take an OPTIONAL ATTACHED value (-uall, -S<key-id>); git never
    # reads the next token as their value. Consuming one made the following -m
    # the "value" and its message a pathspec, so the candidate came out empty,
    # scanned clean, and the staged credential was committed anyway.
    -u | -u?* | --untracked-files | -S | -S?* | --gpg-sign | --no-gpg-sign) ;;
    # No-value flags that change neither what is committed nor where from.
    -v | --verbose | -q | --quiet | -z | --null | --short | --branch | --porcelain | --long | --dry-run | --status | --no-status) ;;
    # -e/--edit is deliberately absent: it opens $EDITOR, which has no TTY here,
    # so admitting it trades a millisecond refusal for a hung tool call.
    -s | --signoff | --no-signoff | -n | --no-verify | --verify | --amend | --no-edit | --reset-author | --allow-empty | --allow-empty-message | --no-post-rewrite | -o | --only) ;;
    -i | --include) block_unparsed ;;
    --pathspec-from-file | --pathspec-from-file=* | --pathspec-file-nul) block_unparsed ;;
    -*) block_unparsed ;;
    *)
      unsafe_value "$current" && block_unparsed
      [[ "$current" == *'*'* || "$current" == *'?'* || "$current" == *'['* ]] && block_unparsed
      PATHS+=("$current")
      ;;
  esac
  token_index=$((token_index + 1))
done
[[ -n "$ALL_MODE" && -n "${PATHS[*]-}" ]] && block_unparsed

# `${a[@]+"${a[@]}"}` not `"${a[@]}"`: under `set -u`, bash 3.2 — the version at
# /bin/bash on macOS — treats an empty array expansion as an unbound variable and
# aborts. With the `|| true` at the call sites that would swallow the abort and
# leave DIFF empty, silently turning the guard off on exactly the machines it targets.
gitq() { git ${REPO_ARGS[@]+"${REPO_ARGS[@]}"} "$@"; }
DIFF_SPEC=()
[[ -z "${PATHS[*]-}" ]] || DIFF_SPEC=(-- "${PATHS[@]}")

FILTER_CANDIDATE_FILE=""
FILTER_ATTR_FILE=""
FILTER_ATTR_PID=""

cleanup_filter_scan() {
  if [[ -n "$FILTER_ATTR_PID" ]]; then
    kill "$FILTER_ATTR_PID" 2>/dev/null || true
    wait "$FILTER_ATTR_PID" 2>/dev/null || true
    FILTER_ATTR_PID=""
  fi
  [[ -z "$FILTER_CANDIDATE_FILE" ]] || rm -f -- "$FILTER_CANDIDATE_FILE"
  [[ -z "$FILTER_ATTR_FILE" ]] || rm -f -- "$FILTER_ATTR_FILE"
}

# Invoked indirectly by the signal traps installed during the filter scan.
# shellcheck disable=SC2317,SC2329
terminate_filter_scan() {
  local signal_status="$1"
  trap '' HUP INT TERM
  cleanup_filter_scan
  trap - EXIT HUP INT TERM
  exit "$signal_status"
}

block_active_filters() {
  local candidate_path attr_path attr_name attr_value trailing_attr

  FILTER_CANDIDATE_FILE=$(mktemp "${TMPDIR:-/tmp}/cc-staged-secret-candidates.XXXXXX") || block_unparsed
  trap cleanup_filter_scan EXIT
  trap 'terminate_filter_scan 129' HUP
  trap 'terminate_filter_scan 130' INT
  trap 'terminate_filter_scan 143' TERM
  FILTER_ATTR_FILE=$(mktemp "${TMPDIR:-/tmp}/cc-staged-secret-attributes.XXXXXX") || block_unparsed

  gitq diff --no-ext-diff --no-textconv --cached --name-only -z ${DIFF_SPEC[@]+"${DIFF_SPEC[@]}"} >"$FILTER_CANDIDATE_FILE" 2>/dev/null || block_unparsed
  gitq ls-files -m -d -z ${DIFF_SPEC[@]+"${DIFF_SPEC[@]}"} >>"$FILTER_CANDIDATE_FILE" 2>/dev/null || block_unparsed

  # Spelled out rather than through gitq: backgrounding a function makes `$!` the
  # subshell's pid, so the kill and wait below would never reach git itself and
  # a terminated hook would leave the child running.
  git ${REPO_ARGS[@]+"${REPO_ARGS[@]}"} check-attr -z --stdin filter <"$FILTER_CANDIDATE_FILE" >"$FILTER_ATTR_FILE" 2>/dev/null &
  FILTER_ATTR_PID=$!
  if wait "$FILTER_ATTR_PID"; then
    FILTER_ATTR_PID=""
  else
    FILTER_ATTR_PID=""
    block_unparsed
  fi

  exec 4<"$FILTER_CANDIDATE_FILE"
  exec 3<"$FILTER_ATTR_FILE"
  while IFS= read -r -d '' candidate_path <&4; do
    if ! IFS= read -r -d '' attr_path <&3 ||
      ! IFS= read -r -d '' attr_name <&3 ||
      ! IFS= read -r -d '' attr_value <&3; then
      block_unparsed
    fi
    if [[ "$attr_path" != "$candidate_path" || "$attr_name" != "filter" ]]; then
      block_unparsed
    fi
    if [[ "$attr_value" != "unspecified" && "$attr_value" != "unset" && -n "$attr_value" ]]; then
      echo "Blocked: this commit form would inspect working-tree content through an active clean filter. Stage reviewed content without the filter before committing." >&2
      exit 2
    fi
  done
  trailing_attr=""
  if IFS= read -r -d '' trailing_attr <&3 || [[ -n "$trailing_attr" ]]; then
    block_unparsed
  fi
  exec 3<&-
  exec 4<&-

  cleanup_filter_scan
  FILTER_CANDIDATE_FILE=""
  FILTER_ATTR_FILE=""
  trap - EXIT HUP INT TERM
}

# A pathspec or `-a` commit records working-tree content, so it is diffed against
# HEAD and has to clear the clean-filter check first. Everything else — including
# either of those in a repository with no HEAD yet — is the staged diff.
if [[ -n "${PATHS[*]-}" || -n "$ALL_MODE" ]] && gitq rev-parse --verify HEAD >/dev/null 2>&1; then
  block_active_filters
  REF=HEAD
else
  REF=--cached
fi
DIFF=$(gitq diff --no-ext-diff --no-textconv "$REF" ${DIFF_SPEC[@]+"${DIFF_SPEC[@]}"} 2>/dev/null || true)
[[ -n "$DIFF" ]] || exit 0

# Added lines only — an existing secret being deleted must not block its removal.
ADDED=$(printf '%s\n' "$DIFF" | grep -E '^\+' | grep -Ev '^\+\+\+' || true)
[[ -n "$ADDED" ]] || exit 0

# Each entry is "<label>|<extended regex>".
PATTERNS=(
  'npm auth token|_authToken[[:space:]]*=[[:space:]]*[^[:space:]$"'"'"']{16,}'
  'GitHub token|gh[pousr]_[A-Za-z0-9]{36,}'
  # sk- needs a left boundary: "live-task-status-transitioning" contains
  # "sk-status-transitioning", which clears the 20-char floor.
  'OpenAI-style key|(^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}'
  'Anthropic key|(^|[^A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-]{20,}'
  'AWS access key id|AKIA[0-9A-Z]{16}'
  'Slack token|xox[baprs]-[A-Za-z0-9-]{10,}'
  'Google API key|AIza[A-Za-z0-9_-]{35}'
  'private key block|-----BEGIN[A-Z ]*PRIVATE KEY-----'
  'PyPI token|pypi-AgEIcHlwaS5vcmc[A-Za-z0-9_-]{10,}'
)

HITS=""
for entry in "${PATTERNS[@]}"; do
  label="${entry%%|*}"
  regex="${entry#*|}"
  # -e is required: a pattern starting with `-` is otherwise read as an option.
  # sed, not grep -m1 or head: either would exit at the first match, and a
  # printf still writing a large diff would take SIGPIPE under pipefail. sed
  # reads to the end and keeps the first match only.
  match=$(printf '%s\n' "$ADDED" | grep -Eo -e "$regex" | sed -n '1p' || true)
  [[ -n "$match" ]] || continue
  # Show enough to identify the line, never the whole value.
  HITS="${HITS}  - ${label}: ${match:0:12}…"$'\n'
done

[[ -n "$HITS" ]] || exit 0

printf 'Blocked: the staged diff contains what looks like a live credential.\n%s\nUnstage it, move the value to the environment or the keychain, and rotate it if it was ever written to disk. If this is a fixture or a documented example, set CC_GUARD_DISABLE_STAGED_SECRET=1 for this one command.\n' "$HITS" >&2
exit 2
