"""A stand-in for AWS (moto) with the bucket and user of backup-storage.yml.

    python tests/infra/fake_aws.py <port> <folder>

Creates the stack, checks who may do what from then on, and writes the backup
user's throwaway key and the bucket's name to <folder>/aws.env. moto's
CloudFormation skips a bucket's versioning and a user's rights, so those are set
here from the template. moto stores lifecycle rules but never runs them: only real S3 proves
that old copies go away, so test_aws_templates.py checks the rules themselves.
"""
import json
import sys
import time
import urllib.request
from pathlib import Path

import boto3
from cfnlint.decode import cfn_yaml
from moto.server import ThreadedMotoServer

port, out = int(sys.argv[1]), Path(sys.argv[2])
template = Path(__file__).resolve().parents[2] / "infra" / "aws" / "backup-storage.yml"
server = ThreadedMotoServer(ip_address="127.0.0.1", port=port, verbose=False)
server.start()

url = f"http://127.0.0.1:{port}"


def client(service):
    return boto3.client(service, endpoint_url=url, region_name="us-east-2",
                        aws_access_key_id="setup", aws_secret_access_key="setup")


cloudformation = client("cloudformation")
cloudformation.create_stack(StackName="swm-staging-backups", TemplateBody=template.read_text(),
                            Capabilities=["CAPABILITY_NAMED_IAM"])
outputs = {o["OutputKey"]: o["OutputValue"] for o in cloudformation.describe_stacks()["Stacks"][0]["Outputs"]}
bucket = outputs["BucketName"]
resources = cfn_yaml.load(str(template))["Resources"]
props = resources["Bucket"]["Properties"]
client("s3").put_bucket_versioning(Bucket=bucket, VersioningConfiguration=dict(props["VersioningConfiguration"]))
arn = f"arn:aws:s3:::{bucket}"
for policy in resources["BackupUser"]["Properties"]["Policies"]:
    document = json.loads(json.dumps(policy["PolicyDocument"]), object_hook=lambda node:
                          node["Fn::Sub"].replace("${Bucket.Arn}", arn) if "Fn::Sub" in node
                          else arn if "Fn::GetAtt" in node else node)
    client("iam").put_user_policy(UserName=outputs["UserName"], PolicyName=policy["PolicyName"],
                                  PolicyDocument=json.dumps(document))
key = client("iam").create_access_key(UserName=outputs["UserName"])["AccessKey"]
# From here on every call needs a key, and that key's rights
urllib.request.urlopen(urllib.request.Request(
    f"{url}/moto-api/reset-auth", data=b"0", method="POST", headers={"Content-Type": "text/plain"}))

ready = out / "aws.env.new"
ready.touch(mode=0o600)
ready.write_text(f"bucket={bucket}\nkey_id={key['AccessKeyId']}\nkey_secret={key['SecretAccessKey']}\n")
ready.rename(out / "aws.env")
while True:
    time.sleep(3600)
