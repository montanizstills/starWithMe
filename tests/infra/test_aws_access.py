"""infra/aws/access against a stand-in for AWS (SWM-311): add, add again,
change, remove, and what is refused. Run with tests/infra/aws.sh.
"""
import json
import sys
from pathlib import Path

import boto3
import pytest
from moto import mock_aws
from moto.iam.aws_managed_policies import aws_managed_policies_data
from moto.ssoadmin.models import ManagedPolicy, ResourceNotFoundException, SSOAdminBackend

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "infra" / "aws" / "access"))
import check  # noqa: E402
import groups  # noqa: E402
import identity_center  # noqa: E402
import people  # noqa: E402

EMAIL = "jane@example.test"
AWS_POLICIES = {f"arn:aws:iam::aws:policy{details['Path']}{name}": name
                for name, details in json.loads(aws_managed_policies_data).items()}


def find_policy(self, arn):
    """moto 5.2.7 ignores a policy's folder, so it can't find job-function/ViewOnlyAccess. Still refuses made-up ones."""
    if arn not in AWS_POLICIES:
        raise ResourceNotFoundException(f"Policy does not exist with ARN: {arn}")
    return ManagedPolicy(arn, AWS_POLICIES[arn])


@pytest.fixture
def aws(monkeypatch):
    for name in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"):
        monkeypatch.setenv(name, "testing")
    monkeypatch.setattr(SSOAdminBackend, "_find_managed_policy", find_policy)
    with mock_aws():
        # moto answers as root when no user is set, and the scripts refuse root
        monkeypatch.setattr("moto.sts.responses.TokenResponse.get_caller_identity", caller("user/admin"))
        yield identity_center.IdentityCenter()


def caller(who):
    from moto.core.responses import ActionResult
    return lambda self: ActionResult(
        {"UserId": "x", "Account": "123456789012", "Arn": f"arn:aws:iam::123456789012:{who}"})


@pytest.fixture
def answers(monkeypatch):
    """What the person types, in order. Asking for more than that fails like a closed terminal."""
    queue = []

    def answer(question):
        if not queue:
            raise EOFError
        return queue.pop(0)
    monkeypatch.setattr("builtins.input", answer)
    return queue


@pytest.fixture
def ready(aws):
    groups.run([])
    return aws


def snapshot(center):
    ids = center.groups()
    names = {u["UserId"]: name for name, u in center.users().items()}
    return ({name: sorted(names[u] for u in center.members(i)) for name, i in ids.items()},
            {name: center.assigned("GROUP", i) for name, i in ids.items()}, sorted(names.values()))


def add_admin(answers, username="first.admin"):
    answers += ["admin@example.test", username]
    people.run(["add", username, "--group", "swm-admins"])


def test_groups_are_created_once_with_the_access_written_down(ready, capsys):
    sets = ready.permission_sets()
    for name, want in identity_center.GROUPS.items():
        made = sets[want["permission_set"]]
        assert made["SessionDuration"] == f"PT{want['session_hours']}H"
        assert ready.policies(made["PermissionSetArn"]) == set(want["policies"])
        assert ready.assigned("GROUP", ready.groups()[name]) == {(ready.account, made["PermissionSetArn"])}
    before = snapshot(ready)
    capsys.readouterr()
    groups.run([])
    assert capsys.readouterr().out == "Nothing to change.\n"
    assert snapshot(ready) == before


def test_groups_takes_over_what_was_made_by_hand_and_updates_it(aws, monkeypatch, capsys):
    group = aws.store.create_group(**aws.directory, DisplayName="swm-admins")["GroupId"]
    arn = aws.sso.create_permission_set(**aws.instance, Name="AdministratorAccess",
                                        SessionDuration="PT1H")["PermissionSet"]["PermissionSetArn"]
    aws.assign_group(aws.account, arn, group)
    sent = []
    monkeypatch.setattr(groups, "provision", lambda center, permission_set: sent.append(permission_set))
    groups.run([])
    assert aws.groups()["swm-admins"] == group
    assert aws.permission_sets()["AdministratorAccess"]["SessionDuration"] == "PT4H"
    assert aws.assigned("GROUP", group) == {(aws.account, arn)}
    assert sent == [arn], "a changed permission set must be sent to the account again"


def test_dry_run_changes_nothing(aws, answers, capsys):
    groups.run(["--dry-run"])
    assert "Would do: create group swm-admins" in capsys.readouterr().out
    assert snapshot(aws) == ({}, {}, [])
    groups.run([])
    before = snapshot(aws)
    people.run(["add", "jane.doe", "--group", "swm-developers", "--dry-run"])
    assert "Would do: create login jane.doe" in capsys.readouterr().out
    assert snapshot(aws) == before


def test_add_then_add_again(ready, answers, capsys):
    answers.append(EMAIL)
    people.run(["add", "jane.doe", "--group", "swm-developers"])
    assert snapshot(ready)[0] == {"swm-admins": [], "swm-developers": ["jane.doe"]}
    user = ready.users()["jane.doe"]
    assert (user["Name"]["GivenName"], user["Name"]["FamilyName"]) == ("Jane", "Doe")
    assert user["Emails"][0]["Value"] == EMAIL
    before = snapshot(ready)
    first = capsys.readouterr().out
    people.run(["add", "jane.doe", "--group", "swm-developers"])  # no email asked the second time
    people.run(["list"])
    second = capsys.readouterr().out
    assert second.startswith("Nothing to change.\n") and snapshot(ready) == before
    assert "swm-developers: swm-developers (ViewOnlyAccess)\n  jane.doe" in second
    assert EMAIL not in first + second


