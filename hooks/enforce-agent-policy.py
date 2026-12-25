#!/usr/bin/env python3
"""PreToolUse hook: N1 agent policy.

Case 1 - persona tool restriction. The payload's `agent_type` names an N1 persona
(`n1:<p>`) and the persona's frontmatter has a `tools:` list: deny any tool outside it.
This duplicates native enforcement as a backstop. Denial: exit 2, reason on stderr.

Reviewer personas may Write only their findings file (see _findings_path_ok, SEC-1).

Case 2 - spawn model override. For spawn tools targeting an N1 persona, rewrite `model`
from config `models.<persona>` (string, or a legacy host-keyed object read through its
"claude-code" key).

Case 3 - merge deny (N1-114, N1-146, N1-167). Gates unattended sessions (N1_QUEUE_RUN_ID set or
N1_HEADLESS=1) and sessions with an active N1 run (this session's keyed active-run file, _active_run);
a plain session passes, and a missing/invalid session id or absent active-run file reads as plain (the file's
mere existence counts, under N1 home or any ~/.n1/<slug>/ - _in_run). Unless
merge_authorized (finishWork.mergeOnFinish true, plus autonomy.fullAuto true when unattended), deny
Bash `gh pr merge`; `gh api`/curl/wget when the
command anywhere names a merge API (mergePullRequest, enablePullRequestAutoMerge, mergeBranch,
enqueuePullRequest, repos/<o>/<r>/merges, pulls/<n>/merge, git/refs/heads/<default>) - anywhere, so a
heredoc query body counts, but only with an HTTP-capable command present, so `grep mergePullRequest`
passes; and `git push` targeting git.defaultBranch (default "main"): a refspec
`[refs/heads/]<default>` or `<src>:<default>`, `*` or `:` refspecs, `--all`/`--mirror`/`--branches`
(or prefixes), or a bare/HEAD push while the payload cwd is on the default branch. git.directPush
true allows ordinary default-branch `git push` chunks in interactive N1 runs only (never merges, merge APIs,
`--all`/`--mirror`/wildcard pushes, or force/delete pushes: `+ref`, `-f`, `--force*`, `-d`, `--delete`, `:ref`; a bare push when repo config has remote.*.push|mirror). The
denial tells the user to run the command alone with the `!` prefix. `git merge` is
NOT denied (N1-45). Not a shell parser: quotes/backslashes are stripped (bash does the same, so
`g''h pr m''erge` is caught), `$(`/`<(`/backtick become command-position markers, `${`/`@{`/parens
are blanked, the command is split on ; & | newline, and gh/git/curl/wget count only at command
position (segment start, after VAR=x, wrappers like env/sudo/xargs/timeout N/chroot NEWROOT, `sh -c`,
skipping wrapper value flags in WRAPPER_VALUE_FLAGS: `env -u FOO`, `sudo -nu x`, `--unse FOO`; getopt_long
exact-then-unique-prefix, so `sudo --login gh` keeps gh). Backstop: the first gh/git/curl/wget eaten as a
flag value or NEWROOT also starts a shadow chunk (later gh/git/curl/wget words included, N1-174), so a table gap denies (`env -u git push origin main` is a
known false positive). A chunk runs to segment end; a nested one runs until the next nested one; one shadow
per segment - each token lands in at most three chunks, so the scan is linear in command length (SEC-22). Known gaps: runtime string-building (base64,
variables, aliases; `eval` is a wrapper, a `$(..)` it runs is not read); `case` arms and text handed to another
interpreter (`| bash`, `bash <<<`, `python -c`) for the generic gate only - restricted workers add `_worker_sink`, a second eaten program in one segment after a genuine `-u git` (no second
shadow), wrapper options outside WRAPPER_VALUE_FLAGS (`env -S` is a command
string, deliberately not skipped, incl. its backslash-underscore separator), a `$(...)` as a wrapper flag value
(`sudo -u "$(id -un)" gh ...`), wrappers outside WRAPPERS (busybox, flock, unshare), other HTTP
clients, chunks nested three deep, a bare push after `cd` into another checkout on the default branch; known false
positives: heredoc/backtick text whose line starts with gh/git, and grep for a merge API in the
same command as `gh api`.

Case 4 - pipe-masked test status (N1-159). Deny Bash where a test runner (tests/*.sh, pytest, bats,
jest, vitest, npm test, go test, make test) is piped into tail/head/grep and `git commit` follows in the
same `&&`-connected run: the pipeline exit status is the filter's, so a red suite still commits. Only
`&&` gates the commit on that status; `||`, `;` and newline break the chain and are not denied. Every
session, merge-authorized or not. Allowed when the command enables pipefail (`set -o pipefail`,
`set -euo pipefail`) or mentions `PIPESTATUS`. Known gaps: `bash -c`, `$(...)`, subshells, variables/aliases, quoted separators.

Case 5 - self-matching poll (N1-317). Deny persona Bash (agent_type n1:*) where `pgrep -f`, `pkill -0 -f`
or `ps | grep` uses a pattern that, as a regex, matches the command's own text: the tool's `bash -c` argv
holds that text, so the poll always matches itself and never sees the process gone (N1-300 foreground
rule). Allowed: the bracket trick (`[t]ests/run.sh`), dynamic patterns ($VAR, $(...)), pgrep without -f,
-x/--exact, pkill without -0, a `grep -v` stage after ps, and anything that fails to parse or compile.


Fail-open otherwise: exit 0, no output. An unparseable payload (malformed JSON or not an object) exits 3;
the wrapper (enforce-agent-policy.sh) treats 3 like a crash or a missing interpreter: an n1:code-reviewer /
n1:security-reviewer Write and any queue-child Bash are denied (no --allow-authorized on that path),
everything else passes (N1-174, N1-195).

Usage: enforce-agent-policy.py <config_file> <plugin_root>   (payload on stdin)
"""

import fnmatch
import functools
import glob
import itertools
import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

SPAWN_TOOLS = {"Task", "Agent", "spawn_agent"}
SEGMENT_RE = re.compile(r"[;&|\n]")
MERGE_API = (r"mergepullrequest|enablepullrequestautomerge|mergebranch|enqueuepullrequest"
             r"|\brepos/[^/\s]+/[^/\s]+/merges\b|/pulls/[^/\s]+/merge\b")
_U_ESC_RE = re.compile(r"\\(?:u([0-9a-fA-F]{1,4})|U([0-9a-fA-F]{1,8})|x([0-9a-fA-F]{1,2})|0?([0-7]{1,3}))")
# N1-834: empty $'' / $"" / '' / "" (or the bare $ a quote strip leaves) vanishes in the shell wherever it sits in an
# escape run (after the backslash, after \x/\u/\U, between hex digits) and joins the pieces; drop every quote and $
# so _U_ESC_RE sees the escape. Single character class: linear, no backtracking. Decoded text is only searched for
# MERGE_API names, so the extra removal can only over-deny.
_EMPTY_Q_RE = re.compile(r"""[$'"]+""")
# SEC-3: the broad strip also removes the closing quote of an ANSI-C `$'\x9'` string, so it joins `\x9` to the next
# hex letter; the narrow after-backslash reading (cycle 0) keeps that quote. _unescape_u decodes both and ORs them.
_EMPTY_Q_NARROW = re.compile(r"""(?<=\\)(?:\$(?:''|"")|\$|''|"")+""")
# N1-835: `$''`, `$""`, `$'ge'` in a CLI word vanish to the quoted text (`mer$''ge` runs merge); drop a $ before a
# quote before the quote strip so the merge verb and branch matchers see the joined word. merge_deny ORs it with the
# un-stripped views (a literal `'main$'` keeps its $) and a _shell_words view (ANSI-C `$'\\x67'`), so it only adds denials.
_DOLLAR_Q = re.compile(r"\$(?=[\"'])")
# N1-808 (SEC-4/SEC-5): a \u (<4 hex) or \U (<8 hex) run directly followed by a backslash is a split escape whose
# digits a shell/printf may supply in any quoting mix; no single reading covers every mix, so it is a merge-API match.
# N1-838: there are no gap-rejoin views (removed in N1-808, 0906170c). Every split run matches this check first, so a
# rejoin view is unreachable; do not re-add one.
_U_TRUNC_RE = re.compile(r"\\(?:u[0-9a-fA-F]{0,3}|U[0-9a-fA-F]{0,7})\$?\\")


def _unescape_esc(m: re.Match) -> str:
    v = m.group(1) or m.group(2) or m.group(3)
    try:
        return chr(int(v, 16)) if v else chr(int(m.group(4), 8))
    except (ValueError, OverflowError):  # \U above 0x10FFFF: keep the text, never raise
        return m.group(0)


def _decode_u(s: str, strip: re.Pattern = _EMPTY_Q_RE) -> str:
    # Decode to a fixed point (max 4 passes, then a final check fails closed) so an escaped backslash (`\x5c`, `\134`) followed by
    # `u006d` cannot survive as `m` for the later strip. Each pass shrinks the text and is linear.
    # A lone surrogate decodes without raising; an out-of-range code point is left as is.
    for _ in range(4):
        s = strip.sub("", s)
        if _U_TRUNC_RE.search(s):  # fail closed on every pass; only reached inside the merge-guard decode
            return s + " ; mergePullRequest"
        t = _U_ESC_RE.sub(_unescape_esc, s)
        if t == s:
            return s
        s = t
    # N1-837: cap reached with the text still changing; the last decode result was never checked. Fail closed when
    # it exposes a truncated run or is still decodable (deeper nesting), so no nesting depth bypasses the check.
    s = strip.sub("", s)
    if _U_TRUNC_RE.search(s) or _U_ESC_RE.sub(_unescape_esc, s) != s:
        return s + " ; mergePullRequest"
    return s


_ANSIC_RE = re.compile(r"\\(?:u([0-9a-fA-F]{1,4})|U([0-9a-fA-F]{1,8})|x([0-9a-fA-F]{1,2})|([0-7]{1,3}))")
_ANSIC_SIMPLE = {"a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b", "f": "\f", "n": "\n", "r": "\r", "t": "\t",
                 "v": "\v", "\\": "\\", "'": "'", '"': '"', "?": "?"}


def _unescape_esc_ansic(m: re.Match) -> str:
    v = m.group(1) or m.group(2) or m.group(3)
    try:
        return chr(int(v, 16)) if v else chr(int(m.group(4), 8) & 0xFF)
    except (ValueError, OverflowError):  # \U above 0x10FFFF: keep the text, never raise
        return m.group(0)


def _shell_words(s: str) -> str:
    # N1-834 SEC-4 (class fix): one linear left-to-right pass that models bash tokenization: '..' and ".." join their
    # neighbours (empty ones vanish), $'..' is ANSI-C decoded by the shell itself (so a closing quote ends its escape),
    # $".." is "..". Text left over (JSON \u00.., printf \x..) is decoded afterwards by _decode_u. Backslashes are kept
    # (over-reading only adds denials). An unterminated quote runs to the end. Nested-quoting levels and heredoc bodies
    # are not shell words, so _unescape_u ORs this reading with the two global strips.
    out, i, n = [], 0, len(s)
    while i < n:
        c = s[i]
        if c == "\\":
            out.append(s[i:i + 2]); i += 2
        elif c == "'":
            j = s.find("'", i + 1); j = n if j < 0 else j
            out.append(s[i + 1:j]); i = j + 1
        elif c == "$" and s.startswith("'", i + 1):
            i += 2
            while i < n and s[i] != "'":
                m = _ANSIC_RE.match(s, i)
                if m:
                    out.append(_unescape_esc_ansic(m)); i = m.end()
                elif s[i] == "\\" and i + 1 < n:
                    out.append(_ANSIC_SIMPLE.get(s[i + 1], s[i:i + 2])); i += 2
                else:
                    out.append(s[i]); i += 1
            i += 1
        elif c == '"' or (c == "$" and s.startswith('"', i + 1)):
            i += 1 if c == '"' else 2
            while i < n and s[i] != '"':
                if s[i] == "\\" and i + 1 < n:
                    out.append(s[i:i + 2]); i += 2
                else:
                    out.append(s[i]); i += 1
            i += 1
        else:
            out.append(c); i += 1
    return "".join(out)


_NO_STRIP = re.compile(r"(?!)")


def _unescape_u(s: str) -> str:
    # N1-787/N1-807 (CWE-180): decode JSON, ANSI-C $'..' and printf escapes (\u 1-4 hex, \U 1-8 hex,
    # \x 1-2 hex, octal \0?NNN) so an escaped merge mutation in a `--input -` body matches MERGE_API.
    # N1-808: a \u/\U run split by a backslash fails closed in _decode_u (_U_TRUNC_RE). N1-834: each pass
    # first drops every quote and $ (_EMPTY_Q_RE). Callers strip and
    # regex-search the decoded text.
    w = _shell_words(s)
    return (_decode_u(s, _EMPTY_Q_NARROW) + " ; " + _decode_u(s) + " ; " + _decode_u(w, _NO_STRIP)
            + " ; " + _decode_u(w))


SUBST = "\x00"  # command-position marker for $( <( >( and backticks
ASSIGN_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
# Redirection + operand (>f, > f, 2>f, >>f, <f, &>f, 2>&1, >|f) so the next word keeps command
# position; (?<!...) anchors fd digits to a run start (linear); >( <( $( stay for SUBST.
REDIR_RE = re.compile(r"(?<![\d&])(?:\d*|&)(?:>>?|<)(?!\()\|?[ \t]*&?(?:[^\s;&|()<>`$]|\$(?!\())*")
DURATION_RE = re.compile(r"[0-9.]+[smhd]?$")
REVIEWERS = {"code-reviewer", "security-reviewer"}
HARNESS_TOOLS = {"SubagentHandback"}  # harness-owned tools, exempt from the persona tools: allowlist (N1-585)
PROGRAMS = {"gh", "git", "curl", "wget"}
WRAPPERS = {"env", "eval", "command", "exec", "sudo", "doas", "time", "nohup", "xargs", "timeout", "sh", "bash",
            "rbash", "nice", "ionice", "stdbuf", "setsid", "chroot",
            "{", "!", "if", "then", "else", "elif", "do", "while", "until"}
# Wrapper options whose value is the next token (`env -u FOO git`). Exact per wrapper: a skipped real
# program is a bypass. env -S is absent on purpose: its string expands into the command words.
WRAPPER_VALUE_FLAGS = {
    "env": {"-u", "--unset", "-C", "--chdir", "-a", "--argv0"},
    "sudo": {"-u", "-g", "-h", "-p", "-r", "-t", "-T", "-U", "-D", "-R", "-C", "-a", "-c",
             "--auth-type", "--login-class", "--user", "--group", "--host", "--prompt", "--role", "--type",
             "--command-timeout", "--other-user", "--chdir", "--chroot", "--close-from"},
    "doas": {"-a", "-u", "-C"},
    "timeout": {"-s", "--signal", "-k", "--kill-after"},
    "xargs": {"-I", "-E", "-L", "-d", "-a", "-s", "-n", "-P", "--arg-file", "--delimiter",
              "--max-args", "--max-procs", "--max-chars", "--process-slot-var"},
    "exec": {"-a"},
    "bash": {"--rcfile", "--init-file"},  # -o/-O clusters: see shell_operands
    "time": {"-o", "--output", "-f", "--format"},
    "nice": {"-n", "--adjustment"},
    "ionice": {"-c", "-n", "-p", "-P", "-u", "--class", "--classdata", "--pid", "--pgid", "--uid"},
    "stdbuf": {"-i", "-o", "-e", "--input", "--output", "--error"},
    "chroot": {"--userspec", "--groups"},
}
WRAPPER_VALUE_FLAGS["sh"] = WRAPPER_VALUE_FLAGS["rbash"] = WRAPPER_VALUE_FLAGS["bash"]
LEADING_POSITIONALS = {"chroot": 1}  # NEWROOT precedes the command
# No-value long options that collide with a value flag's prefix: getopt_long takes an exact match
# first, then a unique prefix (`sudo --login gh` runs gh; `--login-c x` is --login-class).
WRAPPER_NOVALUE_LONGS = {"sudo": {"--login", "--list"}}
# Short options whose value is only ever attached (`-iR`, `-lN`, `-eEOF`), so the rest of a cluster is their value.
ATTACHED_FLAGS = {"xargs": {"-i", "-l", "-e"}}
GH_VALUE_FLAGS = {"-R", "--repo"}
GIT_VALUE_FLAGS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env", "--attr-source"}
UNIT_RE = re.compile(r"(&&\s*|\|\||;|\n)")
RUNNER_RE = re.compile(r"(?:^|/)(?:pytest|bats|jest|vitest)$")
TESTS_DIR_RE = re.compile(r"(?:^|/)tests?/")
PIPEFAIL_RE = re.compile(r"\bset\b[^;&|\n]{0,200}\s-[A-Za-z]*o\s+pipefail\b")
PUSH_VALUE_FLAGS = {"-o", "--push-option", "--repo", "--receive-pack", "--exec"}


