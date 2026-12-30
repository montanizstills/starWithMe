"""What groups.py and people.py share: the connection to IAM Identity Center,
lookups by name, and showing a plan before running it. Python 3.9 or newer.
"""
import json
import os
import sys
import time
from pathlib import Path

import boto3
from botocore.exceptions import BotoCoreError, ClientError

# Ohio: Identity Center lives in one Region, whatever Region the terminal is in
REGION = os.environ.get("IDENTITY_CENTER_REGION", "us-east-2")
GROUPS = json.loads(Path(__file__).with_name("groups.json").read_text())


class Stop(Exception):
    """A reason to stop, written for the person running the script."""


class IdentityCenter:
    def __init__(self):
        caller = boto3.client("sts", region_name=REGION).get_caller_identity()
        if caller["Arn"].endswith(":root"):
            raise Stop("You are signed in as the root user. Sign in with your everyday admin login instead.")
        self.account = caller["Account"]
        self.sso = boto3.client("sso-admin", region_name=REGION)
        self.store = boto3.client("identitystore", region_name=REGION)
        instances = self.sso.list_instances()["Instances"]
        if len(instances) != 1:
            raise Stop(f"Expected one Identity Center in {REGION}, found {len(instances)}.")
        self.instance = {"InstanceArn": instances[0]["InstanceArn"]}
        self.directory = {"IdentityStoreId": instances[0]["IdentityStoreId"]}

    def pages(self, client, operation, key, **kwargs):
        scope = self.instance if client is self.sso else self.directory
        for page in client.get_paginator(operation).paginate(**scope, **kwargs):
            yield from page[key]

    def groups(self):
        """Every group in the directory: {name: id}."""
        return {g["DisplayName"]: g["GroupId"] for g in self.pages(self.store, "list_groups", "Groups")}

    def users(self):
        """Every user in the directory: {username: user}."""
        return {u["UserName"]: u for u in self.pages(self.store, "list_users", "Users")}

    def members(self, group_id):
        """{user id: membership id} of one group."""
        return {m["MemberId"]["UserId"]: m["MembershipId"]
                for m in self.pages(self.store, "list_group_memberships", "GroupMemberships", GroupId=group_id)}

    def permission_sets(self):
        """Every permission set: {name: details}."""
        found = {}
        for arn in self.pages(self.sso, "list_permission_sets", "PermissionSets"):
            details = self.sso.describe_permission_set(**self.instance, PermissionSetArn=arn)["PermissionSet"]
            found[details["Name"]] = details
        return found

    def policies(self, permission_set_arn):
        return {p["Arn"] for p in self.pages(self.sso, "list_managed_policies_in_permission_set",
                                             "AttachedManagedPolicies", PermissionSetArn=permission_set_arn)}

    def assigned(self, principal_type, principal_id):
        """Permission sets given to this very user or group: {(account, permission set ARN)}.

        For a user, AWS also returns what comes through groups; that is left out.
        """
        return {(a["AccountId"], a["PermissionSetArn"])
                for a in self.pages(self.sso, "list_account_assignments_for_principal", "AccountAssignments",
                                    PrincipalId=principal_id, PrincipalType=principal_type)
                if a["PrincipalType"] == principal_type}

    def wait(self, status, check):
        """AWS changes access in the background: wait until it says it worked."""
        for _ in range(60):
            if status.get("Status") == "FAILED":
                raise Stop(f"AWS could not finish: {status.get('FailureReason', 'no reason given')}")
            if status.get("Status") != "IN_PROGRESS":
                return
            time.sleep(2)
            status = check(status["RequestId"])
        raise Stop("AWS is still working on it after 2 minutes. Run the same command again to check.")

    def _assignment(self, account, permission_set_arn, principal_type, principal_id):
        return dict(self.instance, TargetId=account, TargetType="AWS_ACCOUNT", PermissionSetArn=permission_set_arn,
                    PrincipalType=principal_type, PrincipalId=principal_id)

    def assign_group(self, account, permission_set_arn, group_id):
        key = "AccountAssignmentCreationStatus"
        started = self.sso.create_account_assignment(
            **self._assignment(account, permission_set_arn, "GROUP", group_id))[key]
        self.wait(started, lambda request: self.sso.describe_account_assignment_creation_status(
            **self.instance, AccountAssignmentCreationRequestId=request)[key])

    def unassign_user(self, account, permission_set_arn, user_id):
        key = "AccountAssignmentDeletionStatus"
        started = self.sso.delete_account_assignment(
            **self._assignment(account, permission_set_arn, "USER", user_id))[key]
        self.wait(started, lambda request: self.sso.describe_account_assignment_deletion_status(
            **self.instance, AccountAssignmentDeletionRequestId=request)[key])


def carry_out(steps, dry_run):
    """Run [(what it does, function)], or only show it. Returns whether anything was done."""
    if not steps:
        print("Nothing to change.")
    for text, action in steps:
        print(f"{'Would do' if dry_run else 'Doing'}: {text}", flush=True)
        if not dry_run:
            action()
    return bool(steps) and not dry_run


def main(run):
    """Run a script's function; print a problem as one line instead of a traceback."""
    try:
        run()
    except (Stop, ClientError, BotoCoreError) as problem:
        sys.exit(f"Stopped: {problem}")
