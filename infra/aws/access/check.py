#!/usr/bin/env python3
"""Is access to AWS as groups.json says? Only reads. Exits 1 if anything is off.

    check.py
"""
import argparse
import sys

from groups import plans
from identity_center import GROUPS, IdentityCenter, main


def problems(center):
    """Yield (what was checked, [what is wrong])."""
    for name, (steps, extra) in plans(center).items():
        yield f"{name} matches groups.json", [f"missing: {text}" for text, _ in steps] + extra
    ids = center.groups()
    for name in (name for name, group in GROUPS.items() if group["admin"]):
        empty = name not in ids or not center.members(ids[name])
        yield f"someone is in {name}", ["nobody is"] if empty else []
    direct = [username for username, user in sorted(center.users().items()) if center.assigned("USER", user["UserId"])]
    yield "everyone's access comes from a group", [f"{username} also has access directly" for username in direct]


def run(argv=None):
    argparse.ArgumentParser(prog="check", description="Check that access is as groups.json says.").parse_args(argv)
    center = IdentityCenter()
    print("OK: signed in, not as root, and Identity Center answers")
    failed = False
    for checked, wrong in problems(center):
        print(f"{'FAILED' if wrong else 'OK'}: {checked}")
        for line in wrong:
            print(f"  {line}")
        failed = failed or bool(wrong)
    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main(run)
