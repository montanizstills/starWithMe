#!/usr/bin/env python3
"""Make the groups in groups.json, and what each may do, real in AWS.

    groups.py [--dry-run]

Takes over a group or permission set that already has the name, so one made by
hand is fine. It adds and updates; it never takes access away, only points out
access that groups.json doesn't mention. It doesn't touch people (people.py).
"""
import argparse

from identity_center import GROUPS, IdentityCenter, carry_out, main


def plan(center, name, want, group_id, current):
    """(steps that bring one group in line, access it has that groups.json doesn't mention).

    IDs made on the way are kept in `ids`.
    """
    ids = {"group": group_id, "set": current and current["PermissionSetArn"]}
    session = f"PT{want['session_hours']}H"
    set_name = want["permission_set"]
    has = center.policies(ids["set"]) if current else set()
    assigned = center.assigned("GROUP", group_id) if group_id else set()
    steps = []

    if not group_id:
        steps.append((f"create group {name}", lambda: ids.update(group=center.store.create_group(
            **center.directory, DisplayName=name, Description=want["description"])["GroupId"])))
    if not current:
        steps.append((f"create permission set {set_name} ({want['session_hours']}-hour sessions)",
                      lambda: ids.update(set=center.sso.create_permission_set(
                          **center.instance, Name=set_name, Description=want["description"],
                          SessionDuration=session)["PermissionSet"]["PermissionSetArn"])))
    elif current.get("SessionDuration") != session:
        steps.append((f"set {set_name} to {want['session_hours']}-hour sessions",
                      lambda: center.sso.update_permission_set(
                          **center.instance, PermissionSetArn=ids["set"], SessionDuration=session)))
    for policy in want["policies"]:
        if policy not in has:
            steps.append((f"allow {policy.split('/')[-1]} in {set_name}",
                          lambda policy=policy: center.sso.attach_managed_policy_to_permission_set(
                              **center.instance, PermissionSetArn=ids["set"], ManagedPolicyArn=policy)))
    if current and steps:
        # A changed permission set does nothing in an account until it is sent there again
        steps.append((f"send the new {set_name} to the account", lambda: provision(center, ids["set"])))
    if not current or (center.account, ids["set"]) not in assigned:
        steps.append((f"give {name} the permission set {set_name} on this account",
                      lambda: center.assign_group(center.account, ids["set"], ids["group"])))

    extra = [f"{set_name} also allows {policy.split('/')[-1]}, which groups.json doesn't mention."
             for policy in sorted(has - set(want["policies"]))]
    extra += [f"{name} also has the permission set {other}, which groups.json doesn't mention."
              for _, other in sorted(assigned - {(center.account, ids["set"])})]
    return steps, extra


def provision(center, permission_set_arn):
    key = "PermissionSetProvisioningStatus"
    started = center.sso.provision_permission_set(
        **center.instance, PermissionSetArn=permission_set_arn, TargetType="ALL_PROVISIONED_ACCOUNTS")[key]
    center.wait(started, lambda request: center.sso.describe_permission_set_provisioning_status(
        **center.instance, ProvisionPermissionSetRequestId=request)[key])


def plans(center):
    """{group in groups.json: its plan}."""
    groups, sets = center.groups(), center.permission_sets()
    return {name: plan(center, name, want, groups.get(name), sets.get(want["permission_set"]))
            for name, want in GROUPS.items()}


def run(argv=None):
    parser = argparse.ArgumentParser(prog="groups", description="Create or update the groups in groups.json.")
    parser.add_argument("--dry-run", action="store_true", help="show what would change, and change nothing")
    args = parser.parse_args(argv)
    steps = []
    for wanted, extra in plans(IdentityCenter()).values():
        steps += wanted
        for note in extra:
            print(f"Note: {note}")
    carry_out(steps, args.dry_run)


if __name__ == "__main__":
    main(run)
