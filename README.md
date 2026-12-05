# cc-agents-kit

[![ci](https://github.com/AndrewDongminYoo/cc-agents-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/AndrewDongminYoo/cc-agents-kit/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/AndrewDongminYoo/cc-agents-kit)](https://github.com/AndrewDongminYoo/cc-agents-kit/releases/latest)
[![licence](https://img.shields.io/github/license/AndrewDongminYoo/cc-agents-kit)](#licence)
[![catalogue](https://img.shields.io/badge/catalogue-skills.donminzzi.kr-informational)](https://skills.donminzzi.kr/)

A Claude Code plugin marketplace for the mistakes an agent repeats: a command that should never run, a compaction that drops what mattered, and the work left between "the code works" and "it is pushed".
Each plugin is scoped to one pain, so you install the part you want and nothing else.
The [catalogue site](https://skills.donminzzi.kr/) walks through every tool with an example, in English and Korean.

Before installing, ask your AI whether these plugins fit your coding-agent harness: [Review in Claude](https://claude.ai/new?q=Read%20https%3A%2F%2Fraw.githubusercontent.com%2FAndrewDongminYoo%2Fcc-agents-kit%2Fmain%2FREADME.md%20and%20the%20linked%20plugin%20sources.%20Evaluate%20whether%20any%20cc-agents-kit%20plugins%20are%20worth%20adopting%20in%20my%20coding-agent%20harness.%20Ask%20which%20harness%20I%20use%20if%20unknown.%20Compare%20benefits%2C%20overlap%20with%20my%20existing%20setup%2C%20prerequisites%2C%20permissions%2C%20and%20limitations.%20Distinguish%20Claude%20Code-specific%20hooks%20and%20mods%20from%20guidance%20that%20could%20be%20adapted%20to%20other%20harnesses%3B%20do%20not%20assume%20Codex%20compatibility.%20Cite%20source%20paths%2C%20recommend%20the%20smallest%20useful%20selection%20or%20no%20installation%2C%20and%20keep%20the%20review%20read-only.%20Do%20not%20install%20anything%20or%20change%20configuration%20without%20my%20explicit%20approval.) · [Review in ChatGPT](https://chatgpt.com/?hints=search&q=Read%20https%3A%2F%2Fraw.githubusercontent.com%2FAndrewDongminYoo%2Fcc-agents-kit%2Fmain%2FREADME.md%20and%20the%20linked%20plugin%20sources.%20Evaluate%20whether%20any%20cc-agents-kit%20plugins%20are%20worth%20adopting%20in%20my%20coding-agent%20harness.%20Ask%20which%20harness%20I%20use%20if%20unknown.%20Compare%20benefits%2C%20overlap%20with%20my%20existing%20setup%2C%20prerequisites%2C%20permissions%2C%20and%20limitations.%20Distinguish%20Claude%20Code-specific%20hooks%20and%20mods%20from%20guidance%20that%20could%20be%20adapted%20to%20other%20harnesses%3B%20do%20not%20assume%20Codex%20compatibility.%20Cite%20source%20paths%2C%20recommend%20the%20smallest%20useful%20selection%20or%20no%20installation%2C%20and%20keep%20the%20review%20read-only.%20Do%20not%20install%20anything%20or%20change%20configuration%20without%20my%20explicit%20approval.).
The links prefill a source-based review request covering existing overlap, prerequisites, permissions, and Claude Code-specific behavior.
Describe your current setup in the new chat; installation and configuration changes require your approval.

| When this keeps happening                                                                 | Install                               | Ships              |
| ----------------------------------------------------------------------------------------- | ------------------------------------- | ------------------ |
| The agent runs a command that should never have run, or reads a file it should not have.  | [`guard-hooks`](#guard-hooks)         | 9 hooks            |
| Every new session starts by re-explaining the work, and a compaction drops what mattered. | [`context-handoff`](#context-handoff) | 6 skills · 2 hooks |
| The code works, but commits, CI, and lint findings still take work.                       | [`repo-gate`](#repo-gate)             | 6 skills           |
| Advisor turns make the harness read the context as about twice as full and compact early. | [`context-meter`](#context-meter)     | 1 mod              |
| You want to look at the files the agent just touched, on a Mac.                           | [`quick-look`](#quick-look)           | 1 mod              |
| Replies drift into English although `language` names another language (temporary).        | [`reply-language`](#reply-language)   | 3 hooks            |

## See it run

The first recording quotes the guard's message from `docs/demo.sh`, and CI checks that quote against what the hook prints.
The other two run the hook scripts while they record, and CI replays each one and fails when its text no longer matches the recording.

A search that silently returns the wrong answer under zsh, then the same search blocked before it runs (`zsh-quoting-guard`):

![A search that silently returns the wrong answer, then the same search blocked before it runs](docs/guard-hooks.gif)

Three tool calls blocked before they run, and the template file the same guard leaves readable (`dangerous-command-guard`, `secrets-path-guard`):

![A recursive delete of the home directory, a download piped into a shell, and a read of a dotenv file, each blocked; the dotenv template allowed](docs/guard-blocks.gif)

The sections a compaction summary is asked for, and the line that points the next turn at the full transcript (`compaction-brief`, `post-compact-retrieval`):

![The compaction brief's FIXED and RECAP section headings, then the post-compaction line naming the transcript file](docs/compaction-brief.gif)

To record one again, run `bash docs/demo.sh` for the first, or `bash docs/demo-<name>.sh` for the others (`brew install asciinema agg jq`; without `jq` the hooks fail open and a recording would show blocked calls as allowed).

## Install

```bash
/plugin marketplace add AndrewDongminYoo/cc-agents-kit
/plugin install guard-hooks@cc-agents-kit
```

Upgrading needs `claude plugin update guard-hooks@cc-agents-kit` — the marketplace suffix is required, and installing again is a no-op that reports success.
Refreshing the marketplace alone is not enough: the cache keeps one directory per version, and the runtime loads the version recorded at install time, so `claude plugin details` can report the new version while the old one is still what fires.
Hooks are read when a session starts, so restart any session that is already open.

## guard-hooks

### Why the zsh quoting guard exists

Two shell mistakes recur across agent sessions, and both fail _silently_ rather than with an error you would notice.

**A backtick inside a double-quoted commit or PR message.**
zsh runs it as command substitution, so the backticked word is deleted from the message before git ever sees it — and the `command not found` scrolls past in the commit output.

```bash
git commit -m "fix: cancel `players` subscription"
# committed message: "fix: cancel  subscription"   ← the word is gone
```

**An unquoted glob in an option value.**
zsh expands it against the current directory before the tool is ever invoked, so what the tool receives depends on what happens to sit next to you.
Which of three outcomes you get is decided by the count of matches in the working directory, and only one of them is loud enough to notice on its own:

```bash
grep -rn "AudioPool" lib/ --include=*.dart
# no .dart in the CWD → zsh: no matches found   ← the command never ran, and
#                                                 empty output reads as "no hits"

find . -name *.md
# several .md in the CWD → find: CLAUDE.md: unknown primary or operator, exit 1

find . -name *.md
# exactly one .md in the CWD → ./README.md, exit 0   ← the dangerous one: it ran
#   as `find . -name README.md`, so every nested .md is missing and nothing said so
```

The middle case is loud. The other two are not: a zero-match abort leaves empty output that reads as _found nothing_ rather than _never ran_, and a single match returns a short, plausible, wrong answer with a success exit code.

Neither produces a wrong-looking result, which is what makes them expensive.
The guard blocks both shapes before the command runs.

### Why you should trust it in your shell

A hook bundle runs on every tool call, so "it has tests" is not worth much on its own.
These are the three properties that matter, and each is pinned by a case that fails when the property is removed:

- **A passing suite is not taken as evidence.** Delete the logic a regression covers — `exit 2` → `exit 0`, `-ot` → `-nt`, drop the reporting line — and confirm that regression fails. Mutants are parse-checked first, because `bash` exits `2` on a syntax error and an unparseable mutant would otherwise produce a vacuous pass.
- **Guards fail open, never closed.** Empty, malformed, or key-less input exits `0` silently. A broken guard degrades to no guard, and never to a blocked tool call.
- **The four `PostToolUse` hooks cannot block you.** Three only attach a warning; the fourth rewrites a Bash result to mask a credential-shaped value, and says so in the transcript. Every hook also has its own kill switch, and a disabled hook still drains its input, so turning one off cannot itself break a large `Write`.

Nothing here is a sandbox — see [Known limits](#known-limits) for what these guards do not stop.

### The nine hooks

Each hook is a standalone bash script reading the hook JSON on stdin.
The five `PreToolUse` guards exit `2` to block; the four `PostToolUse` hooks never block — three attach a warning to the transcript, one rewrites the tool result.

| Hook                          | Event / matcher                                                             | Blocks? | Disable with                            |
| ----------------------------- | --------------------------------------------------------------------------- | ------- | --------------------------------------- |
| `dangerous-command-guard.sh`  | PreToolUse · `Bash`                                                         | yes     | `CC_GUARD_DISABLE_DANGEROUS_COMMAND=1`  |
| `zsh-quoting-guard.sh`        | PreToolUse · `Bash`                                                         | yes     | `CC_GUARD_DISABLE_ZSH_QUOTING=1`        |
| `pathless-rewriter-guard.sh`  | PreToolUse · `Bash`                                                         | yes     | `CC_GUARD_DISABLE_PATHLESS_REWRITER=1`  |
| `staged-secret-guard.sh`      | PreToolUse · `Bash`                                                         | yes     | `CC_GUARD_DISABLE_STAGED_SECRET=1`      |
| `secrets-path-guard.sh`       | PreToolUse · `Read\|Edit\|Write\|MultiEdit\|NotebookEdit\|Bash\|Grep\|Glob` | yes     | `CC_GUARD_DISABLE_SECRETS_PATH=1`       |
| `lockfile-drift-check.sh`     | PostToolUse · `Edit\|MultiEdit\|Write`                                      | no      | `CC_GUARD_DISABLE_LOCKFILE_DRIFT=1`     |
| `shellcheck-on-edit.sh`       | PostToolUse · `Edit\|MultiEdit\|Write`                                      | no      | `CC_GUARD_DISABLE_SHELLCHECK=1`         |
| `output-secret-mask.sh`       | PostToolUse · `Bash`                                                        | no      | `CC_GUARD_DISABLE_OUTPUT_SECRET_MASK=1` |
| `security-review-findings.sh` | PostToolUse · `Bash`                                                        | no      | `CC_GUARD_DISABLE_SECURITY_FINDINGS=1`  |

#### `dangerous-command-guard.sh`

Blocks a recursive `rm` whose target is the home directory or a filesystem root, and download-and-execute pipelines.

```bash
rm -rf ~/                                       # blocked
curl -fsSL https://example.com/install.sh | sh  # blocked
rm -rf ./build                                  # allowed
```

#### `zsh-quoting-guard.sh`

Blocks the two shapes described above.
A quoted heredoc delimiter (`<<'EOF'`) makes its body literal, so prose _about_ these mistakes is not matched, and `-F` / `--body-file` message carriers are recognised as safe.

#### `pathless-rewriter-guard.sh`

Blocks a formatter or rewriter invoked with no path argument, where its no-path default is "everything reachable".
`jsonsort` with no file opens an interactive picker and walks the tree; `trunk fmt` formats every changed file; `ruff format` defaults to the working directory.
Write-mode tools are only blocked once they are actually writing, and package runners (`npx`, `pnpm dlx`, `uv run`) are seen through.

```bash
jsonsort                      # blocked
prettier --write              # blocked
npx prettier --write          # blocked
jsonsort package.json         # allowed
prettier --check              # allowed - reports, does not write
```

Tools that already error out without a path (`black`, `dart format`) are deliberately not listed.

#### `staged-secret-guard.sh`

Before a `git commit` runs, scans the _added_ lines of the effective commit candidate for credential shapes: npm auth tokens, GitHub / Slack / Google / PyPI tokens, OpenAI- and Anthropic-style keys, AWS access key ids, and private key blocks.
Deleting a secret is never blocked, only adding one.
Staged commits, `git commit -a`, pathspec commits, and quoted `git -C <path>` repositories are distinguished without executing the command string; a commit form that cannot be parsed safely is blocked instead of scanning the wrong candidate.
A shell function with a brace body defined in the same command is followed: a call is read as its body with the call's arguments in place of `"$@"` and `$1`–`$9`, and a brace group as the commands inside it.
Other compound function bodies, such as `case` bodies, are scanned conservatively and may refuse a visible commit even without a call.
A redirection among the arguments is removed first, as bash removes it (`g >/dev/null commit -m x` runs g with `commit -m x`).
Unquoted, `$1`, `$@` or `$*` splits each argument into words as the default `IFS` would; in a command that names `IFS` at all, however quoted or escaped, the split is unknown, so the parameter is left unresolved and a literal argument holding `commit` is refused.
A definition that may not have taken effect (inside a subshell, a brace group, a branch or a loop; joined by `&&`, `||`, `|` or `&`; after a heredoc has opened; or since removed by `unset`, where an expanded name may be any function's) does not hide the one before it: the call is read as both.
Where the arguments cannot be placed (`shift`, `set`, a function defined inside the body, a word before them that can split) they are left unresolved, and the parse refuses what it then cannot identify; a recursion stops being read 8 deep, where every level above has been, and past 4096 added tokens a call is no longer read either; either way it is refused if its words say `commit`, and past the token budget also if anything it can reach, function by function, names `git` or `commit`.
When the program name itself is a variable or a command substitution (`$g commit`, `$(command -v git) commit`) there is no candidate to scan, so the command is refused if `commit` stands where git reads its subcommand, counting the word after one of git's own options that take a separate value as that value (`$g --git-dir .git commit`).
A variable that the same command visibly assigns a value holding a `git`, `/git` or `commit` word (`C='git commit'; $C -m x`, `G=git; "$G" -c alias.ci=commit ci`, `X='-Sgit commit' env -S '${X} -m x'`) is refused wherever it is expanded as the program or in an `env -S` string whose program the hook cannot read, from any `NAME=` word in the command, `export`, `declare`, `local` and an array's words included.
A double-quoted program word is one word, so there only a `git` or `/git` value counts, and only when the word could still end in `git` (`"$G/bin/tool"` passes).
The value is not evaluated, so some commands that run no commit are refused too: a read-only git (`G=git; $G log`), an unquoted path under a directory named `git` (`ROOT=~/src/git; $ROOT/configure`), and a program that is not git whose value holds a `commit` word (`CZ='cz commit'; $CZ`).

This is the commit-time counterpart to `secrets-path-guard.sh`, which blocks _reading_ secret files - a value still reaches a diff by being typed, pasted, or written by a generator.
High-confidence patterns only: a guard that cries wolf gets switched off.
It is not a replacement for entropy-based scanning; run trufflehog or gitleaks in CI as well.

#### `secrets-path-guard.sh`

Blocks any tool call whose `file_path`, `command`, or `path` names a live secrets file — dotenv files and their variants, plus `~/.zprofile.secrets`.
Template variants stay readable for key names and documentation. Never copy real values into chat or another file to get around a refusal.

A user can designate exact development dotenv paths with the default-off `CC_GUARD_DEV_ENV_PATHS` JSON array.
Only in auto mode, recognized references to those paths leave the decision to normal permissions and auto evaluation; the hook never emits `allow` or `ask`.
The agent can read the selected values and use ordinary absolute-path `source` commands, or a relative path in a `source` that starts the command.
A lone `env-keys <dotenv file>...` command, from the plugin's `bin/`, lists key names without values in any mode and needs no designation.
Unregistered dotenv paths and Keychain protection remain unchanged, and other deny rules still apply.
See [the development-access contract and tradeoffs](docs/environment-access.md).

The hook checks a `Bash` command in two stages.
The first stage reads the whole command for `.env` tokens, as 0.4.0 did, and runs before the second, so its refusal never waits on the second stage.
The second stage splits the command into words to find a recursive search; if it stops at one of its limits, or the harness kills the hook at its 5 s timeout, only the recursive-search check is lost, never the `.env` token check.

A grep exclusion value of exactly `.env*` names no file to read, so the first stage skips it in any command of up to 64 KiB, recursive or not, when it is attached and its `*` is quoted: `--exclude='.env*'`, `--exclude=".env*"`, `--exclude=.env'*'`, `--exclude=.env"*"` or `--exclude=.env\*`, each ending at a word boundary.
The attached value keeps its `--exclude=` prefix through any later shell parse (`eval`, `sh -c`, a `--` before it), so the shell never expands it to a dotenv file; a deliberate text transform that cuts the prefix off is in the same class as `cat .e?v`, which 0.4.0 already let through.
The quoted two-word forms `--exclude '.env*'` and `--exclude ".env*"` lose their quotes to a second parse (`eval`, `sh -c`, unquoted `$(…)` output), which then expands `.env*` into dotenv files, and after `--` the value is a file operand.
So the first stage skips a two-word value only in a `grep`, `egrep` or `fgrep` command of up to 4 KiB that it reads from the start of the command: plain words, complete `'…'` strings and `"…"` strings without `$`, a backtick or a backslash, a program word that is grep itself, and no `--` before the value.
`cd src && grep -rn "API KEY" --exclude '.env*' .` passes; `eval grep -r KEY . --exclude '.env*'`, `cat -- --exclude '.env*'` and `grep -r "$K" --exclude '.env*' .` are refused, and the refusal points at the attached form.
In a command over 64 KiB the value is refused as a `.env` token, as in 0.4.0, because stepping past each exclusion there costs time that grows with the square of the command's length; the 4 KiB limit for the two-word form has the same cause, since each grep command found reads the command again from its start.
The unquoted forms `--exclude .env*` and `--exclude=.env*` are blocked, and the refusal names the quoted forms: the shell expands an unquoted `*` against the file names in the working directory before grep starts, so `--exclude .env*` becomes `--exclude .env .env.local` and `.env.local` a searched file, and `--exclude=.env*` becomes `--exclude=.envjunk` when a file of that name exists, which a checked-out repository can carry.
Any other spelling of the value (`--exclude=$'.env*'`, `'--exclude=.env*'`, `--exclude=.env*x`, a redirection between `--exclude` and its value) stays a `.env` token, and every other dotenv token in the same command is still blocked.
The second stage applies the same rule to every exclusion it reads: an exclusion whose word holds a `*` outside quotes does not count, so `--exclude=.e"nv"*`, which holds no `.env` token for the first stage, is blocked as a recursive search without an exclusion.

A recursive search names no dotenv file and can still print one, so a `Bash` command that runs one is blocked unless it excludes dotenv files.
A `grep`, `egrep` or `fgrep` with `-r`, `-R`, `--recursive`, `--dereference-recursive` or `-d recurse` (bundled forms such as `-rn` and `-Rli` included) must exclude dotenv files, and the check follows grep's order rule: the last `--include` or `--exclude` that matches a file decides.
grep accepts any unambiguous prefix of a long option, so `--recurs`, `--dir=recurse` and GNU grep's `--incl='*'` count as the full option; an abbreviated `--exclude` is ambiguous to grep and is never accepted as an exclusion.
A long option that GNU grep 3.11 or macOS grep requires a value for, written whole or as a prefix either grep resolves to it (`--group-separator`, `--g`, `--la`, `--exclude-`), takes the next word as that value, so `--label --exclude='.env*'` excludes nothing; `--context` takes a value only when attached with `=`, because macOS grep reads it that way, and `--binary` is an option of its own, not `--binary-files`.
An `--include` is safe only when its glob is `*.<ext>` and `<ext>` is not on the hook's fixed list of common dotenv suffixes (`dotenv_ext` in the script): `--include=*.ts` is safe, while `--include=*` and `--include=*.local` are not.
So an accepted `--exclude` of `.env*` passes unless a later unsafe `--include` follows it, and safe includes with no unsafe one pass on their own: `--include='*' --exclude='.env*'` and `--include='*.ts'` pass, while `--exclude='.env*' --include='*'` is blocked.
`rg` skips hidden files by default, but it reads a hidden file that a positive glob or a selected type matches, so it is blocked with `--hidden`, `-.`, or `-uu` and higher (`-uuH`, `-u -u` and `-.n` included), with a `-g`, `--glob` or `--iglob` whose last path component can match a dotenv name (`-g '*'`, `-g '*.local'`, `-g 'src/**'`), or with a selected type that lists one (`-t sh` and `-t all`, because the built-in `sh` type lists `.env`, or `-t x` with a `--type-add` that gives `x` such a glob, in either order); a `--type-add` alone only defines a type and selects nothing, so `rg --type-add 'x:*' KEY .` passes.
As in ripgrep, the last of `--hidden`, `-.`, the second `-u` and `--no-hidden` decides whether hidden files are read, so `rg --hidden --no-hidden` and `rg -uu --no-hidden` pass while `rg --no-hidden -uu` is blocked.
Such an `rg` then needs `-g '!.env*'` or `--glob='!.env*'` with no later glob that can match a dotenv name, because ripgrep lets a later glob override an earlier one (`-g '*'` after it re-includes dotenv files; `-g '*.ts'`, `-g 'src/**/*.ts'` and `-g '!*.md'` do not); a glob exclusion overrides a type whatever their order.
Its `*` must be quoted too (`-g '!.env*'`, `-g"!.env*"`, `--glob='!.env*'`, `--iglob '!.env*'`, `-g!.env\*`): an unquoted `-g!.env*`, `-g !.env*` or `--glob=!.env*` is expanded against file names before rg starts, so a file named `-g!.envjunk` replaces it, and it counts as no exclusion, for the `--ignore-file` last-glob rule as well.
Every option that ripgrep 15.2.0 gives a value (`-m`, `-j`, `--hostname-bin`, `--hyperlink-format`, `--dfa-size-limit` and the rest) takes the next word as that value, so in `rg --hidden --hostname-bin -g '!.env*' KEY .` the `-g` is the value and `!.env*` a path, and the search is blocked.
An `rg` that names `--ignore-file` (`--ignore-file x` or `--ignore-file=x`) is blocked on the same terms whatever else it says, because an ignore file can whitelist `!.env` and the hook does not read the file; it passes only when `-g '!.env*'` is its last glob, so `-g '!.env*' -g '*.ts'` is blocked, because `*.ts` matches a `.env.production.ts`.
An `rg --files` passes whatever its hidden, glob, type or ignore-file options, because it prints the paths rg would search and reads no file, so `rg --files --hidden .` lists a `.env` by name without printing what it holds.
A `-c`, `--count`, `--count-matches`, `-l`, `--files-with-matches`, `--files-without-match` or `--json` anywhere in that `rg` turns the listing back into a search, as ripgrep 15.2.0 does when one comes after `--files`, so the checks above apply; the hook does not read their order, so `rg -c --files`, a listing in ripgrep, is checked as a search.
The check finds the program after assignments (`NAME=value`, `NAME+=value`, `NAME[subscript]=value` and `NAME[subscript]+=value`), redirections (`2>/dev/null`, `2>&1`, `> out.txt`), the prefixes `command`, `builtin`, `env`, `exec`, `nohup`, `time`, `xargs`, `sudo`, `nice` and `timeout` (the external ones also by path, such as `/usr/bin/env`, and as Homebrew's g-prefixed GNU tools `genv`, `gnohup`, `gtime`, `gxargs`, `gnice` and `gtimeout`) with their options, and the shell words `!`, `{`, `if`, `then`, `elif`, `else`, `while`, `until` and `do`, in every segment that `;`, `&&`, `||`, `|`, `&`, a subshell parenthesis or a newline separates.
A prefix option reads as that program parses it: each option that the macOS or GNU version, bash's `exec` or sudo gives a value (`exec -a name`, `env -u NAME`, `nice -n 5`, `sudo -u root`, `sudo -U user`, `xargs -J %`, `time -o file` and the rest) skips its value as the next word or as the rest of a short-option cluster (`sudo -nu root`, `exec -afake`), a long option takes its value after `=` or as the next word under any unambiguous prefix (`sudo --us root`), an optional value is read only when attached (GNU `xargs --max-lines`, `--replace`, `--eof`, `-i`, `-e`, `-l`), and `timeout` also skips its duration.
A program or prefix name that bash looks up on `PATH` matches in any case, because the default APFS volume is case-insensitive and runs `GREP` or `/usr/bin/GREP` as `grep`: `grep`, `egrep`, `fgrep`, `rg`, `env`, `nohup`, `xargs`, `sudo`, `nice`, `timeout` and their path and g-prefixed forms, plus `command` and `time`, which macOS also ships as `/usr/bin/command` and `/usr/bin/time`, so `COMMAND`, `TIME` and `/usr/bin/command` run.
`exec` and `builtin` have no executable, so `EXEC` is not found, and the shell words are keywords only in lower case, so those match only as written; option letters keep their case too (`-E` is not `-e`, `-U` is not `-u`).
On a case-sensitive volume an upper-case `GREP -r` is refused although it would not run.
`env -S` (`--split-string`) builds the command it runs from a string, so a `grep` or `rg` word in that string or after it, in any case, is refused, recursive or not.
The shell removes a redirection and its target from the argument list wherever they stand, so the check does too: in `grep -r KEY . > --include=*.ts` the `--include=*.ts` names the output file, not an option, and the search is blocked, while a quoted `'>'` stays an ordinary word.
An unquoted `<`, `>` or `&>` ends the word before it, as in the shell, so `grep</dev/null -r KEY .` and `grep&>/dev/null -r KEY .` are read as `grep` with a redirection and are blocked; only an fd number or `{name}` directly before the operator (`2>&1`, `{fd}>out`) stays part of the redirection.
It reads the command inside an unquoted `$(…)`, `<(…)`, `>(…)` or backtick substitution as segments of its own, and the options on either side of a substitution still count for the command around it, so `grep $(printf KEY) -r .` is blocked.
It does not read a quoted string as a command, nor a comment, which runs from a `#` that starts a word to the end of the line, so an `--exclude` inside a comment does not count.
It reads a word as the shell passes it: `$'…'` ANSI-C quoting is decoded and the `$` of `$"…"` is dropped, so `grep $'-r' KEY .` and `rg $'--hidden' KEY .` are blocked, and a backslash in an `rg` glob escapes the next character, as in ripgrep, so `-g '\.*'` counts as a glob that can match a dotenv name.
It skips the body of a heredoc whose delimiter is quoted (`<<'EOF'`, `<<"EOF"`, `<<\EOF`), unless `sh`, `bash`, `zsh`, `dash`, `ksh` or `ssh`, in any case, appears on the same line.
Both stages run after the development-path policy, which leaves the whole command to the harness as before; see Known limits.

```bash
cat .env           # blocked
cat .env.example   # allowed
grep -rn API_KEY src                     # blocked
grep -rn API_KEY src --exclude='.env*'   # allowed
rg --hidden API_KEY                      # blocked
rg --hidden -g '!.env*' API_KEY          # allowed
```

#### `lockfile-drift-check.sh`

After a dependency manifest is edited, warns when the sibling lockfile is now older than the manifest, so it gets regenerated with the CI-equivalent command before commit.
Ecosystem-agnostic: `package.json`, `pubspec.yaml`, `Cargo.toml`, `pyproject.toml`, `Gemfile`, `Podfile`, `composer.json`.

#### `shellcheck-on-edit.sh`

After a `.sh` / `.bash` file is edited, runs `shellcheck` and attaches its findings to the transcript.
Silently does nothing when `shellcheck` is not installed.

#### `output-secret-mask.sh`

After a `Bash` command finishes, scans its stdout and stderr with gitleaks' default rules and replaces every credential-shaped value with `[REDACTED]` before the model sees the result, through `hookSpecificOutput.updatedToolOutput`.
A `cat` of a config file, a `printenv`, or a verbose CLI that echoes its token would otherwise leave the live value in the transcript for the rest of the session and in the session log on disk.
The transcript also gets a one-line note saying how many values were masked, so the agent treats `[REDACTED]` as deliberate rather than as missing data.

This is the output-side counterpart to `secrets-path-guard.sh` (which blocks _reading_ secret files) and `staged-secret-guard.sh` (which blocks _committing_ them): a value that arrives through a command the other two allow is still caught on its way into the context.
Silently does nothing when `gitleaks` is not installed, when the output is over 2 MB, or when the tool result is not the stdout/stderr object shape.
Measured on an Apple Silicon Mac: about 30 ms per Bash call, including the gitleaks scan.

#### `security-review-findings.sh`

After a `git commit`, surfaces any finding that Claude Code's automatic security-review subsessions produced for this session's project in the last two days.
When the harness reviews an edit, it does so in a background session stored beside the session that made the edit (its first prompt is `Review this change for security vulnerabilities.`); those sessions commit nothing and modify nothing, so a finding they produce otherwise reaches no one.
Measured over seven weeks on one machine, 448 such sessions ran, 437 of 450 verdicts were empty, and the 12 unique findings in the rest — a prompt-injection path in a workflow, a secret-exposure regression in `settings.json`, an account-separation bypass — had never been surfaced anywhere a session could read them.
Not every edit gets a review — the same machine went a whole session of dozens of edits with none — so the hook is often silent.

Warns only, never blocks: the findings describe work that is already committed or already discarded, and some are false positives.
It runs after the commit rather than before because `PreToolUse` has no `additionalContext` channel; for findings about already-committed work the timing costs nothing.
The lookup is keyed by the cwd the hook input reports, the way Claude Code keys its `projects/` directories; the hook reads no `-C`, `cd`, or `--git-dir` out of the command, because the findings belong to the session's work, wherever the commit lands.
Each finding prints its path, category, severity and confidence.
`security-review-findings.sh --print [--full] [dir]` runs the same lookup from a terminal (on the physical path, the way Claude Code keys it) and prints plain text, so a git pre-commit action can call it too.
Reads `$CLAUDE_CONFIG_DIR/projects/` (default `~/.claude/projects/`) and silently does nothing when that directory, the session's slug, or `jq` is absent.
A report longer than 200 lines is cut with a pointer to `--print --full`; plain `--print` is cut the same way, because a pre-commit action runs it before every terminal commit.
The same report is shown once per session: the hook keeps the last report under `$TMPDIR/cc-guard-security-findings/<session_id>.last` and stays silent on the next commit until the findings change, so splitting a session's work into several commits does not inject the identical text after each one.
The commit recognizer covers the shapes Claude Code's own Bash calls produce — `git … commit` behind git's global options, an assignment or `env` prefix, a subshell, an operator chain, a heredoc-fed message — and is deliberately not extended to every shape a shell accepts: the hook warns only, and a commit it does not recognise costs nothing but a warning that the next recognised commit delivers.

### Turning hooks off

Every hook honours its own environment variable from the table above.
A disabled hook still drains its input and exits `0` silently, so nothing else in the chain changes.
Set the variable wherever Claude Code inherits your environment — for a single session:

```bash
CC_GUARD_DISABLE_ZSH_QUOTING=1 claude
```

Or persist it by exporting it from your shell profile:

```bash
export CC_GUARD_DISABLE_ZSH_QUOTING=1
```

To turn the whole bundle off, use `/plugin` and disable `guard-hooks`.

### Requirements

- **`jq`** — a hard prerequisite. Every hook parses its input with `jq`, and each one fails _open_ when `jq` is missing: the guards stop guarding silently rather than erroring. Confirm with `jq --version` after installing.
- **`bash`** — the hooks are invoked as `bash <script>` regardless of your interactive shell, and are written against macOS's system `/bin/bash` 3.2, the oldest bash they need to parse under. Verified on macOS (`GNU bash 3.2.57`, darwin arm64) and on Linux, where CI runs shellcheck and the full suite on `ubuntu-latest` for every push to `main` and every pull request.
- **`git`** — only `staged-secret-guard.sh` uses it, to read the effective commit candidate; outside a repository the hook exits `0`.
- **`shellcheck`** — optional; only `shellcheck-on-edit.sh` uses it, and that hook no-ops without it.
- **`gitleaks`** (8.x) — optional; only `output-secret-mask.sh` uses it (`brew install gitleaks`), and that hook no-ops without it.
- **`python3` (3.9+)** — tests. The optional development-path matcher requires protected `/usr/bin/python3` in isolated mode; it never falls back to a project runtime from `PATH`. Without it, the existing secret-path denial remains.

The guards target _zsh_ command strings because that is the shell Claude Code runs commands under on macOS.
Nothing in the hooks themselves is zsh-specific to execute.

### Known limits

These are guardrails against an accidental slip, not a sandbox.
They match patterns in the tool input, so deliberate multi-step obfuscation (symlinks, variable indirection, base64) bypasses them, and the harness's own permission layer remains the enforcement boundary.

- **Prose can still match.** Mentioning an unregistered protected path in Bash can be denied. Report the false positive and ask the user to review the exact development path; do not disguise a path, split forbidden access across calls, or switch tools to defeat a refusal.
- **`secrets-path-guard` recognises only a `grep` family or `rg` command it can see.** `git grep`, `find -exec grep`, `ag`, `ack`, `rgrep`, a search inside a double-quoted string (`"$(grep -r …)"`; an unquoted `$(…)` or backtick substitution is checked), a prefix the hook does not list (`stdbuf -o0 grep -r`), a program word that `env -S` builds from a `${VAR}` reference, a program name that a substitution produces (`` `which grep` -r ``), a shell alias or function, a hidden-file, glob or type setting that an rg config file supplies through `RIPGREP_CONFIG_PATH`, and the built-in `Grep` tool all pass. An unquoted heredoc body (`<<EOF`) and a quoted one on a line that names a shell are read as commands, so a `grep -r` line inside one can be refused.
- **`secrets-path-guard` does not check a recursive search in every command.** A command over 64 KiB is checked for `.env` tokens only, and one that needs more than 4,000 tokenizer passes, nests substitutions more than 16 deep, or opens more than 256 of them is checked for a recursive search only up to that point, because bash 3.2 spends tens of microseconds per pass, walks its list arrays on every indexed read, and the hook fails open at its 5 s timeout; on the macOS CI runner a pass took about 0.4 ms (8,000 passes in 3.2-3.4 s), so 4,000 keeps the densest command near 1.6 s. The `.env` token check has already read the whole command by then, so these limits, or a timeout in the tokenizer, cost only the recursive-search check. A `case` pattern's `)` inside `$(…)` ends the substitution early, so the rest of it is read as part of the command around it. Safe `*.<ext>` includes count as excluding dotenv files whatever option comes first, as macOS `/usr/bin/grep` does, but GNU grep reads a file that no option matches when the first option is an `--exclude`, so `grep -r --exclude='*.md' --include='*.ts'` passes and still reads dotenv files under GNU grep. A dotenv file can have any suffix, but the safe-include rule knows only a fixed list of common ones, so `--include='*.qa'` or `-g '*.qa'` reads a `.env.qa`, and `--include='*.ts'` reads a `.env.production.ts`, although the `.env` token check refuses both names when a command spells them out. An `rg` glob value over 1 KiB, or a `--type-add` value over 1 KiB whose type `-t` selects, counts as able to match a dotenv name, so an `rg` with one is refused unless a `-g '!.env*'` overrides it. A `--type-add` whose value is an `include:` directive counts as able to match a dotenv name whatever types it includes, and `--type-clear` is not applied, so a cleared `sh` or `all` still counts as dotenv-capable: `rg --type-add 'web:include:ts' -t web KEY .` and `rg --type-clear sh --type-add 'sh:*.txt' -t sh KEY .` are refused unless a `-g '!.env*'` overrides them. A `$'…'` body over 256 bytes is read as written, not decoded. In auto mode, a command whose every dotenv token is a designated development path is left to the harness before the recursive-search check runs, so a recursive search in that command passes too.
- **`secrets-path-guard` reads the command before the shell expands it.** It cannot know which files a glob would expand to, so an exclusion counts only when its `*` is shell-quoted: the unquoted `--exclude .env*` and `--exclude=.env*` are refused, because the shell expands them to `--exclude .env .env.local` or to a planted `--exclude=.envjunk`, and an unquoted rg `-g!.env*`, `-g !.env*` or `--glob=!.env*` counts as no exclusion. A whole-word quote (`'--exclude=.env*'`) and ANSI-C quoting (`--exclude=$'.env*'`) also quote the `*`, but the first stage reads them as `.env` tokens and refuses them. A quoted two-word `--exclude '.env*'` is accepted only where a plain pattern can read every quote from the start of the command, so one after an unquoted `$`, backtick, backslash, parenthesis, brace, `#` or redirection, after a `"…"` string that holds a `$`, a backtick or a backslash, or in a command over 4 KiB, is refused even when grep would read it as an exclusion; the quoted attached form passes there.
- **`secrets-path-guard` does not read rg ignore files.** A `.ignore` or `.rgignore` in the repository can whitelist `!.env`, and then a plain `rg KEY .` prints dotenv contents and passes. Only an `--ignore-file` named on the command line is refused without `-g '!.env*'` as the last glob; add that exclusion yourself when a repository's ignore files may whitelist dotenv names.
- **The accepted dotenv exclusions match case-sensitively.** grep's `--exclude='.env*'` and rg's `-g '!.env*'` compare the glob with the file name as it is stored, so a file stored as `.ENV.local` is still searched, although the `.env` token check refuses that name when a command spells it out. rg's `--iglob '!.env*'` (or `--glob-case-insensitive` with `-g '!.env*'`) also excludes it and is accepted; grep has no case-insensitive `--exclude`.
- **`staged-secret-guard` matches shapes, not entropy.** A credential with no recognisable prefix - a bare password, a random hex string, a private API host - is not detected. Treat it as a floor, not a scanner.
- **`staged-secret-guard` only sees a commit the command spells out.** A function or alias from your shell profile, an alias in a git config file (`git ci`), a script, `sh -c` or `eval` strings, an unrecognised runner, a variable that holds the program or its subcommand and is not assigned by a `NAME=value` word in the same command (one inherited from the environment, or set through `read`, `printf -v`, a `for` loop, a command substitution such as `C=$(echo git commit)`, `${!name}` indirection, or pieces joined across `+=`), a visibly assigned variable that holds only the subcommand of a program the hook cannot read (`S=commit; $g "$S" -m x`) or becomes `git commit` only under the `IFS` the command sets (`IFS=:; C=git:commit; $C -m x`), and an `IFS` assigned under a name the command never spells out (`printf -v "${v}FS" :`) all reach `git commit` without being recognised. A git `pre-commit` hook sees every one of these, because they all end in the same place.
- **`staged-secret-guard` follows literal runner commands and substitutions.** `nohup`, `nice` and `timeout` use known option arities and then scan the visible git candidate; a visible commit through `sudo` or `xargs` is refused because the selected user/cwd or appended input can change that candidate. Unrecognised runner options before visible git are refused, and so is a git after a redirection where a runner option's value or `timeout`'s duration should be (`nice -n >out 5 git status`, `nice -n 5>out git status`), a read-only one too, because which word the runner then takes is not followed; a value glued before a redirection (`sudo -u root>out`) stays the value. `env` reads `-i`, `-v`, a bare `-`, `-u`, `-P`, `-C` (`--chdir`), `-a` (`--argv0`), `--env0-from` and short clusters such as `-iu NAME` with their values, and ends at `-0` (`--null`), `--help` or `--version`, or at an `=value` on a long option that takes none (`--debug=x`; the `*-signal=SIG` options take one), because GNU and macOS `env` run no command given with them; a visible commit after `env -C` or `--env0-from` is refused like one through `sudo`, also when the `-C` value is a command substitution (`env -C "$(pwd)"`), and a git after `env -a` with a `git-` name is refused, since git takes the rest of that name as its subcommand. An `env` option the hook does not know (BSD `-L` or `-U`) refuses a git, or a program it cannot read, after it. GNU `env`'s long options are read under any unique prefix GNU coreutils 9.x `env` accepts (`--deb`, `--un=NAME`, `--lis`), and a prefix it finds ambiguous (`--de`, `--i`) is refused like an unknown option. `env -S` (`--split-string`) is refused when a word of its string is `git` or ends in `/git`, reading `\_` and `\c` as word breaks and splitting a quoted span on its inner whitespace, which can only refuse more (`env -S "'git ' status"` names a program "git " that does not exist, and is refused); the string ends at an unquoted `#` that starts a word, as `env` reads the rest as a comment, but only when nothing before that `#` is quoted, escaped or expanded, so `env -S "'a' # git"` is still refused; a string that starts with an option or an assignment, or whose first word holds an expansion (`"$CMD"`, `${G}`), refuses a git after it or a `commit` in or after it, as after any program the hook cannot read. GNU `env` re-parses the options such a string supplies and expands its own `${NAME}` references in it, so after one that starts with an option or whose first word holds an expansion, or after a redirection in the `-S` value slot, that string and every later word of the command are read as `-S` strings too: a `git` word in one is refused even where `env` passes that word to the program as data (`env -S '-i' echo 'fix git'`, `env -S '${PY}' tool.py 'git log'`), and so is a `commit` word after a word that holds a `$` in the same string, or a later word that is `commit`, with or without a redirection glued on (`env -S >out '${G}' commit`, `env -S >out 'echo ${X} commit'`), also where `env` takes that word as the program's name without expanding it and runs no git (`env -S '-i' '${G} commit'`, `env -S '-i' '${G}' commit>out`). Where any word of such a string starts with `-`, a word is also read as starting after every `=` and every `S` in it, so glued `-S` layers (`-S-Sgit`, `--split-string=-Sgit`) are read, which can refuse a string that runs no git (`env -S '-i' 'x -Sgit'`, where `env` looks for a program named `x -Sgit`). Otherwise its first word is taken as the program and the words after the string as that program's arguments, so a runner, or a `${VAR}` reference past the first word, inside the string (`env -S 'nohup' git commit`, `env -S 'nohup ${G} commit'`) is not read. Commands inside `$(...)`, including double-quoted forms, and backticks are parsed without running them; quoted message substitutions retain flags and pathspecs after the closing quote. Dynamically constructed runner commands and arbitrary shell evaluation remain outside this recogniser.
- **`staged-secret-guard` skips only a heredoc body that nothing can run.** A body is skipped as data only when every heredoc on its line is opened at the start of a word with a quoted delimiter that parses completely and a terminator line that exists, by a literal `cat` or `tee` (`cat > r.sh <<'X'`) on a line with no pipe, parenthesis, backtick or descriptor duplication. Everything before it in the command has to be plain words and separators too: each command there is, after any `NAME=value` whose name does not end in `PATH`, one of `cat`, `tee`, `mkdir`, `touch`, `rm`, `ls`, `git`, `echo`, `pwd` or `true`, programs that cannot change how the shell finds `cat` (so `cd`, `hash`, `alias`, `autoload`, `read`, `!`, `{` and every other word keep the body read); no word holds a parenthesis, substitution, backtick, `${` or newline, or names `PATH`; no body before it was read as commands, and no `<<` glued inside a word (`cat<<B`) came before it; and no `$'…'` string came before it, since its escape rules can leave the hook's idea of the quoting different from the shell's. Every other body is parsed as though it ran, because `bash <<X`, `cat <<X | sh`, `{ cat <<'X' … } | bash`, `eval $(cat <<X` and the `$(…)` in an unquoted `cat <<X` body do run; so a script written with `bash`, or through an assignment prefix (`LC_ALL=C cat <<X`), is still refused when a line in it names git through a variable (`$GIT commit`). The skip trusts that the `cat` and `tee` the shell finds on `PATH` are the real ones: an executable planted under either name that runs its input would run a skipped body, even with nothing before it, and no reading of the command can see that, which is the trust every command in the session already places in `PATH`. A narrow substitution exception also skips a quoted `cat`/`tee` heredoc in the final double-quoted word of a literal `git commit -m`/`--message`, `echo`, or `gh pr`/`gh issue` create/edit/comment `--body` command. Its prefix must contain no earlier command, expansion or redirection, and only whitespace may follow the closing `)"`; a pipe inside or after the substitution keeps the body read. This preserves ordinary commit/PR message prose without hiding an executable heredoc supplied to `eval`, `bash -c`, `sh -c` or `source`. Other complex heredoc contexts, including legacy backticks, remain conservatively parsed as commands and may be refused. A script written as data is still not scanned when it later runs (`bash r.sh`).
- **`staged-secret-guard` reads `git commit` flags from an allowlist.** A flag it does not recognise is blocked rather than guessed at, because an unknown flag might take a value and mis-parsing one would scan the wrong candidate. The table matches whole flags, so a bundled short form (`-sq`) is refused too. Flags that change _which_ content is committed (`-i`, `-p`, `--interactive`, `--pathspec-from-file`) and `-e`, which would open an editor with no TTY to open it on, are blocked deliberately.
- **`pathless-rewriter-guard` only knows the tools it lists.** A rewriter outside that list, or one reached through a shell alias or a package script (`npm run format`), is invisible to it.
- **`output-secret-mask` masks what gitleaks' default rules recognise, after the command has already run.** The value has still reached your terminal scrollback and any file the command wrote; only the model's copy is masked. A credential with no recognisable shape or with low entropy passes through, and so does anything printed by a tool other than `Bash` (`Read` of a file that holds a key is the job of `secrets-path-guard`).
- **`zsh-quoting-guard` stops scanning at a quoted heredoc**, which also discards anything chained after the terminator. A deliberate fail-open.

### Tests

Each hook has a regression suite under `tests/plugins/guard-hooks/hooks/`, outside the plugin folder that installs — plain `python3` + `bash` + `jq`, no framework.

```bash
cd tests/plugins/guard-hooks/hooks && for t in *.test.py; do python3 "$t" || exit 1; done
```

Two details worth knowing if you extend them.
The opt-out cases feed the hook a 200KB payload over a real pipe and read the _writer's_ exit status, because Python's `subprocess` swallows `BrokenPipeError` — an `input=`-style test cannot see the bug they exist to catch, and moving the opt-out check above the stdin read fails them with `SIGPIPE` rather than passing quietly.
`shellcheck-on-edit.test.py` skips its findings checks when `shellcheck` is absent and asserts the silent no-op instead, so it stays meaningful in CI either way.

## context-handoff

```bash
/plugin install context-handoff@cc-agents-kit
```

Six skills for work that outlives one session, and for the config that work drags along.

| Skill            | Use it when                                                                                                                                           |
| ---------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- |
| `handoff`        | Context is long or degrading and the next session needs a self-contained brief — printed, or written to a file a fresh session can pick up.           |
| `session-export` | Save the transcript as Markdown, standalone HTML, or structured JSON, with optional tool details.                                                     |
| `log-it`         | A session found something non-obvious and it should outlive the window. Routes each fact by who has to read it.                                       |
| `wayfinder`      | The effort is too big for one session. Charts it as decision tickets under `docs/plans/`, one resolved per session.                                   |
| `context-budget` | You want to know what is eating the context window — agents, skills, MCP servers, rules — ranked by what you would get back.                          |
| `config-gc`      | The active root from `CLAUDE_CONFIG_DIR` or `~/.claude` has accumulated. Walks redundant, stale, and orphaned items with a confirmation per deletion. |

`wayfinder`, `context-budget`, and `config-gc` derive from MIT-licensed work by others, with the overlap measured rather than described — see [CREDITS.md](CREDITS.md).

Two hooks give a compaction the same shape as a handoff, so the summary that survives an auto-compact is a brief for the work still to be done rather than a narrative of the work so far.
The section list is the compaction prompt from "You don't need long context" (arXiv 2611.05306, Appendix G): the task and acceptance criteria verbatim, then established facts, applied changes, verification, dead ends, the remaining plan, and the commands that re-fetch what the summary dropped.
One section is added to that list: decisions, each with its reason and the alternative it replaced.
Neither hook blocks or delays a compaction; `context-meter` owns the veto.

| Hook                        | Event · matcher             | Does                                                                                                                   | Opt-out                                     |
| --------------------------- | --------------------------- | ---------------------------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| `compaction-brief.sh`       | PreCompact · `manual\|auto` | Prints the brief as the compaction summary's instructions (Claude Code reads a PreCompact hook's stdout that way).     | `CC_GUARD_DISABLE_COMPACTION_BRIEF=1`       |
| `post-compact-retrieval.sh` | SessionStart · `compact`    | After a compaction, adds one line naming the transcript on disk, so dropped history is grepped rather than re-derived. | `CC_GUARD_DISABLE_POST_COMPACT_RETRIEVAL=1` |

## repo-gate

```bash
/plugin install repo-gate@cc-agents-kit
```

Six skills for the stretch between "the code works" and "it is pushed".

| Skill                     | Use it when                                                                                                                                                                                                       |
| ------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `semantic-commit`         | Unrelated changes are staged together and want splitting into conventional commits, verified before each one. Splits at hunk level when a single file spans two concerns.                                         |
| `setup-trunk`             | Adding trunk.io to a repo, or configuring its linters and hooks over a codebase with existing violations.                                                                                                         |
| `ci-babysit`              | A pushed branch or open PR needs CI monitoring. Watch-only requests remain read-only. Reruns, repairs, commits, and pushes require explicit authority, and the skill stops for logic failures or human decisions. |
| `fix-osv-vulnerabilities` | `osv-scanner` or `trunk check` reports GHSA advisories and they need triage rather than a blanket bump.                                                                                                           |
| `cspell-triage`           | cspell is reporting unknown words, or its dictionaries need consolidating.                                                                                                                                        |
| `markdownlint-triage`     | A markdownlint log needs summarizing by rule, the rule set needs trimming to what catches real defects, or an existing backlog needs fixing file by file. Ships `markdownlint-summary` on PATH.                   |

These are ecosystem-agnostic where the task allows it: the commit and CI skills read the project's own declared scripts rather than assuming a stack.

## context-meter

```bash
/plugin install context-meter@cc-agents-kit
```

A function-hook mod (Claude Code mods, tested on 2.1.292 and 2.1.296).
A request that runs the advisor reports usage summed over the message iterations around the call, so the harness reads such a turn as about twice its real context fill and can auto-compact a session that is only half full.
The mod reads each request's own usage, treats an advisor request as an estimate (an upper bound on its last iteration: the sum less, for each other iteration, the fill the previous request certainly reached, or the whole sum when there is no previous reading), and answers an automatic compaction with a skip when the harness reads at least 20 points higher than that reading and the reading plus what arrived after its request (bounded by its UTF-8 byte count, since a token covers at least one byte) stays below 70%.
A compaction that runs drops the reading, so the next request measures afresh.
The estimate rests on assumptions the engine can break: an image or a PDF added after the measured request is invisible to the mod, and a prompt the engine shrinks by itself (microcompaction, cleared tool results) breaks the rule that the window only grows. So one reading backs one veto at most: a wrong estimate delays a needed compaction by one request, never more.
At a measured 80% it sends one handoff nudge, which uses the `context-handoff` plugin's `handoff` skill when it is installed and asks for a self-contained handoff file otherwise, and it draws the reading above the prompt once it passes 50% or the gap reaches 20 points.
Every hook fails open: a compaction it cannot judge goes ahead.

## quick-look

```bash
/plugin install quick-look@cc-agents-kit
```

A function-hook mod for macOS (Claude Code mods, tested on 2.1.292 and 2.1.296).
It keeps the nine files the main agent most recently read, wrote or edited, plus existing files named in backticks in its answers.
`/ql` opens a pane listing them with hotkeys 1 to 9, `/ql <n>` previews one directly, and `/ql <path>` previews any file.
The preview is `/usr/bin/qlmanage -p`, started without a shell after an existence check, so it works in any terminal, Warp included, and it opens on the Mac's own screen rather than on a Remote Control device.
Nothing opens a window unless you ask: the model has no tool for it.

## reply-language

```bash
/plugin install reply-language@cc-agents-kit
```

**Temporary.** A workaround for [anthropics/claude-code#99704](https://github.com/anthropics/claude-code/issues/99704): Opus 5.5 writes user-facing text in English although `language` and CLAUDE.md name another language, most often in the short lines between tool calls and right after English input addressed to it (a subagent report, a brief it just wrote, tool output), and a correction holds for about a turn ([#96326](https://github.com/anthropics/claude-code/issues/96326) has measurements from several languages).
Uninstall it once that issue is fixed; it adds nothing a working harness needs.

It reads the target language from the `language` setting (user, then project, then project-local settings, with the project found through `CLAUDE_PROJECT_DIR`) or from `CC_REPLY_LANGUAGE`, and does nothing when neither is set.
A language chosen with `--settings` or in managed settings is not visible to a hook, so set `CC_REPLY_LANGUAGE` to the same value in that case.
Only languages with a script of their own are supported: Korean, Japanese, Chinese, Russian and other Cyrillic, Persian, Arabic, Urdu, Hindi, Thai, Greek and Hebrew.
A Latin-script language cannot be told apart from English by script, so it is left alone.
To run all three hooks only for the models that drift, set `CC_REPLY_LANGUAGE_MODELS` to a comma-separated list of model ID substrings, for example `opus-5-5`.
The model is the one that wrote the main thread's latest response in the transcript, so the first turn after a model switch still follows the earlier model, and a session whose model is not known yet is treated as in scope.

| Hook                         | Event · matcher                     | Does                                                                                                                                                                                                                         | Opt-out                                      |
| ---------------------------- | ----------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------- |
| `reply-language-reminder.sh` | UserPromptSubmit; PostToolUse (all) | On a user message and after `Agent` or `SendMessage`, adds one sentence that allows English only for what someone other than the user reads. After every other tool result, adds a one-line reminder in the target language. | `CC_GUARD_DISABLE_REPLY_LANGUAGE_REMINDER=1` |
| `reply-language-ask.sh`      | PreToolUse · `AskUserQuestion`      | When the question, header, option labels and descriptions are under 30% target-script letters, refuses the call and asks for the same question in the target language.                                                       | `CC_GUARD_DISABLE_REPLY_LANGUAGE_ASK=1`      |
| `reply-language-check.sh`    | Stop                                | When the text shown in this response, or its last block, is under 30% target-script letters, blocks the stop once and asks for the same content in the target language with no new tool work.                                | `CC_GUARD_DISABLE_REPLY_LANGUAGE_CHECK=1`    |

A response here is the text written since the last input that started a turn: a user message, a task notification, a subagent's report or a queued message, so text already restated is not judged again at the next notification's stop.
The check removes code blocks, inline code, URLs, link targets, paths, tags and quoted lines before counting, needs at least 40 letters, ignores subagent text and harness error messages, and stays silent when the user's last message was in another language (pasted content and slash-command names do not count as the user's language), for headless `sdk` runs, and on its own follow-up stop.
Replayed over 189 of my own sessions, judged against Korean, it would have blocked 673 of 8,520 stops (7.9%); every block in a sample of 20 contained English text shown to me.
Of the 31 times my next message asked for Korean or said the reply was in English (found by a regular expression over my messages), the stops before 30 of them would have been blocked.
The one it missed carried its only progress line in a thinking block, which the check does not read, because a non-empty thinking block may be reasoning the language rule does not cover.
It cannot hide the English draft the user already saw; it only gets the restatement written without the user asking.

An `AskUserQuestion` dialog is tool input, not a text block, so neither the reminder (it runs after a tool returns) nor the stop check sees it; `reply-language-ask.sh` judges it before the dialog opens, so the English draft never reaches the user.
It applies the stop check's stripping, thresholds and silences to each question together with its header, option labels and option descriptions, and to the dialog as a whole, so a long question in the target language cannot mask an English one beside it; it leaves out option previews and markdown table rows, which hold mockups, code, or titles shown as they will be published.
Replayed over 395 past calls judged against Korean, it would have refused 7, each a question whose sentences were English.
All three hooks need `python3` and fail open without it.

## Licence

Apache-2.0, except where [CREDITS.md](CREDITS.md) records an upstream MIT component.
Every skill adapted from someone else's work names its source in a `metadata.origin` key and in that file.
