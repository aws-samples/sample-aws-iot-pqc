# Stand-alone installer

One CloudFormation template, `cloudformation/installer-stack.yaml`, installs the whole cloud side of the
workshop. It creates an AWS CodePipeline that runs the deploy for you, and it needs **nothing from GitHub
or any other internet source at deploy time**: the pipeline reads a source zip from your own S3 bucket.
Only the Raspberry Pi is left to do by hand.

The Workshop Studio release uses this same template, so the two ways of installing behave the same.

## What you need

- An AWS account and credentials that can create IAM roles, CodePipeline, CodeBuild and S3 buckets (the
  installer itself is an administrator task; the pipeline it creates runs with narrower, service-scoped
  permissions).
- The AWS CLI v2, and a Region: `us-east-1` is the default for the workshop.
- The source zip, `pqc-workshop-src.zip`. It is the release asset, or you can build it from a checkout with
  `cloudformation/package-workshop-src.sh`. This is the only step that touches GitHub, and only to download
  the file.

## Install

1. Put the zip in a bucket you own (any bucket in the same Region):

   ```bash
   aws s3 cp pqc-workshop-src.zip s3://<your-bucket>/pqc-workshop-src.zip
   ```

2. Deploy the installer:

   ```bash
   aws cloudformation deploy \
     --stack-name pqc-workshop-installer \
     --template-file cloudformation/installer-stack.yaml \
     --capabilities CAPABILITY_IAM \
     --parameter-overrides SourceBucket=<your-bucket>
   ```

   The WiFi network the devices join (the Builder-Pi hosts it) is called `reinvent-pqc-iot-wifi` unless you add
   `WifiSsid=<name>` to the overrides; do that only if another workshop's Pi will run in the same room. You do
   not choose the WiFi password: the stack generates a random one (16 letters and digits) when it is created,
   the same way the deploy generates the dashboard passcode. Nobody needs to type it, because the Pi reads it from
   SSM and each device gets it at registration.

   The command returns in a minute or two. **The pipeline is already running** when it does.

3. Open the pipeline and watch it. The console link is the `PipelineConsoleURL` stack output:

   ```bash
   aws cloudformation describe-stacks --stack-name pqc-workshop-installer \
     --query "Stacks[0].Outputs[?OutputKey=='PipelineConsoleURL'].OutputValue | [0]" --output text
   ```

## What the pipeline does

It runs the scripts that are in the zip, unchanged. Actions in the same stage run **at the same time**, and a
stage starts only when everything it depends on has finished:

| Stage | Runs in parallel | What it does |
|---|---|---|
| Source | | Takes the zip from the pipeline's own copy of it |
| Foundation | `foundation` | The foundation stack: firmware bucket, firmware-builder repository, image-build project |
| Stack | `master-stack`, `firmware-image-start` | The master stack and its six nested stacks, while the firmware-builder image starts building |
| Images | `broker-image`, `cert-issuer-image`, `publish-config` | The broker and certificate-issuer images, and the SSM configuration (WiFi, broker endpoint, dashboard passcode) |
| Certificates | `broker-certs`, `signer-certs`, `dashboard`, `firmware-image-wait` | The broker and firmware-signer certificates, the dashboard, and the firmware-builder image |
| Start | `broker-start`, `firmware-variants` | The broker task goes from 0 to 1, while all five firmware versions are built and signed |
| Finish | `readiness-check`, `pi-bundle` | The readiness check, and the Builder-Pi bundle |

Expect about 25 to 30 minutes. If a stage fails, open it, read the log, fix the cause and choose **Retry
failed actions**. Every step is safe to run again. Do not run `deploy-workshop.sh` by hand while the pipeline
is running.

## When it has finished

The dashboard address and passcode:

```bash
aws cloudformation describe-stacks --stack-name pqc-workshop \
  --query "Stacks[0].Outputs[?OutputKey=='DashboardURL'].OutputValue | [0]" --output text
aws ssm get-parameter --name /pqc-workshop/dashboard-auth/passcode --with-decryption \
  --query Parameter.Value --output text
```

