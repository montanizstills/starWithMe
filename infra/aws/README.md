# AWS setup

What StarWithMe keeps on AWS, as code. Nothing here is live until a person runs it: only Montaniz opens the account, makes keys and pays. The scripts never print or store a key.

| File | What it makes | Jira |
| --- | --- | --- |
| `budget.yml` | A monthly budget for the whole account that sends emails | [SWM-303](https://star-with-me.atlassian.net/browse/SWM-303) |
| `backup-storage.yml` | A private bucket for the encrypted staging backups, and the VM's user, which can add and read them but not delete | [SWM-304](https://star-with-me.atlassian.net/browse/SWM-304) |
| `course-videos.yml` | A private bucket for course videos, CloudFront in front of it, and a role that lets the courses repo add new files only | [SWM-278](https://star-with-me.atlassian.net/browse/SWM-278) |
| `deploy.sh` | Runs the three above from AWS CloudShell | |
| `access.sh`, `access/` | People's logins: the groups and what each may do (`groups.json`, `groups.py`), and who is in them (`people.py`), and a health check (`check.py`) | [SWM-311](https://star-with-me.atlassian.net/browse/SWM-311) |
| `make-backup-key.sh` | The key that opens the backups, saved in Bitwarden from your Mac | [SWM-304](https://star-with-me.atlassian.net/browse/SWM-304) |
| `mac-login.sh` | Signs the AWS command line in on your Mac, as yourself, with no permanent key | [SWM-306](https://star-with-me.atlassian.net/browse/SWM-306) |
| `check-backup-key.sh` | Proves that the key in Bitwarden opens the copy in AWS | [SWM-257](https://star-with-me.atlassian.net/browse/SWM-257) |

CI checks the templates (`tests/infra/aws.sh`) and runs the whole backup against a stand-in for S3 (`tests/local/offsite-backup.test.sh`). The stand-in doesn't delete old copies, so check the 7 daily and 4 weekly rule on the real bucket: after about 10 nights, `./start.sh --fetch-offsite --list` should show 7 or 8 daily copies.

## Turn on the nightly staging backup

Do these once, in order. In CloudShell, on your Mac and on the VM, first run:

```
R=https://raw.githubusercontent.com/montanizstills/starWithMe/dev/infra
```

1. **Account.** Use an account on the **Paid** plan. AWS [closes Free-plan accounts](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/free-tier-plans.html) after 6 months, or sooner if the credits run out, and later deletes what is in them. If other things run in the account, a separate one for StarWithMe is safer. With a root user: turn on its two-step sign-in (MFA), and on the [Account page](https://console.aws.amazon.com/billing/home#/account) activate "IAM user and role access to Billing information", or step 2 is refused. Then use an everyday admin login, also with MFA, from here on.
2. **Budget** (in [CloudShell](https://console.aws.amazon.com/cloudshell/home)). It emails; it doesn't stop spending. The number is dollars a month. To change the email or the amount, run it again.

   ```
   bash <(curl -fsSL $R/aws/deploy.sh) budget you@example.com 1
   ```

3. **Bucket and user** (CloudShell). Note the bucket name it prints.

   ```
   bash <(curl -fsSL $R/aws/deploy.sh) backups
   ```

4. **Encryption key** (on your Mac). This makes the key pair and saves the private half in Bitwarden Secrets Manager, project `swm-local`, as `BACKUP_AGE_KEY`. It isn't in `swm-staging`, because the VM can read that one. The machine account `swm-mac-tools` needs **Can read, write** on `swm-local`. The script prints only the public half (`age1...`), which step 6 needs, and it won't replace a key that is already there.

   ```
   bash <(curl -fsSL $R/aws/make-backup-key.sh)
   ```

   **Without this key, no backup can ever be opened**, so also keep a copy outside Bitwarden, such as on paper with the recovery code. Losing, leaking or changing the key: see the [Disaster recovery runbook](https://star-with-me.atlassian.net/wiki/spaces/STARWITHME/pages/3342337).
5. **Access key** (CloudShell). Shown once. Save both values in Bitwarden Secrets Manager, project `swm-staging`, as `BACKUP_AWS_ACCESS_KEY_ID` and `BACKUP_AWS_SECRET_ACCESS_KEY`.

   ```
   aws iam create-access-key --user-name swm-staging-backup
   ```

6. **Turn it on** (on the staging VM). It asks for the two values from step 5, makes a first backup, and starts the nightly timer only if that worked.

   ```
   bash <(curl -fsSL $R/oci/staging.sh) deploy dev
   bash <(curl -fsSL $R/oci/setup-offsite-backup.sh) <bucket name> <age1... public key>
   ```

It runs every night at 08:17 UTC (3:17 AM Eastern in winter). `./start.sh --status` on the VM shows how old the newest copy is, and warns after 26 hours, without failing: a late backup doesn't mean Canvas is broken. `./start.sh --check-offsite` is the check that fails. Until [SWM-254](https://star-with-me.atlassian.net/browse/SWM-254) sends alerts, somebody has to look. To turn it off: `bash <(curl -fsSL $R/oci/setup-offsite-backup.sh) off`.

## Give a person access to AWS

People sign in through IAM Identity Center, and get access only from a group. In CloudShell, with your admin login:

```
A=https://raw.githubusercontent.com/montanizstills/starWithMe/dev/infra/aws/access.sh
bash <(curl -fsSL $A) check                                       # read-only health check: fails if access isn't as written down
bash <(curl -fsSL $A) list
bash <(curl -fsSL $A) groups --dry-run                            # then without --dry-run; once, and after groups.json changes
bash <(curl -fsSL $A) add jane.doe --group swm-developers         # asks for their email address
bash <(curl -fsSL $A) remove jane.doe                             # deletes the login; with --group, only leaves that group
```

`swm-admins` can do anything; `swm-developers` can see what runs in the account, but not open files or change anything. `groups` takes over groups and permission sets that already have the right name. It never takes access away. To give a group more, change `access/groups.json` in a pull request.

A login made this way has no password. Turn on **Send email OTP** once (Identity Center > Settings > Authentication > Standard authentication > Configure), and AWS [emails a code](https://docs.aws.amazon.com/singlesignon/latest/userguide/userswithoutpwd.html) at the first sign-in. After `remove`, a session that is already open can last [until its time is up](https://docs.aws.amazon.com/singlesignon/latest/userguide/authconcept.html), 4 hours at most.

## Get a backup back

On a machine with the repo, its `.env` and Docker:

```
./start.sh --fetch-offsite --list       # what is in the bucket, newest first
./start.sh --fetch-offsite              # or a number from the list; asks for the private key
./start.sh --restore-drill backups/<timestamp>
```

`--restore` in place of `--restore-drill` rebuilds the real stack. The script asks for the private key and doesn't save it. On the Mac, Bitwarden can hand it over instead (`<id>` is the id of `BACKUP_AGE_KEY`, from `bws secret list`):

```
BWS_ACCESS_TOKEN=$(security find-generic-password -s swm-bws -w) bws secret get <id> | jq -r .value | ./start.sh --fetch-offsite
```

Never put the private key on the VM. Without it, a stolen VM can't open the backups, and it can't delete them either.

## Prove that the key opens the copy in AWS

On your Mac, without touching the VM. Do it after every key change, and at every restore drill.

```
bash <(curl -fsSL $R/aws/mac-login.sh) <account number>   # once, and when the login expires: opens the browser
bash <(curl -fsSL $R/aws/check-backup-key.sh)             # ends with "KEY WORKS"
```

It downloads the newest copy, opens it with the key from Bitwarden without showing or saving either, and compares the contents with the fingerprints made on the server. In the browser instead: S3, the bucket, `daily/`, tick the file, **Download**, then give that file to the second command. It doesn't show that Canvas starts from the backup. Only `./start.sh --restore-drill` does. The same thing step by step, by browser and by command: the [Disaster recovery runbook](https://star-with-me.atlassian.net/wiki/spaces/STARWITHME/pages/3342337).

## Course videos

`deploy.sh videos <github subject>` names the one repo and branch that may upload. The courses repo is newer than July 15, 2026, so [GitHub writes it with ids](https://docs.github.com/en/actions/reference/security/oidc): `repo:OWNER@OWNER-ID/REPO@REPO-ID:ref:refs/heads/main`. Uploads must send `If-None-Match: *` (`aws s3api put-object --if-none-match '*'`), and S3 refuses a name that is already taken. Anyone with a video's link can watch it until [SWM-279](https://star-with-me.atlassian.net/browse/SWM-279) checks enrollment.
