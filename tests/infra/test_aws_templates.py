"""What must stay true of infra/aws/*.yml (SWM-257, SWM-278).

Each rule here is one we could break by accident with a small edit. Run with
tests/infra/aws.sh. tests/local/offsite-backup.test.sh tries the backup user's
rights for real, against a stand-in for S3.
"""
from pathlib import Path

import pytest
from cfnlint.decode import cfn_yaml

INFRA = Path(__file__).resolve().parents[2] / "infra" / "aws"
BUCKET_TEMPLATES = ["backup-storage.yml", "course-videos.yml"]


def load(name):
    return cfn_yaml.load(str(INFRA / name))["Resources"]


def as_list(value):
    return value if isinstance(value, list) else [value]


def statements(resource):
    """Every permission a user or role is given."""
    assert "ManagedPolicyArns" not in resource["Properties"], "only the rights written in this file"
    return [s for p in resource["Properties"]["Policies"] for s in p["PolicyDocument"]["Statement"]]


@pytest.mark.parametrize("template", BUCKET_TEMPLATES)
def test_bucket_cannot_become_public(template):
    resources = load(template)
    props = resources["Bucket"]["Properties"]
    block = props["PublicAccessBlockConfiguration"]
    assert block == dict.fromkeys(
        ["BlockPublicAcls", "BlockPublicPolicy", "IgnorePublicAcls", "RestrictPublicBuckets"], True)
    assert props["OwnershipControls"]["Rules"] == [{"ObjectOwnership": "BucketOwnerEnforced"}]
    for s in resources["BucketPolicy"]["Properties"]["PolicyDocument"]["Statement"]:
        if s["Effect"] == "Allow":
            assert s["Principal"] == {"Service": "cloudfront.amazonaws.com"}
            assert "aws:SourceArn" in s["Condition"]["StringEquals"], "only our own CloudFront"


@pytest.mark.parametrize("template", BUCKET_TEMPLATES)
def test_bucket_is_encrypted_versioned_https_only_and_kept(template):
    resources = load(template)
    bucket = resources["Bucket"]
    assert bucket["DeletionPolicy"] == bucket["UpdateReplacePolicy"] == "Retain"
    assert bucket["Properties"]["VersioningConfiguration"] == {"Status": "Enabled"}
    assert bucket["Properties"]["BucketEncryption"]
    deny = [s for s in resources["BucketPolicy"]["Properties"]["PolicyDocument"]["Statement"] if s["Effect"] == "Deny"]
    assert deny[0]["Condition"] == {"Bool": {"aws:SecureTransport": "false"}}


def test_backups_keep_7_daily_and_4_weekly_and_never_expire_the_last_ones():
    rules = {r["Prefix"]: r for r in load("backup-storage.yml")["Bucket"]["Properties"]["LifecycleConfiguration"]["Rules"]}
    # Newer ones kept + the current one
    assert rules["daily/"]["NoncurrentVersionExpiration"] == {"NewerNoncurrentVersions": 6, "NoncurrentDays": 6}
    assert rules["weekly/"]["NoncurrentVersionExpiration"] == {"NewerNoncurrentVersions": 3, "NoncurrentDays": 21}
    for rule in rules.values():
        assert not {"ExpirationInDays", "ExpirationDate", "NoncurrentVersionExpirationInDays"} & set(rule)


def test_backup_user_can_only_add_and_read_backups():
    user = load("backup-storage.yml")["BackupUser"]
    allowed = {a for s in statements(user) for a in as_list(s["Action"])}
    assert allowed == {"s3:PutObject", "s3:GetObject", "s3:GetObjectVersion", "s3:ListBucketVersions"}
    for s in statements(user):
        assert all("Bucket" in str(r) for r in as_list(s["Resource"]))


def test_no_template_makes_a_key():
    for path in INFRA.glob("*.yml"):
        assert "AWS::IAM::AccessKey" not in {r["Type"] for r in load(path.name).values()}, path.name


def test_video_upload_adds_new_files_only():
    role = load("course-videos.yml")["UploadRole"]
    [statement] = statements(role)
    assert statement["Action"] == "s3:PutObject"
    assert statement["Condition"] == {"Null": {"s3:if-none-match": "false"}}, "S3 must refuse to replace a file"


def test_only_one_repo_and_branch_can_upload_videos():
    [trust] = load("course-videos.yml")["UploadRole"]["Properties"]["AssumeRolePolicyDocument"]["Statement"]
    assert set(trust["Condition"]) == {"StringEquals"}, "no wildcards"
    assert trust["Condition"]["StringEquals"]["token.actions.githubusercontent.com:sub"] == {"Ref": "GitHubSubject"}


def test_budget_emails_before_and_after_the_money_is_spent():
    props = load("budget.yml")["Budget"]["Properties"]
    alerts = props["NotificationsWithSubscribers"]
    assert {a["Notification"]["NotificationType"] for a in alerts} == {"ACTUAL", "FORECASTED"}
    assert all(a["Subscribers"][0]["SubscriptionType"] == "EMAIL" for a in alerts)
    assert props["Budget"]["CostTypes"]["IncludeCredit"] is False, "credits would hide the real cost"


def test_budget_email_can_be_changed():
    # A new email replaces the budget. With a fixed name, the new one clashes with the old one.
    assert "BudgetName" not in load("budget.yml")["Budget"]["Properties"]["Budget"]