The Builder-Pi bundle:

```bash
aws s3 cp s3://pqc-workshop-pi-bundle-<account-id>-<region>/builder-pi-bundle.zip .
```

The `PiBundleDownloadCommand` stack output has the exact command. The bundle's registration code expires after
seven days; to make a new one run `raw_device_builder/bundle-for-builder-pi.sh --region <region>`. Then follow
[`DEPLOYMENT.md`](DEPLOYMENT.md) section 6 to register and provision the Pi, and section 8 to flash the first
device.

## Check and change the settings

Two settings reach the devices, and each lives in SSM Parameter Store:

| Setting | Parameter | Used by |
|---|---|---|
| WiFi name | `/pqc-workshop/wifi/ssid` | The Builder-Pi access point, and each device's identity |
| WiFi password | `/pqc-workshop/wifi/password` (SecureString) | The same two |
| Broker endpoint | `/pqc-workshop/broker/endpoint` | The firmware images, when they are built |

**Check them.** From any shell with credentials for the account:

```bash
aws ssm get-parameter --name /pqc-workshop/wifi/ssid --query Parameter.Value --output text
aws ssm get-parameter --name /pqc-workshop/wifi/password --with-decryption --query Parameter.Value --output text
aws ssm get-parameter --name /pqc-workshop/broker/endpoint --query Parameter.Value --output text
```

To see what the Pi is actually broadcasting, ask it over SSM (replace `<mi-id>` with the Pi's instance ID from
`aws ssm describe-instance-information`):

```bash
CID=$(aws ssm send-command --instance-ids <mi-id> --document-name AWS-RunShellScript \
  --parameters 'commands=["nmcli -g 802-11-wireless.ssid,802-11-wireless.band,802-11-wireless.channel con show workshop-ap"]' \
  --query Command.CommandId --output text)
sleep 5
aws ssm get-command-invocation --command-id "$CID" --instance-id <mi-id> --query StandardOutputContent --output text
```

A device's own WiFi settings cannot be read back. They were written into its `certs` partition when it was
registered, so the way to check or change them is to flash the device again (below).

**Change the WiFi** (name, password, or both). Do all three steps, in this order, because the Pi and every
device must agree:

1. Update SSM:

   ```bash
   aws ssm put-parameter --name /pqc-workshop/wifi/ssid --type String --overwrite --value '<new-ssid>'
   aws ssm put-parameter --name /pqc-workshop/wifi/password --type SecureString --overwrite --value '<new-password>'
   ```

2. Rebuild the access point on the Pi. It reads SSM, and every device drops off for about a minute:

   ```bash
   ./raw_device_builder/setup-builder-pi-remote.sh --region <region> --only configure-wifi-ap
   ```

3. **Reflash** every device in the Builder-Pi GUI, so its identity carries the new WiFi.

**Change the broker endpoint.** The firmware images take it when they are built, so rebuild them and then
reflash:

```bash
aws ssm put-parameter --name /pqc-workshop/broker/endpoint --type String --overwrite --value '<host>'
./raw_device_builder/codebuild/build-shared-firmware.sh --region <region> --wait
```

Devices keep the endpoint they were built with until they are reflashed, or migrated to a rebuilt version.

**Before you install**, pass a different `WifiSsid` in step 2 of the install if you need one. The password is
always generated. Changing the installer stack's parameters later does not change a running deployment; use the
steps above.

## Remove it

Delete the workshop with `cloudformation/teardown-workshop.sh <region> --wait` (see
[`DEPLOYMENT.md`](DEPLOYMENT.md)), then delete the installer stack:

```bash
aws cloudformation delete-stack --stack-name pqc-workshop-installer
```

Deleting the installer stack also empties its three buckets. A Workshop Studio account needs none of this: it
disappears when the event ends.

## Workshop Studio

The Workshop Studio release deploys this same template as a second stack next to the operator IDE. It passes the
source zip from the event's assets bucket and uses the default WiFi name; the event creator can change the name
before the event. The password is generated in every event account.
