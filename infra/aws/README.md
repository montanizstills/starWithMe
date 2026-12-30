# AWS setup

What StarWithMe keeps on AWS, as code. Nothing here is live until a person runs it: only Montaniz opens the account, makes keys and pays. The scripts never print or store a key.

| File | What it makes | Jira |
| --- | --- | --- |
| `budget.yml` | A monthly budget for the whole account that sends emails | [SWM-303](https://star-with-me.atlassian.net/browse/SWM-303) |
| `backup-storage.yml` | A private bucket for the encrypted staging backups, and the VM's user, which can add and read them but not delete | [SWM-304](https://star-with-me.atlassian.net/browse/SWM-304) |
| `course-videos.yml` | A private bucket for course videos, CloudFront in front of it, and a role that lets the courses repo add new files only | [SWM-278](https://star-with-me.atlassian.net/browse/SWM-278) |
| `deploy.sh` | Runs the three above from AWS CloudShell | |
| `access.sh`, `access/` | People's logins: the groups and what each may do (`groups.json`, `groups.py`), and who is in them (`people.py`), and a health check (`check.py`) | [SWM-311](https://star-with-me.atlassian.net/browse/SWM-311) |

CI checks the templates (`tests/infra/aws.sh`) and runs the whole backup against a stand-in for S3 (`tests/local/offsite-backup.test.sh`). The stand-in doesn't delete old copies, so check the 7 daily and 4 weekly rule on the real bucket: after about 10 nights, `./start.sh --fetch-offsite --list` should show 7 or 8 daily copies.

## Turn on the nightly staging backup

Do these once, in order. In CloudShell and on the VM, first run:

```
R=https://raw.githubusercontent.com/montanizstills/starWithMe/dev/infra
```

1. **Account.** Use an account on the **Paid** plan. AWS [closes Free-plan accounts](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/free-tier-plans.html) after 6 months, or sooner if the credits run out, and later deletes what is in them. If other things run in the account, a separate one for StarWithMe is safer. With a root user: turn on its two-step sign-in (MFA), and on the [Account page](https://console.aws.amazon.com/billing/home#/account) activate "IAM user and role access to Billing information", or step 2 is refused. Then use an everyday admin login, also with MFA, from here on.
2. **Budget** (in [CloudShell](https://console.aws.amazon.com/cloudshell/home)). It emails; it doesn't stop spending. The number is dollars a month.

   ```
   bash <(curl -fsSL $R/aws/deploy.sh) budget you@example.com 1
   ```

3. **Bucket and user** (CloudShell). Note the bucket name it prints.

   ```
   bash <(curl -fsSL $R/aws/deploy.sh) backups
   ```

4. **Encryption key** (on your Mac). This copies a new key pair to the clipboard. Paste all of it in two places in Bitwarden: a secure note in your vault named `SWM / staging backup key`, and Secrets Manager, project `swm-local`, as `BACKUP_AGE_KEY`. Not in `swm-staging`, because the VM can read that one. **Without this key, no backup can ever be opened**, so also keep a copy outside Bitwarden, such as on paper with the recovery code.

   ```
   brew install age; age-keygen 2>/dev/null | pbcopy
   ```

   The line `# public key: age1...` holds the public half, which step 6 needs. Clear the clipboard afterwards with `pbcopy </dev/null`. Losing, leaking or changing the key: see the [Disaster recovery runbook](https://star-with-me.atlassian.net/wiki/spaces/STARWITHME/pages/3342337).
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

## Course videos

`deploy.sh videos <github subject>` names the one repo and branch that may upload. The courses repo is newer than July 15, 2026, so [GitHub writes it with ids](https://docs.github.com/en/actions/reference/security/oidc): `repo:OWNER@OWNER-ID/REPO@REPO-ID:ref:refs/heads/main`. Uploads must send `If-None-Match: *` (`aws s3api put-object --if-none-match '*'`), and S3 refuses a name that is already taken. Anyone with a video's link can watch it until [SWM-279](https://star-with-me.atlassian.net/browse/SWM-279) checks enrollment.
