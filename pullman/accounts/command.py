"""`pullman accounts` manages accounts. `pullman claude` and `codex` run on the one in use."""

from __future__ import annotations

import argparse
import getpass
import json
import os
import shutil
import subprocess
import sys
import time
from dataclasses import asdict

from .. import accounts, agents
from ..providers import UnreadableState, caller_env
from . import checks
from .base import Provider, ProviderError, check_key, neutral_dir
from .store import Account

STATES = {
    accounts.OK: "signed in",
    accounts.EXPIRING: "sign-in ends soon",
    accounts.SIGNED_OUT: "signed out",
    accounts.NO_PLAN: "no paid plan",
    accounts.UNKNOWN: "could not be read",
}


def add_parser(sub) -> None:
    parser = sub.add_parser("accounts", help="list, add, sign in or remove agent accounts")
    parser.add_argument("--json", action="store_true", help="print the list as JSON")
    actions = parser.add_subparsers(dest="action")
    add = actions.add_parser("add", help="add an account through the provider's own sign-in")
    add.add_argument("provider", choices=tuple(accounts.PROVIDERS))
    add.add_argument(
        "--api",
        action="store_true",
        help="pay by API usage: Claude with a Claude Console sign-in, Codex with an OpenAI API"
        " key, asked for or read from stdin",
    )
    for name, text in (
        ("use", "start sessions on this account"),
        ("login", "sign in to an account again"),
        ("remove", "sign an account out and delete its folder"),
    ):
        action = actions.add_parser(name, help=text)
        action.add_argument("account", help="its id, or its email when only one account has it")
    # Never parsed here. It is listed for `pullman --help`, and `run_agent` gets its arguments.
    for name, provider in accounts.PROVIDERS.items():
        sub.add_parser(name, help=f"run {provider.label} on the account in use, with any arguments")


def run(args: argparse.Namespace) -> int:
    try:
        if args.action == "add":
            account = accounts.add(args.provider, _in_terminal, args.api)
            checks.run_one(account)
            print(f"pullman: added {account.email or account.id}")
        elif args.action == "login":
            account = accounts.sign_in_again(_find(args.account), _in_terminal)
            checks.run_one(account)
            print(f"pullman: signed in to {account.email or account.id}")
        elif args.action == "use":
            account = accounts.use(_find(args.account))
            label = accounts.PROVIDERS[account.provider].label
            print(f"pullman: {label} sessions now start on {accounts.name(account)}")
        elif args.action == "remove":
            account = _find(args.account)
            accounts.remove(account)
            print(f"pullman: removed {account.email or account.id}")
        else:
            _print(accounts.check_all(accounts.listed()), as_json=args.json)
    except (KeyboardInterrupt, EOFError):
        return _refuse("stopped")
    except (ProviderError, UnreadableState, OSError) as exc:
        return _refuse(str(exc))
    return 0


def run_agent(name: str, args: list[str]) -> int:
    """Replaces this process with the provider's CLI on the account in use."""
    provider = accounts.PROVIDERS[name]
    argv = [*provider.command(), *args]
    try:
        account = accounts.current(name)
        accounts.prepare(account)
        env = (
            accounts.google_env(account)
            if name == agents.ANTIGRAVITY
            else provider.env(account.home)
        )
        # Found before `caller_env`, whose `PATH` can lead into the current directory.
        program = shutil.which(argv[0])
        if program is None:
            return _refuse(f"{argv[0]} is not on PATH")
        os.execve(program, argv, caller_env(env))  # noqa: S606 - the operator's own CLI
    except (ProviderError, UnreadableState, OSError) as exc:
        return _refuse(str(exc))


def _refuse(why: str) -> int:
    print(f"pullman: {why}", file=sys.stderr)
    return 1


def _find(name: str) -> Account:
    known = accounts.listed()
    found = [a for a in known if a.id == name] or [a for a in known if a.email == name]
    if len(found) == 1:
        return found[0]
    raise ProviderError(
        f"several accounts are called {name}, so name one by its id"
        if found
        else f"there is no account {name}"
    )


def _in_terminal(provider: Provider, account: Account) -> None:
    """Runs the provider's own sign-in on this terminal."""
    if provider.id == agents.ANTIGRAVITY and provider.login(account.home).signed_in:
        return
    api = accounts.on_api(account)
    if api and provider.takes_key:
        provider.store_key(account.home, _asked_key(provider))
        return
    try:
        done = subprocess.run(  # noqa: S603 - the program is the board's configured agent
            provider.sign_in_argv(account.email, api),
            cwd=neutral_dir(),
            env=provider.env(account.home),
            check=False,
        )
    except OSError as exc:
        raise ProviderError(f"{provider.label} could not be started: {exc}") from exc
    if done.returncode != 0:
        raise ProviderError(f"{provider.label}'s sign-in did not finish")


def _asked_key(provider: Provider) -> str:
    """Returns the API key typed on this terminal, which never shows it, or piped in.

    Raises `ProviderError` when it cannot be one.
    """
    if sys.stdin.isatty():
        key = getpass.getpass(f"API key for {provider.label}: ")
    else:
        key = sys.stdin.readline()
    check_key(key.strip())
    return key.strip()


def _print(reports: list[accounts.Report], as_json: bool) -> None:
    if as_json:
        rows = [asdict(r) for r in reports]
        for row in rows:
            # Only tells accounts apart, so it stays out of the output.
            del row["account"]["identity"]
        print(json.dumps({"accounts": rows}, indent=2))
        return
    for report in reports:
        account = report.account
        head = [accounts.PROVIDERS[account.provider].label, account.email or "no email"]
        if account.plan:
            head.append(account.plan)
        print(f"{account.id}: {', '.join(head)}")
        ends = ", ended" if report.state == accounts.SIGNED_OUT else " until"
        until = f"{ends} {_day(report.expires_at)}" if report.expires_at else ""
        print(f"  {STATES[report.state]}{until}")
        if accounts.on_api(account):
            print("  pays by API usage, so it has no limits")
        for limit in report.usage.limits if report.usage else ():
            resets = f", resets {_day(limit.resets_at)}" if limit.resets_at else ""
            print(f"  {limit.label}: {limit.used_percentage:.0f}% used{resets}")
        if report.usage and report.usage.reset_credits:
            count = report.usage.reset_credits
            print(f"  {count} unused limit reset{'s' if count > 1 else ''}")
        if report.error:
            print(f"  {report.error}")


def _day(at: float) -> str:
    return time.strftime("%a %d %b %H:%M", time.localtime(at))