@pytest.mark.parametrize("typed", [[], [""], ["yes"]])
def test_admins_need_a_second_confirmation(ready, answers, typed):
    answers += [EMAIL, *typed]
    before = snapshot(ready)
    with pytest.raises(identity_center.Stop):
        people.run(["add", "jane.doe", "--group", "swm-admins"])
    assert snapshot(ready) == before, "not even the login may be left behind"


def test_admin_added_after_confirming(ready, answers):
    add_admin(answers)
    assert snapshot(ready)[0]["swm-admins"] == ["first.admin"]


def test_change_group_then_remove_everything(ready, answers):
    add_admin(answers)
    answers += [EMAIL, "jane.doe"]
    people.run(["add", "jane.doe", "--group", "swm-developers"])
    people.run(["add", "jane.doe", "--group", "swm-admins"])
    people.run(["remove", "jane.doe", "--group", "swm-developers"])
    assert snapshot(ready)[0] == {"swm-admins": ["first.admin", "jane.doe"], "swm-developers": []}

    # Access given outside a group, by hand, has to go too
    user = ready.users()["jane.doe"]["UserId"]
    arn = ready.permission_sets()["swm-developers"]["PermissionSetArn"]
    ready.sso.create_account_assignment(**ready._assignment(ready.account, arn, "USER", user))
    people.run(["remove", "jane.doe", "--dry-run"])
    assert "jane.doe" in ready.users()
    answers.append("jane.doe")
    people.run(["remove", "jane.doe"])
    assert snapshot(ready)[0] == {"swm-admins": ["first.admin"], "swm-developers": []}
    assert "jane.doe" not in ready.users()
    assert ready.assigned("USER", user) == set()
    people.run(["remove", "jane.doe"])  # already gone: no question, no error


def test_remove_needs_a_confirmation_and_keeps_the_last_admin(ready, answers):
    add_admin(answers)
    add_admin(answers, "second.admin")
    with pytest.raises(identity_center.Stop):
        people.run(["remove", "second.admin"])
    answers.append("second.admin")
    people.run(["remove", "second.admin"])
    for command in (["remove", "first.admin"], ["remove", "first.admin", "--group", "swm-admins"]):
        with pytest.raises(identity_center.Stop, match="only one"):
            people.run(command)
    assert snapshot(ready)[2] == ["first.admin"]


def test_check_passes_only_when_access_is_as_written_down(aws, answers, capsys):
    def checked():
        try:
            check.run([])
            return True, capsys.readouterr().out
        except SystemExit as stop:
            assert stop.code == 1
            return False, capsys.readouterr().out

    ok, said = checked()
    assert not ok and "FAILED: swm-developers" in said and "FAILED: someone is in swm-admins" in said
    assert snapshot(aws) == ({}, {}, []), "a check changes nothing"
    groups.run([])
    add_admin(answers)
    capsys.readouterr()
    ok, said = checked()
    assert ok and "FAILED" not in said

    # Access given by hand, first to a person and then to a group
    user = aws.users()["first.admin"]["UserId"]
    arn = aws.permission_sets()["AdministratorAccess"]["PermissionSetArn"]
    aws.sso.create_account_assignment(**aws._assignment(aws.account, arn, "USER", user))
    ok, said = checked()
    assert not ok and "first.admin" in said
    aws.unassign_user(aws.account, arn, user)
    aws.assign_group(aws.account, arn, aws.groups()["swm-developers"])
    ok, said = checked()
    assert not ok and "FAILED: swm-developers" in said


@pytest.mark.parametrize("username", ["jane", "Jane.Doe", "jane.doe@example.test", "jane doe"])
def test_usernames_are_first_dot_last(ready, username):
    with pytest.raises(identity_center.Stop, match="first.last"):
        people.run(["add", username, "--group", "swm-developers"])


def test_no_one_is_added_before_the_group_gives_access(aws):
    with pytest.raises(identity_center.Stop, match="groups command first"):
        people.run(["add", "jane.doe", "--group", "swm-developers"])


def test_root_is_refused(aws, monkeypatch):
    monkeypatch.setattr("moto.sts.responses.TokenResponse.get_caller_identity", caller("root"))
    with pytest.raises(identity_center.Stop, match="root"):
        people.run(["list"])


def test_background_work_is_waited_for_and_a_failure_is_shown(aws, monkeypatch):
    monkeypatch.setattr(identity_center.time, "sleep", lambda seconds: None)
    later = iter([{"Status": "IN_PROGRESS", "RequestId": "1"}, {"Status": "FAILED", "FailureReason": "not today"}])
    with pytest.raises(identity_center.Stop, match="not today"):
        aws.wait({"Status": "IN_PROGRESS", "RequestId": "1"}, lambda request: next(later))


def test_only_admin_groups_get_more_than_looking():
    file = json.loads((Path(identity_center.__file__).with_name("groups.json")).read_text())
    for name, group in file.items():
        assert name.startswith("swm-") and 1 <= group["session_hours"] <= 12
        if not group["admin"]:
            assert group["policies"] == ["arn:aws:iam::aws:policy/job-function/ViewOnlyAccess"], name
