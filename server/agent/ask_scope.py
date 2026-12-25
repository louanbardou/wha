#!/usr/bin/env python3
"""ask_scope.py (D6): the closed list of what the Ask model may call, and the account fence around its data.

The model runs with NO built-in tool (--tools ""), only the tools of the journal MCP server, which are all read only.
check_command() refuses to start a run whose command line would give it anything else (a shell, a file writer, the web,
another MCP server, settings files with hooks). life_ok() keeps an account's Ask away from a life journal that is not its
own. Nothing here reads a secret or a transcript."""
import os
from pathlib import Path

PREFIX = "mcp__journal__"
JOURNAL = ("search", "get_conversation", "list_day")
LIFE = tuple("life_" + n for n in ("search", "context", "read", "timeline", "people", "sources"))
PEOPLE = ("person", "facts", "promises", "history", "project")
SKILLS = ("skill_tasks", "skill_minutes", "skill_person_sheet")
ALLOWED = frozenset(JOURNAL + LIFE + PEOPLE + SKILLS)          # every tool the model can ever be given: reads only
USER_SPACES = "/var/lib/wha/users"                              # one folder per account (wha-ask@<space>)
FORBIDDEN_FLAGS = ("--dangerously-skip-permissions", "--permission-mode", "--add-dir", "--plugin-dir", "--agents", "--settings",
                   "--append-system-prompt-file", "--permission-prompt-tool", "--continue", "--resume")


def flag_value(command, flag):
    """The argument after `flag`, or None when the flag is absent or last."""
    return command[command.index(flag) + 1] if flag in command and command.index(flag) + 1 < len(command) else None


def check_command(command):
    """Raises ValueError unless this claude command line can only reach the read-only journal tools."""
    if flag_value(command, "--tools") != "":
        raise ValueError("built-in tools must be disabled (--tools \"\")")
    if "--strict-mcp-config" not in command or flag_value(command, "--setting-sources") != "":
        raise ValueError("only the journal MCP server, and no settings file")
    if "--no-session-persistence" not in command:
        raise ValueError("a run must not keep a session")
    bad = [f for f in FORBIDDEN_FLAGS if f in command or any(str(c).startswith(f + "=") for c in command)]
    if bad:
        raise ValueError("flag not allowed: " + bad[0])
    listed = flag_value(command, "--allowedTools")
    names = [n for n in str(listed or "").split(",") if n]
    if not names:
        raise ValueError("no tool list")
    for name in names:
        if not name.startswith(PREFIX) or name[len(PREFIX):] not in ALLOWED:
            raise ValueError("tool not in the read-only list: " + name[:60])
    return names


def check_registered(names):
    """Raises unless every tool the MCP server registered is on the read-only list."""
    extra = sorted(set(names) - ALLOWED)
    if extra:
        raise ValueError("tool not in the read-only list: " + ", ".join(extra))


def in_user_space(data):
    try:
        Path(data).resolve().relative_to(Path(USER_SPACES).resolve())
        return True
    except (ValueError, OSError):
        return False


def life_ok(data, life_path):
    """The owner's service reads the owner's life journal. An account's service (DATA under /var/lib/wha/users) may read a
    life journal only if it sits inside its own folder: never the owner's, never another account's."""
    if not in_user_space(data):
        return True
    try:
        Path(life_path).resolve().relative_to(Path(data).resolve())
        return True
    except (ValueError, OSError):
        return False