# SEC-1 (N1-435): restricted workers inherit all tools, so bound what they can dispatch
SPAWN_ALLOW = {"pr-worker": {"tech-writer", "tail-worker"}, "tail-worker": {"code-reviewer", "developer", "post-deploy-verifier"}, "post-deploy-verifier": set(),
               "ci-worker": {"developer", "tech-writer"}, "local-testing-worker": {"developer", "local-test-planner"}}  # N1-645


def persona_of(agent_type: str):
    if agent_type.startswith("n1:"):
        return agent_type[len("n1:"):]
    return None


def model_override(config: dict, persona: str):
    entry = (config.get("models") or {}).get(persona)
    if isinstance(entry, str):
        return entry
    if isinstance(entry, dict):
        value = entry.get("claude-code")
        if isinstance(value, str):
            return value or None
        if isinstance(value, dict):
            return value.get("model") or None
    return None


def persona_tools(plugin_root: str, persona: str):
    """Set of tool names from the persona frontmatter, or None when the persona inherits all tools."""
    try:
        text = (Path(plugin_root) / "agents" / f"{persona}.md").read_text(encoding="utf-8")
    except OSError:
        return None
    if not text.startswith("---"):
        return None
    end = text.find("\n---", 3)
    m = re.search(r"^tools:\s*(.+)$", text[3:end], re.M)
    if not m:
        return None
    return {t.strip() for t in m.group(1).split(",") if t.strip()}


def _active_run(payload, config_file=""):
    """(realpath N1 home, ticketId) from this session's keyed active-run file, else None (N1-167).
    N1 home = $N1_HOME, else the config dir. Unkeyed active-run.json is ignored (shared across sessions)."""
    cwd = str(payload.get("cwd") or "")
    home = os.environ.get("N1_HOME") or (os.path.dirname(os.path.join(cwd, config_file)) if config_file else "")
    sid = payload.get("session_id")
    if not home or not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", sid):
        return None
    home = os.path.realpath(os.path.join(cwd, home))
    try:
        ticket = json.loads(Path(home, f"active-run.{sid}.json").read_text(encoding="utf-8")).get("ticketId")
    except (OSError, ValueError, AttributeError):
        return None
    if not isinstance(ticket, str) or not re.fullmatch(r"[A-Z][A-Z0-9_]*-[0-9]+", ticket):
        return None
    return home, ticket


def _in_run(payload, config_file=""):
    """merge_deny scope (SEC-2/SEC-3): this session's keyed active-run file exists under the resolved home or any
    ~/.n1/<slug>/ (cwd-independent), whatever its contents. lexists: a dangling link still counts.
    Cross-cwd only for ~/.n1/<slug> homes; a legacy git-config n1.home or in-repo .n1/ home is resolved from cwd (SEC-2)."""
    sid = payload.get("session_id")
    if not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", sid):
        return False
    name = f"active-run.{sid}.json"
    cwd = str(payload.get("cwd") or "")
    home = os.environ.get("N1_HOME") or (os.path.dirname(os.path.join(cwd, config_file)) if config_file else "")
    paths = glob.glob(os.path.join(glob.escape(os.path.expanduser("~/.n1")), "*", name))
    if home:
        paths.append(os.path.join(cwd, home, name))
    return any(os.path.lexists(p) for p in paths)


def _findings_path_ok(payload, persona, config_file="") -> bool:
    """Reviewer Write scope (SEC-1/SEC-4): realpath is <N1 home>/memory/<active ticket>/review-<cr|sec>.md for this persona. N1 home and ticket from _active_run. Fail closed."""
    tool_input = payload.get("tool_input")
    path = tool_input.get("file_path") if isinstance(tool_input, dict) else None
    if not isinstance(path, str) or not path.strip():
        return False
    run = _active_run(payload, config_file)
    if run is None:
        return False
    home, ticket = run
    suffix = {"code-reviewer": "cr", "security-reviewer": "sec"}[persona]
    return os.path.realpath(path) == os.path.join(home, "memory", ticket, f"review-{suffix}.md")


def restriction(payload: dict, plugin_root: str, config_file: str = "") -> int:
    persona = persona_of(str(payload.get("agent_type") or ""))
    tool = str(payload.get("tool_name") or "")
    if not persona or not tool:
        return 0
    spawn_allow = SPAWN_ALLOW.get(persona)
    if spawn_allow is not None and tool in SPAWN_TOOLS:
        ti = payload.get("tool_input") or {}
        target = str(ti.get("subagent_type") or ti.get("subagent_name") or ti.get("agent_type") or "")
        if persona_of(target) not in spawn_allow:
            sys.stderr.write(f"N1: persona {persona} may dispatch only {', '.join('n1:' + a for a in sorted(spawn_allow)) or 'nothing'} (got {target or 'no target'})\n")
            return 2
    allowed = persona_tools(plugin_root, persona)
    if tool.startswith("mcp__") or tool in HARNESS_TOOLS:
        return 0
    if tool == "Write" and persona in REVIEWERS and (allowed is None or tool in allowed) \
            and not _findings_path_ok(payload, persona, config_file):
        sys.stderr.write(f"N1: persona {persona} may Write only its own review-(cr|sec).md for the active ticket under the N1 home\n")
        return 2
    if allowed is None or tool in allowed:
        return 0
    sys.stderr.write(f"N1: persona {persona} may not use tool {tool} (allowed: {', '.join(sorted(allowed))})\n")
    return 2


def spawn_override(payload: dict, config: dict) -> int:
    if payload.get("tool_name") not in SPAWN_TOOLS:
        return 0
    tool_input = payload.get("tool_input") or {}
    target = tool_input.get("subagent_type") or tool_input.get("subagent_name") or tool_input.get("agent_type") or ""
    persona = persona_of(str(target))
    if not persona:
        return 0
    override = model_override(config, persona)
    if not override or tool_input.get("model") == override:
        return 0
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "allow",
            "permissionDecisionReason": f"n1 config override: models.{persona} = {override}",
            "updatedInput": {**tool_input, "model": override},
        }
    }))
    return 0


def _positionals(tokens, value_flags):
    """(positional, flag-value) pairs: tokens not starting with '-', skipping values of value_flags."""
    out, skip, cwd = [], False, None
    for i, tok in enumerate(tokens):
        if skip:
            skip = False
        elif tok in value_flags:
            skip = True
            if tok == "-C" and i + 1 < len(tokens):
                cwd = tokens[i + 1]
        elif not tok.startswith("-"):
            out.append(tok)
    return out, cwd


def shell_operands(tok):
    """bash/dash take no attached values: every o/O in a -/+ cluster consumes one following word."""
    return sum(c in "oO" for c in tok[1:]) if tok[0] in "-+" and not tok.startswith("--") else 0


def _needs_value(flags, tok, attached=(), novalue=()):
    """True when wrapper option tok takes the next token: an exact flag, or a --long prefix that is
    unique against flags + novalue (getopt_long: exact wins, then a unique prefix; ambiguous ones error
    in the real tool, so they keep command position), or a short cluster ending in a value letter
    (`-iu FOO`, `sudo -nu x`; `-uFOO` carries its value). A letter in `attached` ends the scan: the rest
    of the cluster is its value (`xargs -iI git ...` runs git, so `-I` there must not skip)."""
    if tok in flags:
        return True
    if tok.startswith("--"):
        if len(tok) <= 2 or "=" in tok or tok in novalue:
            return False
        hits = [f for f in (*flags, *novalue) if f.startswith(tok)]
        return len(hits) == 1 and hits[0] in flags
    for i, ch in enumerate(tok[1:], 1):
        if tok[0] + ch in flags:
            return i == len(tok) - 1
        if tok[0] + ch in attached:
            return False
    return False


