#!/usr/bin/env python3
"""Add, remove and list the people who can sign in to AWS.

    people.py list
    people.py add    jane.doe --group swm-developers [--name "Jane Doe"] [--dry-run]
    people.py remove jane.doe [--group swm-developers] [--dry-run]

Access comes only from a group in groups.json; groups.py makes those. Adding
someone twice changes nothing the second time. `remove` without --group deletes
the login. Email addresses are asked for, never printed.
"""
import argparse
import re

from identity_center import GROUPS, IdentityCenter, Stop, carry_out, main

USERNAME = re.compile(r"[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)+")


def ask(question):
    try:
        return input(question).strip()
    except EOFError:
        raise Stop("This needs an answer from a person, so run it in a terminal.") from None


def confirm(warning, answer):
    if ask(f"{warning}\nType {answer} to go ahead: ") != answer:
        raise Stop("That didn't match, so nothing was changed.")


def add(center, args):
    if not USERNAME.fullmatch(args.username):
        raise Stop("Usernames are first.last in lower case, such as jane.doe. AWS can't rename one later.")
    group_id = center.groups().get(args.group)
    if not group_id or not center.assigned("GROUP", group_id):
        raise Stop(f"{args.group} isn't set up in AWS yet. Run the groups command first.")
    user = center.users().get(args.username)
    ids = {"user": user and user["UserId"]}
    steps = []
    if not user:
        first, _, last = (args.name or args.username.replace(".", " ").title()).partition(" ")
        if not last:
            raise Stop('Give a first and a last name: --name "Jane Doe"')
        email = None if args.dry_run else ask(f"Email address for {args.username}: ")
        if email is not None and not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", email):
            raise Stop("That isn't an email address. Without one they can't set a password.")
        steps.append((f"create login {args.username} for {first} {last}",
                      lambda: ids.update(user=center.store.create_user(
                          **center.directory, UserName=args.username, DisplayName=f"{first} {last}",
                          Name={"GivenName": first, "FamilyName": last},
                          Emails=[{"Value": email, "Type": "work", "Primary": True}])["UserId"])))
    if not user or ids["user"] not in center.members(group_id):
        steps.append((f"put {args.username} in {args.group}",
                      lambda: center.store.create_group_membership(
                          **center.directory, GroupId=group_id, MemberId={"UserId": ids["user"]})))
        if GROUPS[args.group]["admin"] and not args.dry_run:
            confirm(f"{args.group} can do anything in the AWS account, including deleting it all.", args.username)
    if carry_out(steps, args.dry_run) and not user:
        print("Next: send them the AWS access portal URL (Identity Center > Dashboard) and their username.\n"
              "AWS emails them a code at their first sign-in, if 'Send email OTP' is on (Settings > Authentication).")


def remove(center, args):
    user = center.users().get(args.username)
    if not user:
        print(f"There is no login {args.username}, so there is nothing to change.")
        return
    user_id, steps = user["UserId"], []
    for name, group_id in sorted(center.groups().items()):
        if args.group and name != args.group:
            continue
        members = center.members(group_id)
        if user_id not in members:
            continue
        if GROUPS.get(name, {}).get("admin") and len(members) == 1:
            raise Stop(f"{args.username} is the only one in {name}. Add another admin first.")
        steps.append((f"take {args.username} out of {name}",
                      lambda membership=members[user_id]: center.store.delete_group_membership(
                          **center.directory, MembershipId=membership)))
    if not args.group:
        for account, permission_set in sorted(center.assigned("USER", user_id)):
            steps.append((f"take away access given to {args.username} directly",
                          lambda account=account, permission_set=permission_set:
                          center.unassign_user(account, permission_set, user_id)))
        steps.append((f"delete login {args.username}",
                      lambda: center.store.delete_user(**center.directory, UserId=user_id)))
        if not args.dry_run:
            confirm(f"This deletes the login {args.username} and all its access.", args.username)
    if carry_out(steps, args.dry_run):
        print("They can't start anything new. A session that is already open can last until its time is up: "
              "see the runbook to end it now.")


def show(center, args):
    names = {user["UserId"]: username for username, user in center.users().items()}
    sets = {details["PermissionSetArn"]: details for details in center.permission_sets().values()}

    def allowed(principal_type, principal_id):
        return ", ".join(sorted(
            f"{sets[arn]['Name']} ({', '.join(sorted(p.split('/')[-1] for p in center.policies(arn))) or 'custom'})"
            for _, arn in center.assigned(principal_type, principal_id))) or "nothing"

    grouped = set()
    for name, group_id in sorted(center.groups().items()):
        members = center.members(group_id)
        grouped |= set(members)
        print(f"{name}: {allowed('GROUP', group_id)}")
        for username in sorted(names.get(user_id, "(unknown)") for user_id in members):
            print(f"  {username}")
    for user_id, username in sorted(names.items(), key=lambda item: item[1]):
        direct = allowed("USER", user_id)
        if direct != "nothing":
            print(f"{username} has access outside a group: {direct}")
        elif user_id not in grouped:
            print(f"{username} is in no group")


def run(argv=None):
    parser = argparse.ArgumentParser(prog="people", description="Add, remove and list people who can sign in to AWS.")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("list", help="who is in which group, and what each group can do").set_defaults(run=show)
    for name, action, text in (("add", add, "create a login and put it in a group"),
                               ("remove", remove, "delete a login, or with --group only leave that group")):
        command = commands.add_parser(name, help=text)
        command.set_defaults(run=action)
        command.add_argument("username", help="first.last")
        command.add_argument("--group", choices=sorted(GROUPS), required=name == "add")
        command.add_argument("--dry-run", action="store_true", help="show what would change, and change nothing")
        if name == "add":
            command.add_argument("--name", help='if it isn\'t just the username, such as "Jane van Dyk"')
    args = parser.parse_args(argv)
    args.run(IdentityCenter(), args)


if __name__ == "__main__":
    main(run)