@functools.lru_cache(maxsize=None)
def _current_branch(cwd):
    try:
        r = subprocess.run(["git", "-C", cwd, "symbolic-ref", "--short", "-q", "HEAD"],
                           capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() or None


def _repo_push_config(cwd):
    """True unless git reports no remote.*.push|mirror in cwd (rc 1); lookup failure counts as set (N1-167 Codex High)."""
    try:
        r = subprocess.run(["git", "-C", cwd, "config", "--get-regexp", r"^remote\..*\.(push|mirror)$"],
                           capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return True
    return r.returncode != 1


def _destructive_flag(a):
    if a.startswith("--"):
        n = a.split("=")[0]
        return len(n) > 3 and any(f.startswith(n) or n.startswith(f) for f in ("--force", "--delete"))
    return len(a) > 1 and a[0] == "-" and ("f" in a[1:] or "d" in a[1:])


CONFIG_PUSH_RE = re.compile(r"remote\..*\.(push|mirror)", re.I)
GIT_CONFIG_ENV_RE = re.compile(r"GIT_CONFIG_(COUNT|KEY_|VALUE_|PARAMETERS)", re.I)


def _config_push(tokens):
    """True when the chunk injects push config (-c/--config-env remote.*.push|mirror, GIT_CONFIG_* env), N1-167 SEC-1."""
    return any(GIT_CONFIG_ENV_RE.match(t) or (CONFIG_PUSH_RE.match(t) and tokens[i - 1] in ("-c", "--config-env")) or
               (t.startswith("--config-env=") and CONFIG_PUSH_RE.match(t[13:])) for i, t in enumerate(tokens))


def _is_merge(tokens, api_hit, default, cwd, push_ok=False):
    """One chunk starting at a gh/git/curl/wget token in command position. push_ok: git.directPush (N1-167)."""
    if tokens[0] in ("curl", "wget"):
        return api_hit
    pos, git_cwd = _positionals(tokens[1:], GH_VALUE_FLAGS if tokens[0] == "gh" else GIT_VALUE_FLAGS)
    if tokens[0] == "gh":
        return pos[:2] == ["pr", "merge"] or (pos[:1] == ["api"] and api_hit)
    if pos[:1] != ["push"]:
        return False
    args = tokens[tokens.index("push") + 1:]
    if any(len(a) > 3 and any(f.startswith(a) for f in ("--all", "--mirror", "--branches")) for a in args):
        return True
    refs, _ = _positionals(args, PUSH_VALUE_FLAGS)
    # --repo names the remote, so every positional is a refspec (Codex High)
    if not any(a == "--repo" or a.startswith(("--rep=", "--repo=")) for a in args):
        refs = refs[1:]
    if any("*" in r or r.lstrip("+") == ":" for r in refs):
        return True
    base = cwd or os.getcwd()
    push_dir = os.path.join(base, git_cwd) if git_cwd else base
    # directPush (N1-167 SEC-4) lifts only ordinary pushes: force (+ref, -f, --force*) and delete (:ref, -d, --delete) stay denied
    if push_ok and not (any(r.startswith(("+", ":")) for r in refs) or any(_destructive_flag(a) for a in args)
                        or any(len(a) > 3 and "--prune".startswith(a) for a in args) or _config_push(tokens)
                        # a bare push follows remote.*.push|mirror from repo config, so those stay denied (Codex High)
                        or (not refs and _repo_push_config(push_dir))):
        return False
    target = re.compile(r"(?:^|:)(?:refs/heads/)?%s$" % re.escape(default), re.I)
    if any(target.search(r.lstrip("+")) for r in refs):
        return True
    if not all(r in ("HEAD", "@") for r in refs):
        return False
    branch = _current_branch(push_dir)
    return bool(branch) and branch.lower() == default.lower()


def _leaf(w):
    """Last path segment; a Windows drive path (`C:\\x\\bash.exe`) splits on backslash and slash (N1-809)."""
    return re.split(r"[\\/]" if re.match(r"[A-Za-z]:\\", w) else "/", w)[-1]


def _commands(command, programs=PROGRAMS):
    """Token lists, one per `programs` word in command position (outer + latest nested; linear, SEC-22)."""
    command = REDIR_RE.sub(" ", command)
    command = re.sub(r"[$<>]\(|`", f" {SUBST} ", command)
    command = re.sub(r"[$@]\{|[()<>]", " ", command)
    for segment in SEGMENT_RE.split(command):
        outer = inner = None
        at_cmd, wrapper, skip, lead = True, None, 0, 0
        # Backstop: the first gh/git/curl/wget eaten as a flag value or NEWROOT also starts a shadow
        # chunk to segment end, so a wrong flag table fails toward deny (one per segment: linear).
        # ponytail: only the first such token; a later one after a genuine `-u git` is not re-read.
        shadow = None
        envs = []  # GIT_CONFIG_* assignments before git (N1-167 SEC-1)
        for tok in segment.split():
            start = None
            if tok == SUBST:
                at_cmd, wrapper, skip, lead = True, None, 0, 0
                continue
            if at_cmd:
                # an option (incl. attached `--chdir=/x/nice`, `-C/x/env`) is never a program or wrapper
                name = "" if tok.startswith(("-", "+")) else _leaf(tok).lower()
                name = name[:-4] if name.endswith(".exe") else name
                if skip or (lead and not tok.startswith("-")):
                    if skip:
                        skip -= 1  # operand of a wrapper value flag; the command still follows
                    else:
                        lead -= 1  # chroot NEWROOT (`+r` included: only `-` starts an option)
                    start = name if name in programs and shadow is None else None
                elif lead and tok == "--":
                    skip, lead = 1, lead - 1  # after `--` the next word is NEWROOT whatever its prefix
                elif name in programs:
                    # GIT_CONFIG_* assignments before git become -c pairs so _config_push sees them (SEC-1)
                    head = [name] + [x for e in envs for x in ("-c", e)] * (name == "git")
                    if outer is None:
                        outer = head
                    else:
                        if inner:
                            yield inner
                        inner = head
                    at_cmd = False
                    if shadow is not None:
                        shadow.append(tok)  # outer/inner hold it via head; the shadow must too (N1-174)
                    continue
                elif name in WRAPPERS:
                    wrapper, lead = name, LEADING_POSITIONALS.get(name, 0)
                elif wrapper and tok.startswith(("-", "+")):
                    skip = (shell_operands(tok) if wrapper in ("bash", "rbash", "sh") else 0) or int(
                        _needs_value(WRAPPER_VALUE_FLAGS.get(wrapper, ()), tok, ATTACHED_FLAGS.get(wrapper, ()),
                                     WRAPPER_NOVALUE_LONGS.get(wrapper, ())))
                elif not (wrapper and DURATION_RE.match(tok)):
                    if ASSIGN_RE.match(tok) and GIT_CONFIG_ENV_RE.match(tok):
                        envs.append(tok)
                    at_cmd = bool(ASSIGN_RE.match(tok))
            for chunk in (outer, inner, shadow):
                if chunk is not None:
                    chunk.append(tok)
            if start:
                shadow = [start]
        for chunk in (outer, inner, shadow):
            if chunk:
                yield chunk


def _is_true(config: dict, block: str, key: str) -> bool:
    section = config.get(block)
    return isinstance(section, dict) and section.get(key) is True


def _unattended() -> bool:
    """Queue or headless run, read from the hook's own env (a command's `env -u` cannot change it)."""
    return bool(os.environ.get("N1_QUEUE_RUN_ID")) or os.environ.get("N1_HEADLESS") == "1"


def merge_authorized(config: dict) -> bool:
    """Mirror of n1_merge_authorized (lib/config.sh, N1-146): mergeOnFinish true, plus fullAuto when unattended."""
    if not _is_true(config, "finishWork", "mergeOnFinish"):
        return False
    return not _unattended() or _is_true(config, "autonomy", "fullAuto")


def _command(payload):
    tool_input = payload.get("tool_input")
    tool_input = tool_input if isinstance(tool_input, dict) else {}
    command = tool_input.get("command") or tool_input.get("cmd")
    if isinstance(command, list):
        command = " ".join(str(c) for c in command)
    return command if isinstance(command, str) else None


# N1-392: also no push and no PR comment, in every tail-worker mode (gh pr edit stays allowed: finish-mode deployment ticking) (codex-triage hands its file to the orchestrator). Best effort like the rest of this regex. N1-641: n1-release/n1-clean match only as a claude spawn or in command position, not as a mention. N1-799: the generic git option is -[\w-]+, the same strings as --?[\w-]+ but one parse per token (the old form backtracked 2^n on a --word chain and a hook timeout fails open).
TAIL_DENY_RE = re.compile(r"\bn1_(active_run_clear|active_run_clear_if|finish_cleanup|clean_ticket|containers_teardown|merge_authorized|orca_rm)\b|\b(?:claude|n1_headless_cmd|n1_bg_launch_cmd)\b[^;&|]*\bn1-(?:release|clean)\b|(?:^|[;&|\n])[ \t]*n1-(?:release|clean)\b|\bn1_orca(_rm|_handoff)?\b|\bn1_spawn_worker\b|ORCA_CLI_COMMAND|\borca\b[\s\S]*\bworktree\s+(rm|remove)\b|\bgit(?:\s+(?:-[Cc]\s+(?:\x22[^\x22]*\x22|\x27[^\x27]*\x27|[^\s\x22\x27-])\S*|--(?:git-dir|work-tree|namespace|config-env|exec-path|super-prefix|attr-source)\s+(?:\x22[^\x22]*\x22|\x27[^\x27]*\x27|[^\s\x22\x27-])\S*|-[\w-]+(?:=\S+)?))*\s+push\b|\bgh\s+pr\s+comment\b")


# Bash text of an Orca child (best effort, accidental tamper only, like TAIL_DENY_RE: an obfuscated command is
# invisible to a hook, only the file tools are exact). Anchored to the identity dirs under an N1 home (the resolved
# path, $N1_HOME or ~/.n1/<slug>), so plain mentions of "sessions" or "/queue" are allowed. Also the N1_ORCA_SENTINEL var.
def _identity_re(home: str):
    return re.compile(r"N1_ORCA_SENTINEL|(?:%s|\$\{?N1_HOME\}?|\.n1/[^/\s]+)/queue/(?:sentinels|sessions|\w*\*|[^/\s]+/\.stop)|N1_QUEUE_DIR\}?/\.stop" % re.escape(home), re.I)


FILE_TOOL_KEYS = ("file_path", "notebook_path", "path")


def sentinel_deny(payload: dict) -> int:
    """SEC-2: an Orca queue child (N1_ORCA_SENTINEL, set only by n1_orca_child_env) may not touch the runner-owned
    identity files: <n1-home>/queue/sentinels and queue/sessions, and the user-confirmed stop marker
    <n1-home>/queue/<id>/.stop (N1-268), via Bash text or a file tool's resolved path."""
    sentinel = os.environ.get("N1_ORCA_SENTINEL")
    if not sentinel:
        return 0
    cmd = _command(payload) or ""
    home = os.path.dirname(os.path.dirname(os.path.dirname(sentinel)))
    hit = False
    for h in {home, os.path.dirname(os.path.dirname(os.path.dirname(os.path.realpath(sentinel))))}:
        hit = hit or any(_identity_re(h).search(text) for text in (cmd, re.sub(r"[\"'\\]", "", cmd)))
    tool_input = payload.get("tool_input")
    if not hit and isinstance(tool_input, dict):
        qdir = os.path.dirname(os.path.dirname(os.path.realpath(sentinel)))
        cwd = payload.get("cwd") if isinstance(payload.get("cwd"), str) else os.getcwd()
        for key in FILE_TOOL_KEYS:
            path = tool_input.get(key)
            if isinstance(path, str) and path:
                real = os.path.realpath(os.path.join(cwd, os.path.expanduser(path)))
                hit = hit or any(real == d or real.startswith(d + os.sep) for d in (qdir + "/sentinels", qdir + "/sessions"))
                hit = hit or (os.path.basename(real) == ".stop" and os.path.dirname(os.path.dirname(real)) == qdir)
    if hit:
        sys.stderr.write("N1: queue children may not touch the runner's identity files (queue/sentinels, queue/sessions, the .stop marker)\n")
        return 2
    return 0


# N1-474: persona denies are matched on command words (plus redirections onto the pointer), not text: _commands tokenizes
# (linear, no backtracking regex), so paths and commit text that mention a denied name pass while wrappers (env, sudo,
# timeout with options, bash -c, eval, xargs, ...) and $( ) are read like any command. _worker_sink adds, for restricted
# workers only, a read of text handed to another interpreter (every word a command). Best effort: a later line of a
# multi-line commit message (heredoc body line) that starts with a denied name, and quoted `|`/`;`/`&` before one, still match
# (fail toward deny).
# Same-command variable command words (`f=n1_x; $f`) are resolved by _var_views (N1-773). Residual (not closable by text matching): a value from `read`, `$(..)`, `printf -v`, `for B in ...` loop variables, namerefs, an earlier command or a file, and a value that still holds `$` or a backtick after expansion (`${X:-y}` with a runtime-only X, `$'\x24'`).
# Also not closable: script indirection (`bash script.sh`), interpreter code built at runtime, other file-removal routes (`mv` of an
# ancestor under a variable, `git clean`), and a nested `claude` session without -p/--print.
# N1-435 SEC-1: pr-worker keeps feature push, gh pr create and gh pr comment; merges and default-branch pushes are denied
# by the generic gate in merge_deny; --confirmed only as an n1_review_pin argument.
_PR_N1_DENIED = {"n1_active_run_clear", "n1_active_run_clear_if", "n1_finish_cleanup", "n1_clean_ticket", "n1_containers_teardown",
                 "n1_merge_authorized", "n1_orca_rm", "n1_step_begin", "n1_step_end", "n1_orca", "n1_orca_handoff",
                 "n1_spawn_worker"}
_POINTER_NAMES = ("active-run.s0.json", "s0.s-pr.json", "/h/.n1/s0/active-run.s0.json")
_CD_OPERAND_RE = re.compile(r"\b(?:cd|pushd)\s+(?:-\S+\s+)*(\S*[\[{*?]\S*)")  # a cd/pushd operand with a glob, brace or bracket (SEC-7)
_CD_N1_RE = re.compile(r"\b(?:cd|pushd)\s+\S*(?:\.n1|N1_HOME)")
_FIND_WRITE_RE = re.compile(r"\s-(?:delete|exec|execdir|ok|okdir|fprint0?|fprintf|fls)\b")
_POINTER_MUTATORS = {"rm", "mv", "unlink", "truncate", "ln", "shred", "cp", "tee", "dd", "install", "rsync",
                     "tar", "bsdtar", "unzip", "cpio", "pax"}  # N1-840 SEC-5: archivers delete (--remove-files) and plant symlinks
WORKER_PROGRAMS = frozenset(_PR_N1_DENIED | _POINTER_MUTATORS | {"n1_review_pin", "git", "orca", "claude", "sed", "find"})
_WORKTREE_RM_RE = re.compile(r"git\s+(?:(?:-[cC]\s+\S+|--[\w-]+=\S+)\s+)*(?:worktree\s+(?:rm|remove)|branch\s+(?:-\w*[dD]\w*|--delete))\b")
_POINTER_REDIR_RE = re.compile(r">[|&]?\s*[^\s;&|>]*(?:active-run|preamble\.sh)")  # pointer or preamble trampoline (N1-824); no overlapping quantifiers: linear (SEC-6)
_REDIR_TARGET_RE = re.compile(r">[|&]?\s*([^\s;&|>]*[*?\[][^\s;&|>]*)")  # N1-824 CR-1: glob-spelled redirect target
_PREAMBLE_WRITER_RE = re.compile(r"(?:^|[\s/])(?:python[\w.]*|perl|ruby|node(?:js)?|[gm]?awk|curl|wget)\s")  # N1-824 CR-2: stage that can write a file
_SEP_KEEP_RE = re.compile(r"([;&|\n])")
_SHELLS = {"sh", "bash", "rbash", "dash", "zsh", "ksh", "source", "."}
_INTERPS = {"perl", "ruby", "node", "nodejs", "awk", "gawk", "mawk", "claude"}
_SINK_WRAPPERS = {"env", "command", "exec", "sudo", "doas", "time", "nohup", "xargs", "timeout", "nice", "ionice", "stdbuf", "setsid"}
_LEADING = {"{", "(", "!", "if", "then", "else", "elif", "do", "while", "until"}
_IN_N1_RE = re.compile(r"\.n1\b|N1_HOME|active-run")
_DELETES_RE = re.compile(r"remove|unlink|rmtree|rename|move|delete")
_PROGRAM_TEXT_RE = re.compile(r"\b(?:gh|git|curl|wget)\b|n1_\w+")
_PLAIN_GLOB_RE = re.compile(r"(?:[^\[\]]|\[!?[A-Za-z0-9._-]+\])*")  # disjoint first chars: linear
_BRACE_BODY_RE = re.compile(r"\{([^{}]*)\}")


def _odd_bracket(s: str) -> bool:
    """A `[` that closes later and is not a plain set: the whole operand must be non-bracket characters and plain sets, matched
    left to right. Anything else (`^` negation, nested `[`, POSIX class, collating symbol, `\\]`, leading `]`...) may be read
    differently by fnmatch and bash, so it fails closed (N1-723, N1-766)."""
    i = s.find("[")
    return i >= 0 and "]" in s[i:] and _PLAIN_GLOB_RE.fullmatch(s) is None


def _brace_group(s: str) -> bool:
    """A `{a,b}` or `{a..b}` group (linear: SEC-8)."""
    return any("," in g or ".." in g for g in _BRACE_BODY_RE.findall(s))


def _glob_hits(pat: str, names=_POINTER_NAMES) -> bool:
    """fnmatch.translate is quadratic on `[[[[`: an over-long glob operand is a deny for restricted workers (CR-14). fnmatch has
    no POSIX classes and reads `[^a]` and `\\c` literally, so a backslash beside a glob char and any bracket token that is not a plain set (not only POSIX classes) is a deny (N1-766)."""
    return len(pat) > 256 or ("\\" in pat and re.search(r"[*?\[]", pat) is not None) or _odd_bracket(pat) or _brace_group(pat) or any(fnmatch.fnmatch(f, pat) for f in names)


_HEREDOC_RE = re.compile(r"<<(-?)[ \t]*(?:'([^'\n]*)'|\"([^\"\n]*)\"|\\?([^\s;&|<>()'\"\\$`#][^\s;&|<>()'\"\\$`]*))")
_ARITH_BRACKET_RE = re.compile(r"[\w \t+\-*/%<>&|^!~=?:,.]*")  # N1-810: plain `$[ .. ]` arithmetic content (no quote, `$`, paren, `[`, `\`, backtick, `#`, `;`, newline)


def _lex(cmd: str, sep: str = ";", bodies=None, names=_POINTER_NAMES, nojoin=None):
    """(masked, ok). Whitespace and separators inside quoted spans masked, so `FOO="a b" n1_step_end` keeps one assignment word.
    Length-preserving. A small quote-aware scanner that follows bash where the views could otherwise desync (N1-643): `\\x` is a
    literal pair, `\"` does not close, `$(..)` inside double quotes is code scanned as such (its `$(` and `)` become stage
    separators (a space for the quote touching them; `sep=" "` keeps the substitution inside its outer command's arguments, the second view), its own quoted words are masked), `${..}` inside double quotes is one masked span with nested quotes, an
    unquoted `#` word comment and heredoc bodies are skipped. ok is False where the text cannot be trusted (fail closed): an
    unterminated quote or substitution, an unterminated `$'..'` (ANSI-C, `\\'` does not close it), a backtick or `#` or `<<` inside a substitution, an unclosed top-level backtick, `<<`/`<<<` or `\\\\`/`\\$` inside one, a quote, comment or heredoc body that crosses its closing backtick, a heredoc body starting inside one, or an escaped-backtick span whose unescaped text does not lex (N1-774), a heredoc without its
    delimiter line, a heredoc in a command that also uses `((`, a `$[ .. ]` (also inside `".."` and `"${..}"`) without `]` or with content other than plain arithmetic (N1-810; a plain `$[ .. ]` is skipped as arithmetic, so its `<<` is a shift), a quote or `case` where bash differs (`'` in `"${..}"`, `case` in
    `$(..)`), a comment or heredoc body that names active-run, N1_HOME or .n1 (quotes and backslashes stripped), a comment
    holding a quote and `;`, `&` or `|`, an unquoted-delimiter heredoc body holding `$(` or a backtick (N1-722), a bracket class (`[[:alpha:]]`, `[![:digit:]]`) or brace-glob (`{a,}ctive*`), a glob word
    matching a pointer name in a comment or unquoted-delimiter heredoc body (N1-723).
    `nojoin` (optional list) collects the (start, end, inner_shell_joins) spans where bash keeps a backslash-newline: a comment, `'..'`, `$'..'`
    and a quoted-delimiter heredoc body (N1-775, read by _join_lines)."""
    n, out = len(cmd), list(cmd)
    st = {"bad": False, "arith": False, "doc": False, "esc": -1}

    def mask(a, b):
        for k in range(a, b):
            if re.match(r"[\s;&|()<>`$]", out[k]):
                out[k] = "\x01"

    def sq(i):
        j = cmd.find("'", i + 1)
        if j < 0:
            st["bad"] = True
            return n
        mask(i, j + 1)
        if nojoin is not None:
            nojoin.append((i, j + 1, True))
        return j + 1

    def ansi(i):
        k = i + 2
        while k < n and cmd[k] != "'":
            k += 2 if cmd[k] == "\\" else 1
        if k >= n:
            st["bad"] = True
            return n
        mask(i, k + 1)
        if nojoin is not None:
            nojoin.append((i, k + 1, True))
        return k + 1

    def skipped(a, b, comment=False, live=False):
        """Text the scanner skips (comment, heredoc body) is not trusted: naming the run pointer or N1_HOME there is a deny.
        N1-722: the skipped span stays unmasked in the views, so a quote holding `;`, `&` or `|` in a comment span would split
        a command the views must keep whole (bash can run it: `\\ #` is a word, not a comment), and an unquoted-delimiter
        heredoc body runs its `$(..)` and backticks: both are a deny. N1-723: in a comment or unquoted-delimiter body a glob
        word matching a pointer name (`act*`, `*.json`), a bracket class (`[[:alpha:]]`, `[![:digit:]]`, `[[=a=]]`) or a brace group beside a glob char (`{a,}ctive*`) is a deny too; quoted-delimiter bodies (PR prose) are not glob-checked."""
        text = cmd[a:b]
        if _IN_N1_RE.search(re.sub(r"[\"'\\]", "", text)):
            st["bad"] = True
        if comment or live:  # words as bash resolves them: quotes and backslashes gone, split at separators, `{a,b}` parts (SEC-1)
            plain = re.sub(r"[\"']", "", text)  # backslashes kept so an escaped separator stays inside its word
            if any(_odd_bracket(t) for t in re.findall(r"\S+", plain.replace("\\", ""))) or any(  # a non-plain bracket (a `=` or `;` inside it splits words) or a brace group beside a glob char fails closed
                    re.search(r"[*?\[]", w) and (_odd_bracket(x) or _brace_group(w) or _glob_hits(w.rsplit("/", 1)[-1], names))
                    for x, w in ((x, x.replace("\\", "")) for x in re.findall(r"(?:\\.|[^\s;&|()<>=\\])+", plain))):
                st["bad"] = True
        if comment and re.search(r"[\"']", text) and re.search(r"[;&|]", text):
            st["bad"] = True
        if live and ("$(" in text or "`" in text):
            st["bad"] = True

    def arith(k):
        # N1-810: legacy `$[ .. ]` arithmetic (also inside "..." and "${..}"). bash ends it at the first `]` when the content has no
        # nested `[`, quote or substitution, so a `<<` inside is a shift, not a heredoc. Other content, or no `]`, fails closed
        j = cmd.find("]", k + 2)
        if j < 0 or not _ARITH_BRACKET_RE.fullmatch(cmd, k + 2, j):
            st["bad"] = True
        return n if j < 0 else j + 1

    def brace(k, subs):
        depth = 1
        while k < n:
            c = cmd[k]
            if c == "\\":
                k += 2
            elif cmd.startswith("$$", k):
                k += 2  # N1-810: bash reads `$$` (PID) as one token, so a `$` after it opens no construct
            elif cmd.startswith("$[", k):
                k = arith(k)
            elif c == "'" or c == "`" or cmd.startswith("$'", k):
                st["bad"] = True  # a literal quote in bash inside "${..}": cannot be tracked as a span (CR-3)
                return n
            elif c == '"':
                k = dq(k)
            elif cmd.startswith("$(", k):
                e = code(k + 2, True)
                subs.append((k, e))
                k = e
            elif c in "{}":
                depth += 1 if c == "{" else -1
                k += 1
                if depth == 0:
                    return k
            else:
                k += 1
        st["bad"] = True
        return n

    def dq(i):
        k, subs = i + 1, []
        while k < n and not st["bad"]:
            c = cmd[k]
            if c == "\\":
                k += 2
            elif c == '"':
                break
            elif c == "`":
                st["bad"] = True
            elif cmd.startswith("$$", k):
                k += 2  # N1-810: `$$` pair, see brace()
            elif cmd.startswith("$[", k):
                k = arith(k)
            elif cmd.startswith("$(", k):
                e = code(k + 2, True)
                subs.append((k, e))
                k = e
            elif cmd.startswith("${", k):
                k = brace(k + 2, subs)
            else:
                k += 1
        else:
            st["bad"] = True
            return n
        j, keep = k + 1, set()
        for a, e in subs:
            keep.update(range(a, e))
        mask_ranges = [x for x in range(i, j) if x not in keep]
        for x in mask_ranges:
            if re.match(r"[\s;&|()<>`$]", out[x]):
                out[x] = "\x01"
        for a, e in subs:
            out[a], out[a + 1], out[e - 1] = sep, " ", sep
            if a == i + 1:
                out[i] = " "
            if e == k:
                out[k] = " "
        return j

    def code(i, sub):
        depth, pending, close = 0, [], -1  # close: index of the closing backtick of the open top-level span (N1-774)
        while i < n and not st["bad"]:
            if 0 <= close < i:  # a quote, `$'..'`, comment or heredoc body jumped over bash's closing backtick (SEC-2, CR-1)
                st["bad"] = True
                break
            c = cmd[i]
            if c == "\\":
                # a `#` right after an escaped character is part of a word, not a comment. A line continuation is removed by
                # bash first, so it carries the word state of the character before it: `a \`+newline+`#` is a comment (N1-775)
                if cmd[i + 1:i + 2] != "\n" or st["esc"] == i or (i > 0 and cmd[i - 1] not in " \t\n;&|()"):
                    st["esc"] = i + 2
                i += 2
            elif c == "'":
                i = sq(i)
            elif c == '"':
                i = dq(i)
            elif cmd.startswith("$$", i):
                i += 2  # N1-810: `$$` (PID) is one token in bash: the next `'`, `[` or `(` is plain, not `$'`, `$[` or `$(`
            elif cmd.startswith("$'", i):
                i = ansi(i)
            elif sub and c == "`":
                st["bad"] = True
            elif c == "`":
                if i == close:  # bash's closing backtick, reached in step with the scan
                    close = -1
                else:  # an opening top-level backtick: bash ends it at the first unescaped backtick (N1-774)
                    k = i + 1
                    while k < n and cmd[k] != "`":
                        if cmd[k] == "\\" and cmd[k + 1:k + 2] in ("\\", "$"):
                            st["bad"] = True  # bash unescapes `\\` and `\$` here before parsing, so the scan would read other text (SEC-1)
                        k += 2 if cmd[k] == "\\" else 1
                    if k >= n or "<<" in cmd[i + 1:k]:
                        st["bad"] = True  # unclosed, or a heredoc / here-string whose body span bash scopes differently
                    if "\\`" in cmd[i + 1:k] and not _lex(cmd[i + 1:k].replace("\\`", "`"), names=names)[1]:
                        st["bad"] = True  # bash unescapes `\`` to a live nested substitution; the unescaped text must lex (SEC-4)
                    close = k
                i += 1
            elif c == "#" and i != st["esc"] and (i == 0 or cmd[i - 1] in " \t\n;&|()"):
                if sub:
                    st["bad"] = True
                e = cmd.find("\n", i)
                e = n if e < 0 else e
                skipped(i, e, comment=True)
                if nojoin is not None:
                    nojoin.append((i, e, False))
                i = e
            elif sub and re.match(r"case\b", cmd[i:i + 5]) and (i == 0 or cmd[i - 1] in " \t\n;&|("):
                st["bad"] = True  # a `case` pattern `)` would end the substitution early (SEC-6)
            elif sub and c in "()":
                if c == ")" and depth == 0:
                    return i + 1
                depth += 1 if c == "(" else -1
                i += 1
            elif cmd.startswith("$[", i):
                i = arith(i)
            elif cmd.startswith("<<<", i):
                i += 3
            elif cmd.startswith("<<", i):
                m = _HEREDOC_RE.match(cmd, i)
                if m and not sub:
                    if m.end() < n and cmd[m.end()] not in " \t\n;&|<>)":
                        st["bad"] = True  # `<<E"O"F`, `<<+(a)` (extglob): bash ends the body at another word than the one waited for
                    quoted = m.group(2) is not None or m.group(3) is not None or "\\" in m.group(0)
                    pending.append((m.group(1) == "-", next(g for g in m.groups()[1:] if g is not None), not quoted))
                    st["doc"] = True
                else:
                    st["bad"] = True  # no parsable delimiter (`<<$X`, `<<` at end) or `<<` in a substitution
                i = m.end() if m else i + 2
            elif pending and cmd[i:i + 2] in ("<(", ">(", "$(", "${"):
                # N1-812: a `\n` inside `<(..)`/`>(..)`/`$(..)`/`${..}` is not the end of the line that holds the pending heredoc
                # (bash starts the body after the closing bracket), and bash reads `<<E<(a)` as the one delimiter word `E<(a)`
                st["bad"] = True
            elif c == "\n" and pending:
                if close >= 0:
                    st["bad"] = True  # a heredoc body starting inside an open top-level span is never a body in bash (CR-1, SEC-3)
                    break
                i += 1
                for dash, word, live in pending:
                    body = i
                    while True:
                        ls, e = i, cmd.find("\n", i)
                        line = cmd[i:n if e < 0 else e]
                        i = n if e < 0 else e + 1
                        while live and e >= 0 and (len(line) - len(line.rstrip("\\"))) % 2 and i < n:
                            # bash joins backslash-newline in an unquoted-delimiter body before it compares the delimiter (N1-775)
                            e = cmd.find("\n", i)
                            line = line[:-1] + cmd[i:n if e < 0 else e]
                            i = n if e < 0 else e + 1
                        if (line.lstrip("\t") if dash else line) == word:
                            break
                        if e < 0:
                            st["bad"] = True
                            return n
                    skipped(body, i, live=live)
                    if bodies is not None:
                        bodies.append((body, i))
                    if nojoin is not None and not live:
                        # a shell reading the body joins it, so the quote-joined view does too (CR-1); the delimiter line and the
                        # backslash-newline before it stay (joining them would swallow the delimiter)
                        k = max(body, ls - 2)
                        nojoin.extend([(body, k, True), (k, i, False)])
                pending = []
            else:
                st["arith"] = st["arith"] or cmd.startswith("((", i)
                i += 1
        if sub or pending or close >= 0:
            st["bad"] = True
        return n

    try:
        code(0, False)
    except RecursionError:  # deep nesting: fail closed, never raise (SEC-3)
        st["bad"] = True
    return "".join(out), not st["bad"] and not (st["arith"] and st["doc"])


def _mask(cmd: str) -> str:
    return _lex(cmd)[0]


_CONT_RE = re.compile(r"\\[\s\S]")


def _join_lines(cmd: str, quotes: bool = False):
    """N1-775: (text, ok). Remove backslash-newline where bash joins lines: not inside a comment, `'..'`, `$'..'` or a
    quoted-delimiter heredoc body, and not after an escaped backslash (`\\\\` then newline; `\\x` is read as a pair). The
    spans come from one _lex pass over the raw text. ok is False when the raw text does not lex: text is then the old
    unconditional join and _worker_deny_inner denies (every worker deny path reaches it). `quotes` also joins inside `'..'` and
    `$'..'`: the extra deny view for text an inner shell reads (`bash -c '..'`, `eval '..'`, `echo '..' | bash`), which joins it."""
    if "\\\n" not in cmd:
        return cmd, True
    spans: list = []
    if not _lex(cmd, nojoin=spans)[1]:
        return cmd.replace("\\\n", ""), False
    out, last = [], 0
    for a, b in sorted((a, b) for a, b, q in spans if not (quotes and q)) + [(len(cmd), len(cmd))]:  # sorted: a misordered span would duplicate text (SEC: never raise or mis-slice)
        out.append(_CONT_RE.sub(lambda m: "" if m.group() == "\\\n" else m.group(), cmd[last:a]))
        out.append(cmd[a:b])
        last = b
    return "".join(out), True


def _unbalanced(cmd: str, names=_POINTER_NAMES) -> bool:
    """Restricted workers: the text the views were built from cannot be trusted (see _lex), so deny.
    Known false denies: a quoted or `$'..'` backslash-newline that an inner shell would join and that names a denied command
    (`echo 'n1_review_pin x \\<newline>--confirmed'`, N1-775), a backtick, comment or `case` inside `"$(..)"`, a heredoc in a command that also uses `((`, an
    arithmetic shift `<<` (read as a heredoc without a body), a `$[ .. ]` whose content holds a quote, `$`, paren, `[`, backslash, backtick, `#` or `;`, or has no `]` (N1-810; a plain `$[ 1 << 2 ]` is allowed), any `<<` or `<<<`, `\\\\` or `\\$` inside a top-level backtick substitution, a quote, comment or heredoc body crossing its closing backtick, a heredoc body starting inside one, or an escaped-backtick span whose unescaped text does not lex
    (N1-774), a comment holding a quote and `;`, `&` or `|`
    (`# it's done; next`), an unquoted-delimiter heredoc body holding `$(` or a backtick (even an escaped `\\$(`) (N1-722),
    a bracket class (`[[:alpha:]]`), a brace-glob (`{a,}ctive*`) or a glob word matching a pointer name (`*`, `act*`, `*.json`) in a comment or unquoted-delimiter heredoc body (N1-723).
    _doc_views adds (N1-781): an unlexable heredoc body read by anything but a literal receiver (`X=1 cat`, `/bin/cat`,
    `git -C p commit -F-`, `gh -R o/r pr create --body-file -`, a future receiver: add it to _literal_receiver then)."""
    return not _lex(cmd, names=names)[1]


def _glob_word(masked: str) -> bool:
    """Some word of the command is a glob matching a pointer file name (`find ~ -name 'act*' | xargs rm`)."""
    return any(re.search(r"[*?\[]", w) and _glob_hits(w.strip("\"'\x01").rsplit("/", 1)[-1]) for w in masked.split())


_REDIR_SPLIT_RE = re.compile(r"((?<!\S)(?:\d+|\{\w+\}))?(<<<|<<-?|<>|&>>?|[<>]&|>>|>\||<|>)")
_REDIR_WORD_RE = re.compile(r"(?:\d+|\{\w+\})?(?:<<<|<<-?|<>|&>>?|[<>]&|>>|>\||<|>)$")


def _stage_words(stage: str):
    """Words of a stage without redirections (SEC-6): `bash<<'E'`, `<<'E' bash` and `2>/dev/null bash` have the command word
    `bash`. Operators glued to a word are split; each operator and its target word are dropped. Falls back to the raw words
    when nothing else is left (`> >(bash)`)."""
    out, skip = [], False
    for w in _REDIR_SPLIT_RE.sub(r" \1\2 ", stage).split():
        if skip:
            skip = False
        elif _REDIR_WORD_RE.match(w):
            skip = True
        else:
            out.append(w)
    return out or stage.split()


def _worker_sink(masked: str, spans=None) -> int:
    """Restricted workers only. 0 nothing; 1 the command hands text to another interpreter (| bash, |& bash, bash <<<,
    source <(..), >(bash), eval $(..), find -exec, python -c or a heredoc, git alias !cmd, case arms): read every word as a
    command; 2 deny outright (claude -p, an interpreter that deletes under .n1, xargs feeding a pointer mutator).
    Linear (SEC-10): every stage fact is one str op or non-nested regex over the stage, computed once per stage, and the
    whole-command facts once; the per-word loop is set lookups only. Separators inside quotes are masked.
    `spans` (optional list) collects the (start, end) offsets of each flagged stage and the pipe chain feeding it: the only text
    to read as code, so neighboring commands keep command-position matching (a heredoc flags the whole command)."""
    # N1-775: callers pass masked text already joined by _join_lines; a backslash-newline left here is one bash keeps
    # (comment, quoted body, after `\\\\`), so no second join (it would also misalign the span offsets, SEC-9)
    masked = re.sub(r"(?<=[<>])&|&(?=>)", " ", masked)  # `2>&1` and `&>f` are redirections, not stage separators (same length)
    res = 0
    in_n1 = _IN_N1_RE.search(masked) is not None
    whole_del = in_n1 and _DELETES_RE.search(masked) is not None
    whole_prog = _PROGRAM_TEXT_RE.search(masked) is not None
    glob_word = None  # lazy: one whole-command scan at most
    parts = _SEP_KEEP_RE.split(masked)
    pend, prev_empty, prev_sep = False, True, ""
    offs, pstart = [0], 0
    for part in parts:
        offs.append(offs[-1] + len(part))
    for i in range(0, len(parts), 2):
        stage = parts[i]
        hit = False
        if i:
            sep = parts[i - 1]
            if sep == "|":
                pend = not (prev_empty and prev_sep == "|")  # `||` is not a pipe
            elif sep == ";" or not prev_empty:
                pend = False  # `|&` and `|` + newline keep the pipe: the empty stage between does not reset it
            prev_sep = sep
        if not pend:
            pstart = offs[i]  # first stage of the current pipe chain
        piped = pend
        words = _stage_words(stage)
        k = 0
        while k < len(words) and (ASSIGN_RE.match(words[k]) or words[k] in _LEADING):
            k += 1
        prev_empty = k == len(words)
        if prev_empty:
            continue
        base = [_base(w.strip("()")) for w in words[k:]]
        cw = base[0]
        names = set(base) if cw in _SINK_WRAPPERS else {cw}
        heredoc = "<<" in stage or "<(" in stage
        if cw == "case" or ">(" in stage or (cw == "eval" and re.search(r"[$`\x01]", stage)):
            hit = True
        if names & _SHELLS and (piped or heredoc or re.search(r"\s-\w*c\b", stage)):
            hit = True  # `bash -c '...'`: the quoted payload is code whose own pipes are masked here
        if "find" in names and re.search(r"\s-(?:exec|execdir|ok|okdir)\b", stage):
            hit = True
        if "git" in names and any(w.lstrip("'\"").startswith("alias.") and w.partition("=")[2].lstrip("'\"").startswith("!") for w in words[k:]):
            hit = True
        if "xargs" in names and names & _POINTER_MUTATORS:
            if glob_word is None:
                glob_word = _glob_word(masked)
            if in_n1 or glob_word:
                return 2
        if names & _INTERPS or any(c.startswith("python") for c in names):
            hd = "<<" in stage  # code from a heredoc sits on later lines: look at the whole command
            if whole_del if hd else (_IN_N1_RE.search(stage) and _DELETES_RE.search(stage)):
                return 2
            if "claude" in names and re.search(r"\s(?:-p|--print)\b", stage):
                return 2
            if piped or (whole_prog if hd else _PROGRAM_TEXT_RE.search(stage)):
                hit = True
        if hit:
            res = 1
            if spans is not None:
                spans.append((0, len(masked)) if heredoc else (pstart, offs[i + 1]))
    return res


_GH_BODY_CMDS = {(a, b) for a in ("pr", "issue") for b in ("create", "edit", "comment")}


def _literal_receiver(words) -> bool:
    """N1-781 (D2): a program that reads a heredoc body only as data. Exact program word: no path, assignment or wrapper."""
    if not words:
        return False
    w0, rest = words[0], words[1:]
    flags, pairs = set(rest), set(zip(rest, rest[1:]))
    if w0 in ("cat", "tee", "jq"):
        return True
    if w0 == "git" and rest[:1] == ["commit"]:
        return bool({"-F-", "--file=-"} & flags or {("-F", "-"), ("--file", "-")} & pairs)
    if w0 == "gh" and tuple(rest[:2]) in _GH_BODY_CMDS:
        return bool({"-F-", "--body-file=-"} & flags or {("-F", "-"), ("--body-file", "-")} & pairs)
    if w0 == "gh" and rest[:1] == ["api"]:
        return "--input=-" in flags or ("--input", "-") in pairs
    return False


# SEC-1/SEC-5/CR-6: every alternative is anchored at a word start (linear), a listed word ends at whitespace or a separator
_REBIND_RE = re.compile(
    r"(?<![\w.-])\w[\w.-]*\s*\(\s*\)"
    r"|(?:^|[\s;&|({])(?:function|alias|hash|enable|shopt|coproc|mkfifo|mknod|exec|export|declare|typeset|local|readonly|eval|builtin|command|env"
    r"|read|readarray|mapfile|printf\s+-v)(?=[\s;&|)]|$)"
    r"|(?:^|[\s;&|({])(?:(?:PATH|BASH_ENV|ENV|SHELLOPTS)(?:\[[^]]*\])?\+?=|(?:BASH_CMDS|BASH_ALIASES)\[)")


def _base(w: str) -> str:
    w = w.strip("\"'")
    w = _leaf(w) if re.match(r"[A-Za-z]:\\", w) else w
    w = re.sub(r"[\"'\\]", "", w).rsplit("/", 1)[-1].lower()
    return w[:-4] if w.endswith(".exe") else w  # N1-809: as _commands, `bash.exe` is `bash`


# N1-792: the only source/dot operand exempt from the heredoc source check (unquoted `~` or `$HOME`, or "$HOME" where `$` is masked to \x01)
_PREAMBLE_RE = re.compile(r'(?:~|\$HOME)/\.n1/preamble\.sh|"\x01HOME/\.n1/preamble\.sh"')


def _plain_stage(words) -> bool:
    """N1-792: a stage outside the heredoc chain that cannot run a file or a stored body: exact word, no path, assignment,
    wrapper or `-c` (`git -c core.editor=..`, `git commit -e`, `git log | sed e` and `GIT_EDITOR=.. git` all deny)."""
    return bool(words) and (words[0] in ("cd", ":", "echo", "printf", "true") or (words[0] == "git" and words[1:2] == ["add"])
                            or (words[0] == "gh" and tuple(words[1:3]) in _GH_BODY_CMDS))


def _heredoc_literal_sink(masked_head: str) -> bool:
    """N1-781 (D1): True only when every stage that reads a heredoc body (a `<<` stage and every stage piped to or from it,
    `|` and `|&`; `||` is not a pipe) is a _literal_receiver without `<(`, `>(` or `$(`. Anything else, or no heredoc
    stage at all, is False: the caller then denies an unlexable body. Same stage split as _worker_sink, linear.
    N1-792: a body that reaches this check does not lex, so it may be run by anything that reads it back (a written file, a
    commit message, `git log | sed e`). Fail closed by structure: every stage outside a heredoc chain must be a _plain_stage or the
    literal preamble `source` (exact operand, first stage, followed by `;`, `&&` or a newline); no allowlist of programs."""
    masked = re.sub(r"(?<=[<>])&|&(?=>)", " ", masked_head)  # already joined by _join_lines (N1-775)
    parts = _SEP_KEEP_RE.split(masked)
    chains, cur = [], []
    pend, prev_empty, prev_sep = False, True, ""
    exempt, seen = 0, False
    for i in range(0, len(parts), 2):
        if i:
            sep = parts[i - 1]
            if sep == "|":
                pend = not (prev_empty and prev_sep == "|")
            elif sep == ";" or not prev_empty:
                pend = False
            prev_sep = sep
        if not pend and cur:
            chains.append(cur)
            cur = []
        prev_empty = not parts[i].strip()
        if prev_empty:
            continue
        words = _stage_words(parts[i])
        k = 0  # command word as in _worker_sink; `time` is a keyword that runs a builtin (`time source f`)
        while k < len(words) and (ASSIGN_RE.match(words[k]) or words[k] in _LEADING or words[k] in ("time", "-p")):
            k += 1
        if k < len(words) and _base(words[k].strip("()")).lower() in (".", "source"):
            nxt = parts[i + 1:i + 4]
            if (not seen and k == 0 and len(words) == 2 and _PREAMBLE_RE.fullmatch(words[1]) is not None
                    and (nxt[:1] in ([";"], ["\n"]) or nxt[:3] == ["&", "", "&"])):
                exempt += 1  # N1-792 SEC-5: nothing runs before it, so nothing in this command can rewrite the file it reads
                seen = True
                continue
            return False
        seen = True
        cur.append(parts[i])
    if exempt and masked.count("preamble.sh") != exempt:
        return False  # N1-792: preamble.sh named anywhere but the exempt operand (`cat > ~/.n1/preamble.sh`)
    chains.append(cur)
    if _REBIND_RE.search(masked) or any(_base(w) in (_SHELLS - {".", "source"}) | _INTERPS or _base(w).startswith("python")
                                       for w in re.findall(r"[^\s;&|<>()]+", masked)):
        return False  # SEC-1: a receiver word may be rebound to a shell in the same command (function, alias, hash, PATH, coproc)
    found = False
    for chain in chains:
        if not any("<<" in s.replace("<<<", "") for s in chain):
            if any(re.search(r"[<>]|[$\x01]\(|`", s) or not _plain_stage(_stage_words(s)) for s in chain):
                return False  # N1-792: outside the heredoc chain only a plain `cd`, `:`, `echo`, `printf`, `true`, `git add` or `gh pr|issue create|edit|comment`
            continue
        found = True
        if any(re.search(r"[<>$]\(", s) or not _literal_receiver(_stage_words(s)) for s in chain):
            return False
    # N1-792 SEC-7: a file-writing receiver (`>`, `>>`, `tee`) can write git/gh config, a hook or a filter file that a git or gh
    # stage of the same call then starts (core.editor, core.hooksPath, filter.*.clean, gh editor). Target not proven benign: deny.
    if re.search(r"(?<![\w-])(?:git|gh)(?=[\s<>;&|()]|$)", masked) and any(
            re.search(r">|(?<![\w.-])tee(?![\w.-])", s) for ch in chains if any("<<" in x.replace("<<<", "") for x in ch) for s in ch):
        return False
    return found


def _every_word(text: str) -> str:
    # [ ] and , split list-form calls (subprocess.run(["gh","pr","merge"]), system("gh","pr","merge"))
    return re.sub(r"[ \t]+", f" {SUBST} ", re.sub(r"[(){}!\[\],]", " ", text.replace("<<<", f" {SUBST} ")))


# N1-641: a find rooted only under <n1-home>/scratch cannot reach the run pointer (best effort, text only: no symlink or env
# expansion view; \x01 stands for masked `$`, whitespace and separators). Safety relies on _worker_deny denying when ANY view hits (cmd/stripped views are independent), so the masked view must never be the only check. Fail closed: no roots, any non-scratch root, any "..", any `$` or backtick after `scratch` (a variable could expand to `..`), or an -exec payload naming the home -> not scoped.
_SCRATCH_ROOT_RE = re.compile(r"^(?:[$\x01]\{?N1_HOME\}?|\S*\.n1/[^/]+)/scratch(?:/[^\s$\x01`]*)?$")


def _scratch_scoped(c, j) -> bool:
    if ".." in j or re.search(r"-(?:fprint0?|fprintf|fls|follow)\b", j):
        return False
    roots = []
    for w in c[1:]:
        if w[:1] in ("-", "(", "!"):
            break
        roots.append(re.sub(r"[\"'\\]", "", w))
    if not roots or not all(_SCRATCH_ROOT_RE.match(r) for r in roots):
        return False
    # N1-840 SEC-8: only the first action is checked below, so a second (chained `-o -exec mv ..`, also quoted `"-exec"`) is not scoped
    acts = ("-exec", "-execdir", "-ok", "-okdir")
    if sum(re.sub(r"[\"'\\]", "", w) in acts for w in c) > 1 or any(w not in acts and re.sub(r"[\"'\\]", "", w) in acts for w in c):
        return False
    for x, w in enumerate(c):
        if w in ("-exec", "-execdir", "-ok", "-okdir"):
            # -execdir/-okdir run in the matched file's parent (the home for the scratch start point itself) and a -mindepth text check is spoofable: never scoped
            # N1-840 SEC-1: only an rm/unlink payload is scoped; `-exec mv /tmp/a {} +` imports a symlink into the home.
            # (_every_word views move the payload program out of the chunk, leaving a flag or `+`; the cmd view sees it.)
            p = c[x + 1].strip("'\"") if x + 1 < len(c) else ""
            if w in ("-execdir", "-okdir") or not (p in ("rm", "unlink") or p[:1] == "-" or p == "+"):
                return False
            # find ends -exec only at `;` or at `+` directly after `{}`. A chunk cut at an escaped `;` (chained -exec follows) and a stray `+` argument are not scoped. (_every_word views drop `{}`; there a final `+` counts, the cmd view still denies the chained form.)
            return not j.rstrip().endswith("\\") and (any(c[i] == "+" and c[i - 1].strip("'\"") == "{}" for i in range(x + 2, len(c))) or (c[-1] == "+" and "{}" not in c)) and not re.search(r"active|\.n1|N1_HOME", " ".join(c[x + 1:]))
    return True


# N1-840: a literal file under <n1-home>/scratch/ or <n1-home>/memory/<ID>/ (text only, like _scratch_scoped: no symlink
# or env view). Linear split check, not a backtracking regex. Fail closed: glob, brace, bracket, comma, `$`, backtick,
# backslash, whitespace or masked \x01 anywhere; any ".."; prefix other than an unquoted `~/.n1/`, the user's absolute
# `~/.n1/` or the hook's N1_HOME override (SEC-7: a decoy `/tmp/x/.n1/` is not the home); an
# empty or `.` segment (trailing `/`, `//`); any depth other than exactly <project>/scratch/<file> or
# <project>/memory/<ID>/<file>. Depth alone does not stop a symlink pivot (rm/mv follow an intermediate `memory/<ID>`
# link); _pointer_hit keeps symlinks out of the home instead: no ln/archiver/rsync naming it, no mv/cp/install import (SEC-1).
# For rm/unlink/mv/cp the exemption holds only when every word of the chunk is such a file or a flag in _SAFE_FLAG_RE.
# N1-852: for rm/unlink only (vdir), a file directly inside a worker's own validate dir, <project>/scratch/codex-validate-<seg>/<file>.
_N1_BAD_CH_RE = re.compile(r"[\s*?\[\]{},$\x01`\\]")
_N1_VAR_FILE_RE = re.compile(r"([\"']?)[$\x01](?:N1_HOME|\{N1_HOME\})/(?:scratch/[\w-][\w.-]*|memory/[\w-][\w.-]*/[\w-][\w.-]*)\1")
_SAFE_FLAG_RE = re.compile(r"-[frRvni]+")  # N1-840: flags with no value and no link effect; `--`, -S, -t, -P, -a, -d, -s ... are not


def _user_n1() -> str:
    """N1-840 SEC-7/CR-5: the real `~/.n1` of the hook's user, absolute."""
    return os.path.join(os.path.normpath(os.path.expanduser("~")), ".n1")


def _n1_literal_file(o, vdir=False) -> bool:
    raw, o = o, re.sub(r"[\"']", "", o)
    if ".." in o or _N1_BAD_CH_RE.search(o):
        return False
    # N1-840 SEC-7/CR-5: anchored to the real home (unquoted `~/.n1/`, the user's absolute `~/.n1/`, or the hook's own
    # N1_HOME override, which is already the project dir); a decoy `/tmp/x/.n1/p/...` is not a home file
    eh, un = _env_home(), _user_n1() + "/"
    if raw[:6] == "~/.n1/":
        p, n = o[6:].split("/"), 1
    elif o.startswith(un):
        p, n = o[len(un):].split("/"), 1
    elif eh and o.startswith(eh + "/"):
        p, n = o[len(eh) + 1:].split("/"), 0
    else:
        return False
    if any(s in ("", ".") for s in p):
        return False
    return (len(p) == n + 2 and p[n] == "scratch") or (len(p) == n + 3 and p[n] == "memory") or (
        vdir and len(p) == n + 3 and p[n] == "scratch" and p[n + 1].startswith("codex-validate-"))


def _names_home(o, names=_POINTER_NAMES[:1], lit=True) -> bool:
    """Operand o can name the N1 home or a pointer file: literal, a glob, or a brace/bracket spelling of `.n1`."""
    if re.search(r"\.n1|N1_HOME", o) and (re.search(r"[*?\[]", o) or re.search(r"(?:\.n1|N1_HOME\}?)(?:/[^/]*)?/?$", o)):
        return True
    # N1-840 SEC-2: a `..` segment (also quote- or backslash-split, `.''.`) can climb from scratch/memory to the home
    if re.search(r"\.n1|N1_HOME", o) and ".." in re.sub(r"[\"'\\]", "", o).split("/"):
        return True
    if re.search(r"[*?\[]", o) and _glob_hits(o.rsplit("/", 1)[-1], (".n1",) + tuple(names)):
        return True
    # `~/.[n]1/x`, `~/.{n,}1` (N1-766 SEC-3); a literal scratch/memory file is not the home (N1-840)
    if ".n1" in re.sub(r"[{},\[\]]", "", o) and not (lit and _n1_literal_file(o, lit == "rm")):
        return True
    # a glob or brace in a directory segment can name the N1 home: `~/.[n]1/x`, `~/.{n,x}1/x`
    return any(re.search(r"[*?\[{]", g) and g.strip("*?") and _glob_hits(g, (".n1",)) for g in o.split("/")[:-1])


def _known_vars(cmd) -> frozenset:
    """N1-840 CR-3/CR-4: names whose value this command fixes: every assignment is a literal (the resolved view then
    checks the value) or names the home by text; no `$(..)`/backtick/array/append/`${X:=}` value, and the name is never
    a bare word (`for X in`, `read X`, `printf -v X`, `unset X`, `export X` make it runtime: not known, fail closed)."""
    vals: dict = {}
    for m in _VAR_ASSIGN_RE.finditer(cmd):
        v = _var_unquote(m.group(5))
        ok = not (m.group(2) or m.group(3) or m.group(4)) and cmd[m.end():m.end() + 1] not in ("`", "(") \
            and not re.search(r"[`(]", m.group(5)) and ("$" not in v or re.search(r"\.n1|N1_HOME", v))
        vals[m.group(1)] = vals.get(m.group(1), True) and bool(ok)
    return frozenset(n for n, ok in vals.items() if ok and not re.search(rf"\$\{{{n}:?=|(?<![\w${{]){n}(?![\w=])", cmd))


def _env_home() -> str:
    """N1-840 CR-4: the hook's own N1_HOME override (a path that may hold no `.n1` word); never `/` or the user home."""
    h = os.environ.get("N1_HOME") or ""
    h = os.path.normpath(h) if h.startswith("/") else ""
    return "" if h in ("/", os.path.normpath(os.path.expanduser("~"))) else h


def _pointer_hit(c, j, names=_POINTER_NAMES[:1], known=frozenset(), rt=False) -> bool:
    """Chunk c (joined j) removes, moves or rewrites the run pointer: literal name, a glob that matches it, a glob or
    the home dir itself under .n1/N1_HOME, or find/sed over it."""
    ops = [w for w in c[1:] if not w.startswith("-")]
    if c[0] in _POINTER_MUTATORS:
        if "active-run" in j or "preamble.sh" in j:  # N1-824: covers --target-directory= and $N1_HOME/.. spellings
            return True
        home = re.compile(r"\.n1|N1_HOME")
        if rt and home.search(j):  # N1-840: HOME or N1_HOME rebound in this command: `~/.n1`/`$N1_HOME` text is not the home
            return True
        # N1-840 SEC-1/SEC-5: no worker plants a symlink under .n1/N1_HOME or unpacks/syncs there (`ln`, `cp -s`,
        # rsync, archivers: member names and --remove-files are not in the text). Fail closed on any .n1/N1_HOME word.
        if (c[0] in ("ln", "rsync", "tar", "bsdtar", "unzip", "cpio", "pax")
                or c[0] == "cp" and any(re.fullmatch(r"-[^-]*s.*|--sy.*", w) for w in c[1:])) and home.search(j):
            return True
        # N1-840 SEC-1: the literal scratch/memory exemption holds for rm, unlink, mv and cp only
        if c[0] not in ("rm", "unlink", "mv", "cp") and any(".n1" in re.sub(r"[{},\[\]]", "", w) for w in c[1:]):
            return True
        # N1-840 SEC-1/SEC-4: no import into the home (a /tmp symlink moved or copied in pivots a later rm). Any option
        # outside _SAFE_FLAG_RE (`--`, -S/--suffix, -t, --sparse, -P, -a, ...) denies, so every other word is an operand
        # and none is an option argument. An operand that names neither the home nor the empty string may not come
        # before the last one that names the home; a whole `"$NAME"` operand counts only when _known_vars fixes NAME
        # (its literal value is then checked in the resolved view). A runtime value inside a home path is the residual.
        # SEC-7/CR-5: "names the home" is a real-home prefix (unquoted `~/.n1`, `$HOME/.n1`, `$N1_HOME`, the user's
        # absolute `~/.n1`, the hook's N1_HOME override), never a bare `.n1` substring: a `/tmp/x/.n1/..` source denies.
        eh, un = _env_home(), _user_n1()

        def in_home(o):
            u = re.sub(r"[\"']", "", o)
            return bool(re.match(r"[$\x01](?:N1_HOME|\{N1_HOME\})(?:/|$)|[$\x01](?:HOME|\{HOME\})/\.n1(?:/|$)", u)) \
                or o[:5] == "~/.n1" and o[5:6] in ("", "/") or any(u == h or u.startswith(h + "/") for h in (un, eh) if h)
        if c[0] in ("mv", "cp", "install") and (home.search(j) or eh and eh in j):
            if any(w.startswith("-") and not _SAFE_FLAG_RE.fullmatch(w) for w in c[1:]):
                return True
            last = max((k for k, o in enumerate(ops) if in_home(o)), default=0)
            if any(not in_home(o) and re.sub(r"[\"']", "", o) and not (
                    (m := re.fullmatch(r"[\"']?[$\x01]\{?([A-Za-z_]\w*)\}?[\"']?", o)) and m[1] in known) for o in ops[:last]):
                return True
        # N1-840: the literal scratch/memory exemption holds only when every word is a literal file there or a safe flag
        # (a `$N1_HOME` file of the same shape with literal segments is a home file too: the resolved triage move)
        # N1-852: rm/unlink also accept a file directly inside scratch/codex-validate-<seg>/; lit="rm" carries that to _names_home
        vd = c[0] in ("rm", "unlink")
        lit = c[0] in ("rm", "unlink", "mv", "cp") and all(
            _SAFE_FLAG_RE.fullmatch(w) or _n1_literal_file(w, vd) or ".." not in w and _N1_VAR_FILE_RE.fullmatch(w) for w in c[1:])
        lit = "rm" if lit and vd else lit
        # N1-824 SEC-7/CR-5: option-attached target dirs (`-tD`, `-vtD`, `--target=D`, `--t=D`) are not parsed; test every word
        return any(_names_home(o, names, lit) for o in c[1:])
    if c[0] == "sed":
        if "preamble.sh" in j:  # N1-824: no worker sed over the trampoline (-i, --in-place, w command)
            return True
        if any(re.search(r"[*?\[]", o) and _glob_hits(o.rsplit("/", 1)[-1], ("preamble.sh",)) for o in ops):  # glob-spelled target
            return True
        return "active-run" in j and re.search(r"\s(?:-\w*i|--i)|[wW](?![\w-])|[wW]active-run", j) is not None  # SEC-6/SEC-9: linear, fixed-width alternatives (w<file>, 1w<file>, --i prefixes of --in-place); "active-run" gate ties it to the pointer
    if c[0] == "find":
        if _FIND_WRITE_RE.search(j) is None:
            return False
        if re.search(r"active|\.n1|N1_HOME", j) and not _scratch_scoped(c, j):
            return True
        # a -name/-path glob that matches a pointer or marker file name (`find ~ -name 'act*' -delete`)
        return any(w in ("-name", "-iname", "-path", "-ipath") and _glob_hits(c[x + 1], _POINTER_NAMES + names)
                   for x, w in enumerate(c[:-1]))
    return False


def _doc_views(cmd: str):
    """N1-722/N1-764: every heredoc body that lexes as shell may be shell code, whatever starts the shell (`bash <<E`,
    `. /dev/stdin <<E`, `cat <<E | bash`, `$B <<E`, `builtin source /dev/stdin <<E`, `coproc bash <<E`, `{ bash; } <<E`,
    `... done <<E`): its masked and space-lexed forms are read as commands. N1-781: a body that does not lex is data only
    when every program reading it is a literal receiver (_heredoc_literal_sink on the command with its bodies cut down to the
    delimiter line, CR-4), so an apostrophe in a `gh pr create --body-file -` or `git commit -F-` body is not denied
    (N1-498); its lexable lines are joined and viewed once (SEC-4). Any other receiver (`$B`, `env cat`, a pipe into a
    shell), an interpreter sink, or an unlexable nested body is None. Too deep or over budget is None for any sink (SEC-8)."""
    bodies: list = []
    _lex(cmd, ";", bodies)
    if not bodies:
        return []
    budget = 4 * len(cmd)  # SEC-8: bound the nested-body work; over budget or too deep fails closed
    head, last, pos, blank = [], 0, 0, []
    for a, b in bodies:
        head.append(cmd[last:a])
        pos += a - last
        d = cmd[a:b].removesuffix("\n").rsplit("\n", 1)[-1]  # N1-793: one newline only, an empty delimiter line stays empty. SEC-6: the delimiter line stays while masking so the head lexes
        head.append(d + ("\n" if cmd[a:b].endswith("\n") else ""))
        blank.append((pos, pos + len(d)))
        pos += len(head[-1])
        last = b
    head.append(cmd[last:])
    masked_head = _mask("".join(head))
    parts, prev = [], 0  # SEC-2: then blank it (length-preserving), delimiter text would read as a pipe stage
    for x, y in blank:  # one pass: spans are ordered and disjoint
        parts += [masked_head[prev:x], " " * (y - x)]
        prev = y
    masked_head = "".join(parts) + masked_head[prev:]
    sink1 = _worker_sink(masked_head) == 1
    literal = None  # lazy: the receiver check runs only when some body does not lex
    docs, work = [], [(cmd[a:b], 1) for a, b in bodies]
    while work:  # nested heredocs inside a shell body are shell code too (SEC-6)
        t, depth = work.pop()
        budget -= len(t)
        if budget < 0 or depth > 8:
            return None
        t, tok = _join_lines(t, True)  # N1-775: a quoted body keeps its backslash-newlines; the shell reading it joins them, quotes included
        sub = []
        m, ok = _lex(t, ";", sub)
        if not ok or not tok:
            if literal is None:
                literal = not sink1 and _heredoc_literal_sink(masked_head)
            if depth > 1 or not literal:
                return None  # N1-781: only a literal receiver makes an unlexable body data; a nested one has no known receiver
            masks, lines = [], []
            for ln in t.split("\n"):  # SEC-4: one lex per line, the joined lexable lines are viewed once
                lm, lok = _lex(ln, ";")
                if lok:
                    masks.append(lm)
                    lines.append(ln)
            docs += ["\n".join(masks), _lex("\n".join(lines), " ")[0]]
            continue
        docs += [m, _lex(t, " ")[0]]
        work += [(t[a:b], depth + 1) for a, b in sub]
    return docs


# N1-773 SEC: a command word held in a variable assigned earlier in the same command (`B=n1_review_pin; $B x --confirmed`,
# `G=git; ${G} push`, `"$B"`, `env $B`, `export B=x`, chains `A=x; B=$A`, `B=${A}pin`, `B=${U:-n1_review_pin}`) is read through
# substituted views. Every reference form is EVALUATED over each value of its name and the result substituted in every position,
# with no command-position test: `${B:off:len}`, `${B#p}` `##` `%` `%%` (simple globs), `${B/p/r}` `//`, `${B^^}` `,,`, `${#B}`,
# `${B:-w}` `-` `:+` `+` `:=` `=` (the value and the default word w, itself resolved; a name not set here yields w). Any other operator
# on an assigned name (`${!B}`, `${B@Q}`, `${B?..}`, a `[..]` glob class) and an array (`B=(..)`, `B[0]=x`) or append
# (`B+=x`) name in any form but `"${NAME[@]}"` over literal elements deny. Assignments are collected over the whole text until the
# table stops changing (up to 8 passes; a reference before its assignment resolves too); an assignment that references only its
# own name, `D=$D/x`, is read once, one that also reads another assigned name (`B=$B$C`) is re-evaluated each pass and
# fails closed on overflow; an unset self-reference is empty. A table still changing after the last pass denies when a changed name is
# referenced. Shell scoping, branches and unset are ignored (over-approximation toward deny). An assignment that cannot be resolved
# adds no value and keeps the earlier ones; ANSI-C `$'\xNN'` values are decoded. One view per combination of the distinct
# references (product over 16, more than 3 distinct values for a referenced name, or output over 4*len(cmd)+4096 chars such as
# A=$A$A doubling) fails closed. Residual: a value from `read`, `$(..)`, `printf -v`, `for B in ...` loop variables, namerefs, an earlier command or a file, and a value that still holds `$` or a backtick after expansion (`${X:-y}` with a runtime-only X, `$'\x24'`).
# N1-804: on any name, assigned or not, a `${NAME` whose extent up to the first `}` holds a `{` (a nested `${` or a bare brace), a backslash, a backtick, `$[`, `$((`, `<(`, `>(`, a newline, a `$(` unless the whole extent is one `$(..)` default word built only from `[A-Za-z0-9_./:=,@%+ |-]`, `2>/dev/null` and single-quoted literals without parens, braces, quotes, `\`, backtick, `#`, `$`, `;`, `&`, `|`, `<`, `>` or newline and no `case` word (an allowlist, not a parse: double quotes, `case` patterns and nested parens deny), both `"` and `'`, or an odd number of either quote (a `}` inside any quote, escape or substitution) denies; the extent is not parsed further. Any operator on a positional or special parameter (`${1:-w}`, `${$/*/pu}`, `${?:+pu}`) or after a subscript of an unset name (`${U[0]:-w}`) denies: the default word would be substituted by bash.
_VAR_TOK_RE = re.compile(r"\"\$\{([A-Za-z_]\w*)\[@\]\}\"|\$\{([!#]?)([A-Za-z_]\w*)([^{}]*)\}|\$([A-Za-z_]\w*)")  # "${A[@]}", ${B..}, $B
_VAR_ASSIGN_RE = re.compile(r"(?<![\w$])([A-Za-z_]\w*)(\[[^\]\s;&|]*\])?(\+?)=(\(?)((?:\\[\s\S]|\$?\"(?:[^\"\\]|\\[\s\S])*\"|\$'(?:[^'\\]|\\[\s\S])*'|'[^']*'|[^\s;&|<>()\"'`\\])*)")
_VAR_EXT_RE = re.compile(r"\$\{[!#]?[A-Za-z_]\w*([^}]*)")  # N1-804: a `${NAME` reference and its extent up to the first `}`
_VAR_SUBST_DFLT_RE = re.compile(r":?[-=?+]\$\((?!.*\bcase\b)(?:2>/dev/null|[A-Za-z0-9_./:=,@%+ |-]|'[^'(){}\"\\`#$;&|<>\n]*')*\)")  # N1-804: the only `$(..)` extent allowed: one `$(..)` default word of plain words, pipes, `2>/dev/null` and simple single-quoted literals (linear, no nested parens)
_VAR_POS_DFLT_RE = re.compile(r"\$\{(?:[0-9]+(?![0-9])|[-@*#?$!])[^}A-Za-z_]")  # N1-804: any operator on a positional/special parameter (`${$/*/pu}`, `${?:+pu}`, `${1:-w}`): the result is not evaluated
_VAR_SUBDFLT_RE = re.compile(r"\[[^\]]*\]:?[-+=]")
_VAR_OPASSIGN_RE = re.compile(r"\$\{([A-Za-z_]\w*):?=")
_VAR_DFLT_RE = re.compile(r":?[-+=]")
_VAR_SLICE_RE = re.compile(r":\s*(-?\d+)(?::\s*(-?\d+))?")
_VAR_QUOTE_RE = re.compile(r"\\([\s\S])|'([^']*)'|\$'((?:[^'\\]|\\[\s\S])*)'|\$?\"((?:[^\"\\]|\\[\s\S])*)\"")
_VAR_VALUES = 3
_VAR_VIEWS = 16
_VAR_PASSES = 8
_VAR_OPLEN = 2000
_VAR_PATLEN = 256


class _VarBudget(Exception):
    pass


def _var_unquote(v: str) -> str:
    def f(m):
        if m.group(1) is not None:
            return m.group(1)
        if m.group(2) is not None:
            return m.group(2)
        if m.group(3) is not None:
            if "\\" not in m.group(3):
                return m.group(3)
            try:
                return bytes(m.group(3), "latin-1").decode("unicode_escape")  # $'\x67it'
            except Exception:
                raise _VarBudget  # an escape that cannot be decoded fails closed
        return re.sub(r"\\([\\\"$`])", r"\1", m.group(4))
    return _VAR_QUOTE_RE.sub(f, v)


def _var_tok(m):
    """(prefix, name, rest) of a reference match: `$B` -> ("", B, ""), `${B:1}` -> ("", B, ":1"), `"${A[@]}"` -> ("", A, "[@]")."""
    if m.group(1):
        return ("", m.group(1), "[@]")
    if m.group(3):
        return (m.group(2), m.group(3), m.group(4))
    return ("", m.group(5), "")


def _var_refs(text: str) -> set:
    return {_var_tok(m)[1] for m in _VAR_TOK_RE.finditer(text)}


class _Glob:
    """Linear matcher for a simple glob: the head and tail around the one `*` are fixed-length regexes (`?` is `.`, no
    backtracking), so a match costs O(len * patlen), never a product of the value length."""

    def __init__(self, p: str):
        rx = lambda t: re.compile("".join("." if c == "?" else re.escape(c) for c in t), re.S)
        h, star, t = p.partition("*")
        self.star, self.hl, self.tl = bool(star), len(h), len(t)
        self.head, self.tail = rx(h), rx(t)

    def fullmatch(self, s: str) -> bool:
        if not self.star:
            return bool(self.head.fullmatch(s))
        return len(s) >= self.hl + self.tl and bool(self.head.match(s)) and bool(self.tail.fullmatch(s, len(s) - self.tl))

    def search(self, s: str, pos: int):
        """(start, end) of the leftmost, longest match at or after pos, or None."""
        m = self.head.search(s, pos)
        if not m:
            return None
        if not self.star:
            return m.start(), m.end()
        for j in range(len(s), m.start() + self.hl + self.tl - 1, -1):
            if self.tail.fullmatch(s, j - self.tl, j):
                return m.start(), j
        return None


def _var_glob(p: str):
    """Matcher for a simple glob (at most one `*`, `?`, literals; up to _VAR_PATLEN chars); a class, escape, quote or expansion
    in it, a second `*` or a longer pattern is not evaluated (fail closed). N1-801: a regex with `*` backtracks (value length
    squared times pattern length), and a hook timeout fails open."""
    if len(p) > _VAR_PATLEN or p.count("*") > 1 or re.search(r"[\[\]\\$`'\"()]", p):
        raise _VarBudget
    return _Glob(p)


def _var_op(v: str, rest: str) -> str:
    """Exact result of `${B<rest>}` for the value v: `#` `##` `%` `%%`, `/` `//`, `:off[:len]`, `^` `^^` `,` `,,`; anything else raises."""
    if len(v) > _VAR_OPLEN:
        raise _VarBudget
    if rest[:1] in ("#", "%"):
        long = rest[:2] in ("##", "%%")
        rx = _var_glob(rest[2 if long else 1:])
        if rest[0] == "#":
            for k in (range(len(v), -1, -1) if long else range(len(v) + 1)):
                if rx.fullmatch(v[:k]):
                    return v[k:]
        else:
            for k in (range(len(v) + 1) if long else range(len(v), -1, -1)):
                if rx.fullmatch(v[k:]):
                    return v[:k]
        return v
    if rest[:1] == "/":
        every = rest[1:2] == "/"
        body = rest[2:] if every else rest[1:]
        if body[:1] in ("#", "%"):
            raise _VarBudget
        pat, _, rep = body.partition("/")
        if re.search(r"[\\$`'\"&]", rep):
            raise _VarBudget
        if not pat:
            return v
        rx = _var_glob(pat)
        if not v:
            return rep if rx.fullmatch("") else v  # bash: an empty value matching the pattern becomes rep
        out, pos = [], 0
        while pos <= len(v):
            m = rx.search(v, pos)
            if not m:
                break
            if m[1] == m[0]:
                out.append(v[pos:m[0] + 1])
                pos = m[0] + 1
                continue
            out.append(v[pos:m[0]] + rep)
            pos = m[1]
            if not every:
                break
        return "".join(out) + v[pos:]
    if rest[:1] == ":":
        m = _VAR_SLICE_RE.fullmatch(rest)
        if not m:
            raise _VarBudget
        off = int(m.group(1))
        start = off if off >= 0 else len(v) + off
        if start < 0 or start > len(v):
            return ""
        if m.group(2) is None:
            return v[start:]
        n = int(m.group(2))
        end = start + n if n >= 0 else len(v) + n
        return v[start:end] if end >= start else ""
    if rest in ("^^", "^", ",,", ","):
        f = str.upper if rest[0] == "^" else str.lower
        return f(v) if len(rest) == 2 else f(v[:1]) + v[1:]
    raise _VarBudget


def _var_ext_unsafe(cmd: str) -> bool:
    """N1-804: True when a `${NAME` extent shows that its first `}` is not the real terminator: a `{` (nested `${` included), a backslash, a backtick, `$[`/`$((`/`<(`/`>(`, a `$(` outside the `_VAR_SUBST_DFLT_RE` allowlist, both quote types, or an odd count of `"` or `'` (a `}` inside a quote, escape or substitution)."""
    for m in _VAR_EXT_RE.finditer(cmd):
        ext = m.group(1)
        if any(c in ext for c in ("{", "\\", "`", "$[", "$((", "<(", ">(", "\n")) or ext.count('"') % 2 or ext.count("'") % 2 or ('"' in ext and "'" in ext):
            return True
        if "$(" in ext and not _VAR_SUBST_DFLT_RE.fullmatch(ext):  # allowlist, not a parser: anything outside the tiny `$(..)` grammar denies
            return True
    return False


def _var_views(cmd: str):
    """N1-773: views of `cmd` with same-command assignments evaluated into every reference (operators included); raises _VarBudget when it cannot be resolved exactly within budget (fail closed)."""
    if "$" not in cmd:
        return []
    if _var_ext_unsafe(cmd) or _VAR_POS_DFLT_RE.search(cmd):
        raise _VarBudget
    cap = 4 * len(cmd) + 4096
    table: dict = {}
    arrays: dict = {}
    opaque: set = {m.group(1) for m in _VAR_OPASSIGN_RE.finditer(cmd)}
    used = [0]

    def cands(k, tbl):
        pre, name, rest = k
        dflt = _VAR_DFLT_RE.match(rest)
        if name not in tbl and name not in arrays and name not in opaque:
            if _VAR_SUBDFLT_RE.match(rest):
                raise _VarBudget  # `${U[0]:-w}`: bash substitutes w for an unset element
            return alts(rest[len(dflt.group()):], tbl) if dflt and not pre else None  # a name not set here: only the default word is known
        if pre == "!":
            raise _VarBudget
        if name in arrays:  # the one allowed form: "${NAME[@]}" over literal elements
            if pre or rest not in ("[@]", "[*]") or any("$" in e or "`" in e for e in arrays[name]):
                raise _VarBudget
            return [" ".join(arrays[name])]
        if name in opaque and not dflt:
            raise _VarBudget  # `${X:=w}` made X's value runtime-only
        vs = tbl.get(name, [])
        if len(vs) > _VAR_VALUES:
            raise _VarBudget
        if pre == "#":
            if rest:
                raise _VarBudget
            return [str(len(v)) for v in vs]
        out = []
        if dflt:
            w = alts(rest[len(dflt.group()):], tbl)
            colon, kind = dflt.group()[0] == ":", dflt.group()[-1]
            for v in vs or [None]:
                if kind == "+":
                    out += (w + [""]) if v is not None and (v or not colon) else [""]
                else:
                    out += ([v] if v is not None and (v or not colon) else []) + w
        else:
            out = [_var_op(v, rest) if rest else v for v in vs]
        return list(dict.fromkeys(out))

    def alts(text, tbl):
        toks = {}
        for m in _VAR_TOK_RE.finditer(text):
            k = _var_tok(m)
            if k not in toks:
                toks[k] = cands(k, tbl)
        live = [(k, c) for k, c in toks.items() if c is not None]
        total = 1
        for _, c in live:
            total *= len(c)
            if total > _VAR_VIEWS:
                raise _VarBudget
        outs = []
        for combo in itertools.product(*(c for _, c in live)):
            pick = dict(zip((k for k, _ in live), combo))

            def r(m):
                v = pick.get(_var_tok(m))
                if v is None:
                    return m.group(0)
                used[0] += len(v)
                if used[0] > cap:
                    raise _VarBudget
                return v
            outs.append(_VAR_TOK_RE.sub(r, text))
        return outs

    for it in range(_VAR_PASSES):
        before = {k: list(v) for k, v in table.items()}
        for m in _VAR_ASSIGN_RE.finditer(cmd):
            name = m.group(1)
            if m.group(2) or m.group(3) or m.group(4):
                opaque.add(name)
                if it == 0:
                    raw = cmd[m.end(4):max(cmd.find(")", m.end(4)), m.end(4))] if m.group(4) else m.group(5)
                    arrays.setdefault(name, []).append(_var_unquote(raw))
                continue
            refs = _var_refs(m.group(5))
            if it and name in refs and not (refs - {name}) & table.keys():
                continue  # self-reference alone (D=$D/x): read once, not re-applied to its own output
            tbl = table if name not in refs or name in table else {**table, name: [""]}  # an unset self-reference is empty
            for v in alts(m.group(5), tbl):
                v = _var_unquote(v)
                if "$" in v or "`" in v:
                    continue  # unresolved: earlier values stay, this one is not added
                lst = table.setdefault(name, [])
                if v not in lst and len(lst) <= _VAR_VALUES:
                    lst.append(v)  # one past the cap marks overflow: a reference then fails closed
        if table == before:
            break
    else:
        if {k for k in table if table[k] != before.get(k)} & _var_refs(cmd):
            raise _VarBudget
    used[0] = 0
    return [o for o in alts(cmd, table) if o != cmd]


def _worker_deny(cmd: str, pr: bool, sid: str = "") -> bool:
    """Fail closed: any error while evaluating is a deny (SEC-3)."""
    try:
        # N1-775: an inner shell (`bash -c '..'`) joins backslash-newline inside quotes, so that view is checked too
        return _worker_deny_inner(cmd, pr, sid) or (
            _join_lines(cmd, True)[0] != _join_lines(cmd)[0] and _worker_deny_inner(_join_lines(cmd, True)[0], pr, sid))
    except Exception:
        return True


def _worker_deny_inner(cmd: str, pr: bool, sid: str = "") -> bool:
    """pr-worker/tech-writer (pr) and tail-worker: run-pointer tamper (SEC-3: it would ungate a tech-writer child);
    pr also: cleanup/step-marker/--confirmed/workspace-removal/nested n1-clean|n1-release session commands."""
    cmd, raw_ok = _join_lines(cmd)  # N1-775: join only where bash does; raw text that does not lex is a deny
    masked = _mask(cmd)
    if not raw_ok or _unbalanced(cmd, _POINTER_NAMES + ((f"active-run.{sid}.json",) if sid else ())):
        return True
    spans: list = []
    sink = _worker_sink(masked, spans)
    docs = _doc_views(cmd)  # N1-764: lexable bodies are read as code for any sink
    if docs is None:
        return True
    if sink == 2 or _POINTER_REDIR_RE.search(re.sub(r"[\"'\\]", "", masked)):
        return True
    stripped = re.sub(r"[\"'\\]", "", cmd)
    if any(_names_home(t) for t in _REDIR_TARGET_RE.findall(re.sub(r"[\"'\\]", "", masked))):
        return True
    # N1-824 CR-4: split on the masked text (separators inside quotes are masked, offsets align), test the quote-stripped stage
    pos, stages = 0, []
    for part in _SEP_KEEP_RE.split(masked):
        stages.append(re.sub(r"[\"'\\]", "", cmd[pos:pos + len(part)]))
        pos += len(part)
    if any("preamble.sh" in st and _PREAMBLE_WRITER_RE.search(st) for st in stages):
        return True
    cd_n1 = _CD_N1_RE.search(stripped) is not None or any(_names_home(m) for m in _CD_OPERAND_RE.findall(stripped))  # after `cd ~/.n1/x` (or `cd ~/.[n]1`, SEC-7) a relative rm/mv names the pointer dir's files
    views = (cmd, stripped, masked, _lex(cmd, " ")[0], *docs)
    names = _POINTER_NAMES[:1] + ((f"active-run.{sid}.json",) if sid else ())  # the real pointer name under any N1_HOME
    code = [" ; ".join(v[a:b] for a, b in spans) for v in (cmd, masked)] if sink else []  # offsets align: _mask keeps length
    code = list(map(_every_word, code + [re.sub(r"[\"'\\]", "", code[0])] if code else []))
    known = _known_vars(cmd)  # N1-840: names whose value this command fixes
    # N1-840: HOME rebound at all (tilde follows it), or N1_HOME rebound to a value this command does not fix
    rt = bool(re.search(r"(?<![\w${])HOME(?!\w)|\$\{HOME:?=", cmd)) or (
        "N1_HOME" not in known and bool(re.search(r"(?<![\w${])N1_HOME(?!\w)|\$\{N1_HOME:?=", cmd)))
    for text in (*views, *code):
        if pr and "ORCA_CLI_COMMAND" in text:
            return True
        for c in _commands(text, WORKER_PROGRAMS):
            j = " ".join(c)
            if cd_n1 and (c[0] in _POINTER_MUTATORS or (c[0] == "find" and _FIND_WRITE_RE.search(j))):
                return True
            if _pointer_hit(c, j, names, known, rt):
                return True
            if not pr:
                continue
            if (c[0] in _PR_N1_DENIED or (c[0] == "n1_review_pin" and re.search(r"\s--confirmed\b", j))
                    or _WORKTREE_RM_RE.match(j) or (c[0] == "orca" and re.search(r"\bworktree\s+(?:rm|remove)\b", j))
                    or (c[0] == "claude" and re.search(r"\bn1-(?:clean|release)\b", j))):
                return True
    return False


# N1-645 SEC-3: local-testing-worker never pushes or opens/comments on a PR (ci-worker pushes, so not in TAIL_DENY_RE scope); N1-799: option tokens are -[\w-]+ and a -c/-C value is any token the generic option branch cannot consume whole, so alternatives are disjoint (one parse each, see TAIL_DENY_RE)
_LT_PUSH_RE = re.compile(r"\bgit(?:\s+(?:-[Cc]\s+(?!-[\w-]+(?:=\S+)?(?!\S))\S+|-[\w-]+(?:=\S+)?))*\s+push\b|\bgh(?:\s+(?:(?:-R|--repo)\s+\S+|-[\w-]+=\S+))*\s+pr\s+(?:create|comment)\b")


def _tail_git_push(cmd: str) -> bool:
    """N1-772 SEC-2/3: token view of `git <global options> push`; resolves escaped spaces and `-C -` that the regex views miss.
    cmd is already joined by _join_lines (N1-775)."""
    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        toks = list(lex)
    except ValueError:
        return False  # unbalanced quote: the regex views and _worker_deny already read it
    for i, tok in enumerate(toks):
        if tok.rsplit("/", 1)[-1] == "git" and _positionals(toks[i + 1:], GIT_VALUE_FLAGS)[0][:1] == ["push"]:
            return True
    return False


def _tail_doc_hit(cmd: str) -> bool:
    """cmd is already joined by _join_lines (N1-775)."""
    try:  # SEC-2: fail closed like _worker_deny
        docs = _doc_views(cmd)  # N1-764: lexable bodies are read as code for any sink
        return docs is None or any(TAIL_DENY_RE.search(d) for d in docs)
    except Exception:
        return True


def merge_deny(payload: dict, config: dict, config_file: str = "", _resolved: bool = False) -> int:
    # N1-230 SEC-2: the tail-worker never merges, clears the run pointer or releases, even when merging is authorized
    agent_type = str(payload.get("agent_type") or "")
    tail_persona = persona_of(agent_type)
    tail = tail_persona in ("tail-worker", "post-deploy-verifier")  # the verifier is the tail-worker's delegate: same Bash denies
    gated_worker = tail_persona in ("pr-worker", "tail-worker", "post-deploy-verifier", "ci-worker", "local-testing-worker")
    sink_worker = gated_worker or tail_persona == "tech-writer"  # tech-writer outside a run returns below
    if sink_worker and not _resolved:
        # N1-773 SEC: every deny check below also reads the command with same-command variables substituted; views are
        # checked once (_resolved), never re-resolved
        try:
            views = _var_views(_join_lines(_command(payload) or "")[0])
        except Exception:
            views = None  # SEC-3: fail closed like _worker_deny
        if views is None:
            sys.stderr.write(f"N1: {tail_persona} may not run a command whose variables it cannot resolve within budget (N1-773)\n")
            return 2
        for view in views:
            if merge_deny({**payload, "tool_input": {"command": view}}, config, config_file, True) == 2:
                return 2
    if tail:
        cmd = _command(payload) or ""
        joined = {_join_lines(cmd)[0], _join_lines(cmd, True)[0]}  # N1-775: raw text that does not lex is denied by _worker_deny below
        if TAIL_DENY_RE.search(cmd) or TAIL_DENY_RE.search(re.sub(r"[\"'\\]", "", cmd)) or any(TAIL_DENY_RE.search(j) or TAIL_DENY_RE.search(_mask(j)) or TAIL_DENY_RE.search(re.sub(r"[\"'\\]", "", j)) or _tail_git_push(j) or _tail_doc_hit(j) for j in joined) or _worker_deny(cmd, False, str(payload.get("session_id") or "")):
            sys.stderr.write(f"N1: {tail_persona} may not run merge/cleanup/run-pointer/release/push/PR-comment commands; the orchestrator owns them\n")
            return 2
    elif persona_of(agent_type) in ("pr-worker", "tech-writer", "ci-worker", "local-testing-worker"):
        # N1-645: ci/local-testing workers share the pr-worker denies; not tail-gated, since ci pushes the feature branch
        cmd = _command(payload) or ""
        if _worker_deny(cmd, True, str(payload.get("session_id") or "")) or (
                persona_of(agent_type) == "local-testing-worker" and any(_LT_PUSH_RE.search(_mask(_join_lines(cmd, q)[0])) for q in (False, True))):
            sys.stderr.write(f"N1: {persona_of(agent_type)} may not run cleanup/run-pointer/step-marker/review-pin --confirmed/workspace-removal/n1-clean|n1-release commands; the orchestrator owns them\n")
            return 2
    elif not agent_type and merge_authorized(config):
        return 0  # main session only: no subagent merges (n1-finish merges inline)
    unattended = _unattended()
    # N1-167: interactive sessions are gated only inside an active N1 run. N1-474: pr-worker and tail-worker are gated
    # everywhere; other subagents follow the run scope (SEC-1: in a run or unattended they never get merge/push allowances)
    if not gated_worker and not unattended and not _in_run(payload, config_file):
        return 0
    command = _command(payload)
    if not command:
        return 0
    raw, hit = command, False
    for command in dict.fromkeys((_join_lines(raw)[0], _join_lines(raw, True)[0])):  # N1-775: also the join an inner shell (`bash -c 'gh pr mer\<nl>ge'`) reads
        spans: list = []
        sink = sink_worker and _worker_sink(_mask(command), spans) == 1
        code = " ; ".join(command[a:b] for a, b in spans) if sink else ""
        decoded = re.sub(r"[\"'\\]", "", _unescape_u(command))  # N1-787: decode before the backslash strip
        decoded += " ; " + re.sub(r"\\", "", _unescape_u(re.sub(r"[\"']", "", command)))  # also after the quote strip (`\u00'6d'`)
        src = command
        # N1-835: the views below only add denials. `_DOLLAR_Q` joins `mer$''ge` / `mer$'ge'` (a $ before a quote is
        # never an expansion); the un-stripped views stay ORed in because a literal `$` before a closing quote
        # (`'main$'`) is part of a branch name. `_shell_words` adds the shell-decoded reading (ANSI-C `$'\x6d'erge`).
        drive = re.sub(r"[\"']", "", _DOLLAR_Q.sub("", src))  # backslashes kept: `C:\Git\bin\gh.exe` keeps its drive-path leaf (N1-809 SEC-3)
        command = re.sub(r"[\"'\\]", "", _DOLLAR_Q.sub("", src))
        raw_drive = re.sub(r"[\"']", "", src)
        raw_cmd = re.sub(r"[\"'\\]", "", src)
        words = re.sub(r"\\", "", _shell_words(src))
        if code:
            # restricted workers: text handed to another interpreter is code (SEC-2); neighbors keep command position
            command += " ; " + _every_word(re.sub(r"[\"'\\]", "", _DOLLAR_Q.sub("", code)))
            drive += " ; " + _every_word(re.sub(r"[\"']", "", _DOLLAR_Q.sub("", code)))
            raw_cmd += " ; " + _every_word(re.sub(r"[\"'\\]", "", code))
            raw_drive += " ; " + _every_word(re.sub(r"[\"']", "", code))
            words += " ; " + _every_word(re.sub(r"\\", "", _shell_words(code)))
            decoded += " ; " + _every_word(re.sub(r"[\"'\\]", "", _unescape_u(code)))
            decoded += " ; " + _every_word(re.sub(r"\\", "", _unescape_u(re.sub(r"[\"']", "", code))))
        git_cfg = config.get("git")
        default = str((git_cfg if isinstance(git_cfg, dict) else {}).get("defaultBranch") or "main")
        cwd = payload.get("cwd") if isinstance(payload.get("cwd"), str) else None
        api_re = re.compile(r"%s|git/refs/heads/%s(?![\w.-])" % (MERGE_API, re.escape(default)), re.I)
        api_hit = api_re.search(command) is not None or api_re.search(decoded) is not None
        push_ok = not agent_type and not unattended and _is_true(config, "git", "directPush")
        hit = hit or any(_is_merge(c, api_hit, default, cwd, push_ok) for v in (command, drive, raw_cmd, raw_drive, words) for c in _commands(v))
    if not hit:
        return 0
    sys.stderr.write("N1: merge/default-branch push denied in an N1 run -- merges need finishWork.mergeOnFinish true "
                     "(queue/headless runs also need autonomy.fullAuto true); default-branch pushes are also allowed by "
                     "git.directPush true (interactive runs only). The user can run it themselves: the blocked command "
                     "alone, prefixed with ! (e.g. \"! git push origin HEAD:main\"), as its own command, not chained "
                     "with others\n")
    return 2


def _words(stage):
    """Command-position words of a pipeline stage: env assignments, wrappers, their flags/durations skipped."""
    return _command_words(stage.split())


def _command_words(words):
    """_words on an already tokenized stage (shlex tokens keep quoted patterns whole)."""
    i = 0
    while i < len(words) and (ASSIGN_RE.match(words[i]) or words[i] in WRAPPERS
                              or (i and (words[i].startswith("-") or DURATION_RE.match(words[i])))):
        i += 1
    return words[i:]


def _is_runner(stage):
    w = _words(stage)
    if not w:
        return False
    name = w[0].rsplit("/", 1)[-1]
    if RUNNER_RE.search(w[0]) or (w[0].endswith(".sh") and TESTS_DIR_RE.search(w[0])):
        return True
    if name.startswith("python") and w[1:3] == ["-m", "pytest"]:
        return True
    return (name, *w[1:2]) in {("npm", "test"), ("go", "test"), ("make", "test")} or w[:3] == ["npm", "run", "test"]


def _is_commit(unit):
    w = _words(unit)
    return bool(w) and w[0].rsplit("/", 1)[-1] == "git" and _positionals(w[1:], GIT_VALUE_FLAGS)[0][:1] == ["commit"]


def pipe_deny(payload: dict) -> int:
    command = _command(payload)
    if not command or "PIPESTATUS" in command:
        return 0
    parts = UNIT_RE.split(REDIR_RE.sub(" ", command))
    masked = pipefail = False
    for i in range(0, len(parts), 2):
        # pipefail only protects units after the `set -o pipefail` unit
        if pipefail or PIPEFAIL_RE.search(parts[i]):
            pipefail, masked = True, False
            continue
        if masked and _is_commit(parts[i]):
            sys.stderr.write("N1: commit denied -- a test runner piped into tail/head/grep hides its exit status; "
                             "prefix the command with 'set -o pipefail;' (or use PIPESTATUS)\n")
            return 2
        stages = [st.lstrip("&") for st in parts[i].split("|")]
        if len(stages) > 1 and any(_is_runner(st) for st in stages[:-1]):
            last = _words(stages[-1])
            masked = masked or (bool(last) and last[0].rsplit("/", 1)[-1] in ("tail", "head", "grep"))
        masked = masked and i + 1 < len(parts) and parts[i + 1].startswith("&&")
    return 0


POLL_VALUE_SHORT = set("dFgGPstuU")  # procps pgrep/pkill short options that take a value (-u root, -P 1)
POLL_VALUE_LONG = {"--delimiter", "--pidfile", "--group", "--pgroup", "--parent", "--session", "--terminal",
                   "--euid", "--uid", "--signal", "--ns", "--nslist", "--cgroup"}
GREP_VALUE_SHORT = set("efmABCdD")  # grep short options that take a value (-e PAT, -m 1, -A 2)
POLL_RE = re.compile(r"\b(?:pgrep|pkill|ps)\b")
DYNAMIC_RE = re.compile(r"\$[({\w]|`")  # $VAR, ${...}, $(...), backticks: the runtime pattern is unknown
POLL_PATTERN_MAX = 120


def _pgrep_pattern(prog, args):
    """Pattern of a full-cmdline pgrep or `pkill -0` poll; None for name-only (no -f), exact (-x) or a real kill."""
    full = exact = signal0 = False
    pat, i = None, 0
    while i < len(args):  # keep scanning after the pattern: GNU getopt permutes (`pgrep run.sh -f`)
        a = args[i]
        if a == "--":
            pat = pat or (args[i + 1] if i + 1 < len(args) else None)
            break
        if a.startswith("--"):
            name, eq, val = a.partition("=")
            if name in POLL_VALUE_LONG and not eq:
                i += 1
                val = args[i] if i < len(args) else ""
            full = full or name == "--full"
            exact = exact or name == "--exact"
            signal0 = signal0 or (name == "--signal" and val == "0")
        elif a == "-0":
            signal0 = True
        elif a.startswith("-") and len(a) > 1:
            for j, ch in enumerate(a[1:]):
                full = full or ch == "f"
                exact = exact or ch == "x"
                if ch in POLL_VALUE_SHORT:
                    if j == len(a) - 2:  # value is the next token (-u root), not glued (-uroot)
                        i += 1
                    break
        else:
            pat = pat or a
        i += 1
    return pat if full and not exact and (prog == "pgrep" or signal0) else None


def _grep_pattern(args):
    """(pattern, inverted) of a grep stage: the -e/--regexp value, else the first positional."""
    pat, inv, i = None, False, 0
    while i < len(args):
        a = args[i]
        if a == "--":
            if pat is None and i + 1 < len(args):
                pat = args[i + 1]
            break
        if a.startswith("--"):
            name, eq, val = a.partition("=")
            inv = inv or name == "--invert-match"
            if name == "--regexp":
                if not eq:
                    i += 1
                    val = args[i] if i < len(args) else None
                pat = val
        elif a.startswith("-") and len(a) > 1:
            for j, ch in enumerate(a[1:]):
                inv = inv or ch == "v"
                if ch in GREP_VALUE_SHORT:
                    val = a[j + 2:]
                    if not val:
                        i += 1
                        val = args[i] if i < len(args) else None
                    if ch == "e":
                        pat = val
                    break
        elif pat is None:
            pat = a
        i += 1
    return pat, inv


def _poll_patterns(command):
    """Patterns of pgrep -f / pkill -0 -f calls and of `ps | grep` pipelines (none when any later grep stage has -v)."""
    parts = UNIT_RE.split(REDIR_RE.sub(" ", command))
    for i in range(0, len(parts), 2):
        stages = []
        for st in parts[i].split("|"):
            try:
                stages.append(_command_words(shlex.split(st.lstrip("&"))))
            except ValueError:  # unbalanced quotes, or a quoted `|` split above: skip the stage (fail open)
                stages.append([])
        names = [w[0].lstrip("$(`").rsplit("/", 1)[-1] if w else "" for w in stages]
        for k, name in enumerate(names):
            if name in ("pgrep", "pkill"):
                yield _pgrep_pattern(name, stages[k][1:])
            elif name == "ps":
                greps = [_grep_pattern(stages[m][1:]) for m in range(k + 1, len(stages)) if names[m] == "grep"]
                if greps and not any(inv for _, inv in greps):
                    yield greps[0][0]


def pgrep_deny(payload: dict) -> int:
    """Case 5 (N1-317): deny a persona poll whose pattern matches its own command text (the tool's `bash -c` argv)."""
    # ponytail: Python re is not POSIX ERE/BRE and a quoted `|` or `$(pgrep ...)` inside `[ ]` is not parsed; such
    # patterns fail open. ReDoS is bounded only by POLL_PATTERN_MAX (LLM-authored commands, not adversarial input).
    try:
        if not persona_of(str(payload.get("agent_type") or "")):
            return 0
        command = _command(payload)
        if not command or not POLL_RE.search(command):
            return 0
        for pat in _poll_patterns(command):
            if not pat or len(pat) > POLL_PATTERN_MAX or DYNAMIC_RE.search(pat):
                continue
            try:
                hit = re.search(pat, command)
            except re.error:
                continue
            if hit:
                sys.stderr.write("N1: poll denied -- the pattern '%s' appears in this command's own text, so "
                                 "pgrep/pkill -0/ps|grep always matches itself and never reports the process gone. "
                                 "Run tests in the foreground (N1-300: no background run plus poll); to look for a "
                                 "different process use a bracket pattern such as '[t]ests/run.sh'\n" % pat)
                return 2
    except Exception:  # a crash would deny queue-child Bash through the wrapper: fail open instead
        return 0
    return 0


def main() -> int:
    try:
        payload = json.loads(sys.stdin.buffer.read())
    except ValueError:  # includes UnicodeDecodeError
        return 3  # unparseable: the wrapper denies a reviewer Write and any queue-child Bash, passes the rest (N1-174)
    if not isinstance(payload, dict):
        return 3
    config_file = sys.argv[1] if len(sys.argv) > 1 else ""
    plugin_root = sys.argv[2] if len(sys.argv) > 2 else ""
    config = {}
    if config_file:
        try:
            config = json.loads(Path(config_file).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            config = {}
    if not isinstance(config, dict):
        config = {}
    rc = (restriction(payload, plugin_root, config_file) or sentinel_deny(payload) or merge_deny(payload, config, config_file)
          or pipe_deny(payload) or pgrep_deny(payload))
    if rc:
        return rc
    return spawn_override(payload, config)


if __name__ == "__main__":
    sys.exit(main())
