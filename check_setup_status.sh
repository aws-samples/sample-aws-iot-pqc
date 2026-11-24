#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# check_setup_status.sh
#
# Validates the PQC workshop AWS environment is fully deployed and ready.
# Reflects the CURRENT architecture:
#   - ECS Fargate PQC broker (broker-container stack) behind an NLB, bridging to
#     IoT Core; single CloudWatch log group /pqc-workshop/broker-container.
#     Step 2 adds a second ACM Private CA (ML-DSA-44) and a second NLB
#     listener/target group on 8884 for the post-quantum-cert device path,
#     alongside the classical EC CA + 8883 listener.
#   - Device-builder stack: registry table, builder API, CodeBuild, and the PQC
#     migration Step Functions workflow (prepare-build + publish-ota +
#     start-migration Lambdas)
#   - Dashboard/backend: AppSync pqc-workshop-device-api, DynamoDB
#     (pqc-workshop-devices, pqc-workshop-message-log), Cognito, telemetry/
#     command/message-logger/broker-log-reader Lambdas, IoT rules
#   - v2 "Firmware Manager" dashboard hosting (S3 + CloudFront)
#
# Greengrass has been removed from the workshop; this script no longer checks
# for any Greengrass resources.
#
# Prerequisites:
#   - AWS CLI v2 configured with read-only access to IoT, Lambda, DynamoDB,
#     AppSync, CloudFormation, CloudFront, S3, Cognito, StepFunctions, ECS,
#     ElasticLoadBalancing, ACM-PCA, Logs.
#
# Usage:
#   ./check_setup_status.sh [--region REGION] [--profile NAME]
#
# --profile targets a named AWS CLI profile for every aws call (useful for A-B
# testing across accounts). Omit to use ambient/default credentials.
#
# Copyright 2024-2026 Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

# ─── Defaults ────────────────────────────────────────────────────────────────
REGION="${AWS_DEFAULT_REGION:-us-east-1}"
PROFILE=""

# The workshop is deployed as a single master stack (pqc-workshop) with nested
# child stacks. Child stack names are CloudFormation-generated
# (pqc-workshop-BrokerStack-<hash>, pqc-workshop-DeviceBuilderStack-<hash>), so
# we resolve them by logical-name substring rather than assuming fixed names.
MASTER_STACK="pqc-workshop"

# ─── Parse Arguments ─────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --region) REGION="$2"; shift 2 ;;
        --profile) PROFILE="$2"; shift 2 ;;
        --help|-h)
            echo "Usage: $0 [--region REGION] [--profile NAME]"
            echo "  --region   AWS region (default: us-east-1 or AWS_DEFAULT_REGION)"
            echo "  --profile  Named AWS CLI profile to use (default: ambient credentials)"
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown argument: $1"; echo "Run $0 --help for usage."; exit 1 ;;
    esac
done

export AWS_DEFAULT_REGION="$REGION"
[[ -n "$PROFILE" ]] && export AWS_PROFILE="$PROFILE"

# ─── Counters ────────────────────────────────────────────────────────────────
PASS=0; WARN=0; FAIL=0
pass() { echo "  ✅ $1"; PASS=$((PASS + 1)); }
warn() { echo "  ⚠️  $1"; WARN=$((WARN + 1)); }
fail() { echo "  ❌ $1"; FAIL=$((FAIL + 1)); }

# Helper: does a Lambda function exist and is it Active?
check_lambda() {
    local fn="$1"
    local state
    state=$(aws lambda get-function --function-name "$fn" \
        --query 'Configuration.State' --output text 2>/dev/null) || state=""
    if [[ "$state" == "Active" ]]; then
        pass "Lambda '$fn' is Active"
    elif [[ -n "$state" ]]; then
        warn "Lambda '$fn' exists but state is: $state"
    else
        fail "Lambda '$fn' not found"
    fi
}

# Helper: does an IoT topic rule exist?
check_rule() {
    local rule="$1"
    local sql
    sql=$(aws iot get-topic-rule --rule-name "$rule" --query 'rule.sql' --output text 2>/dev/null) || sql=""
    if [[ -n "$sql" ]]; then
        pass "IoT Rule '$rule' exists"
    else
        fail "IoT Rule '$rule' not found"
    fi
}

# Helper: DynamoDB table ACTIVE?
check_table() {
    local tb="$1"
    local status
    status=$(aws dynamodb describe-table --table-name "$tb" --query 'Table.TableStatus' --output text 2>/dev/null) || status=""
    if [[ "$status" == "ACTIVE" ]]; then
        pass "DynamoDB table '$tb' is ACTIVE"
    else
        fail "DynamoDB table '$tb' status: ${status:-NOT_FOUND}"
    fi
}

# ─── Header ──────────────────────────────────────────────────────────────────
echo "═══════════════════════════════════════════════════════════════"
echo "  PQC Workshop — Environment Readiness Check"
echo "═══════════════════════════════════════════════════════════════"
echo ""
echo "  Region:     $REGION"
echo "  Timestamp:  $(date -u +"%Y-%m-%dT%H:%M:%SZ")"
echo ""

# ─── 1. AWS Credentials ─────────────────────────────────────────────────────
echo "─── 1. AWS Credentials ──────────────────────────────────────"
CALLER_IDENTITY=$(aws sts get-caller-identity --output json 2>&1) || {
    fail "No valid AWS credentials found. Configure credentials and retry."
    echo ""
    echo "  RESULT: FAILED (cannot proceed without credentials)"
    exit 1
}
ACCOUNT_ID=$(echo "$CALLER_IDENTITY" | python3 -c "import sys,json; print(json.load(sys.stdin)['Account'])")
ROLE_ARN=$(echo "$CALLER_IDENTITY" | python3 -c "import sys,json; print(json.load(sys.stdin)['Arn'])")
pass "Authenticated as $ROLE_ARN (Account: $ACCOUNT_ID)"
echo ""

# ─── 2. CloudFormation Stacks ────────────────────────────────────────────────
echo "─── 2. CloudFormation Stacks ────────────────────────────────"
# Master stack must be complete.
master_status=$(aws cloudformation describe-stacks --stack-name "$MASTER_STACK" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null) || master_status="NOT_FOUND"
if [[ "$master_status" == "CREATE_COMPLETE" || "$master_status" == "UPDATE_COMPLETE" ]]; then
    pass "Master stack '$MASTER_STACK' status: $master_status"
else
    fail "Master stack '$MASTER_STACK' status: $master_status (expected CREATE_COMPLETE/UPDATE_COMPLETE)"
fi
# The foundation stack (firmware bucket, image repository, image-build project) is deployed
# before the master stack.
foundation_status=$(aws cloudformation describe-stacks --stack-name pqc-workshop-foundation \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null) || foundation_status="NOT_FOUND"
if [[ "$foundation_status" == "CREATE_COMPLETE" || "$foundation_status" == "UPDATE_COMPLETE" ]]; then
    pass "Foundation stack 'pqc-workshop-foundation' status: $foundation_status"
else
    fail "Foundation stack 'pqc-workshop-foundation' status: $foundation_status (expected CREATE_COMPLETE/UPDATE_COMPLETE)"
fi
# Nested child stacks have CloudFormation-generated names; resolve each by the
# logical-name substring it is created under and confirm it is complete.
for label in BrokerStack DeviceBuilderStack DashboardStack; do
    child=$(aws cloudformation list-stacks \
        --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE \
        --query "StackSummaries[?contains(StackName, '$label')].StackName | [0]" \
        --output text 2>/dev/null) || child=""
    if [[ -n "$child" && "$child" != "None" ]]; then
        pass "Nested stack '$label' deployed: $child"
    else
        # BrokerStack/DeviceBuilderStack are required; DashboardStack is expected too.
        fail "Nested stack '$label' not found (checked for *$label*)"
    fi
done
echo ""

# ─── 3. IoT Core ────────────────────────────────────────────────────────────
echo "─── 3. IoT Core ─────────────────────────────────────────────"
ACTUAL_ENDPOINT=$(aws iot describe-endpoint --endpoint-type iot:Data-ATS \
    --query 'endpointAddress' --output text 2>/dev/null) || ACTUAL_ENDPOINT=""
[[ -n "$ACTUAL_ENDPOINT" ]] && pass "IoT endpoint: $ACTUAL_ENDPOINT" || fail "IoT endpoint not found"

# IoT rules of the current architecture (no Greengrass; auto-register + telemetry
# + lifecycle + message log rules).
for rule in pqc_workshop_auto_register pqc_workshop_telemetry pqc_workshop_lifecycle \
            pqc_workshop_message_log_dt pqc_workshop_message_log_cmd; do
    check_rule "$rule"
done
echo ""

# ─── 4. Lambda Functions ────────────────────────────────────────────────────
echo "─── 4. Lambda Functions ─────────────────────────────────────"
# Backend (dashboard) + device-builder + migration workflow + broker provisioners.
for fn in \
    pqc-workshop-telemetry-processor \
    pqc-workshop-command-publisher \
    pqc-workshop-message-logger \
    pqc-workshop-broker-log-reader \
    pqc-workshop-auto-register \
    pqc-workshop-device-registrar \
    pqc-workshop-device-deregistrar \
    pqc-workshop-firmware-pusher \
    pqc-workshop-prepare-build \
    pqc-workshop-publish-ota \
    pqc-workshop-start-migration; do
    check_lambda "$fn"
done
echo ""

# ─── 5. PQC Migration State Machine ──────────────────────────────────────────
echo "─── 5. Step Functions (PQC migration) ───────────────────────"
SM_ARN=$(aws stepfunctions list-state-machines \
    --query "stateMachines[?name=='pqc-workshop-pqc-migration'].stateMachineArn | [0]" \
    --output text 2>/dev/null) || SM_ARN=""
if [[ -n "$SM_ARN" && "$SM_ARN" != "None" ]]; then
    pass "State machine 'pqc-workshop-pqc-migration' exists"
else
    fail "State machine 'pqc-workshop-pqc-migration' not found"
fi
echo ""

# ─── 6. DynamoDB ─────────────────────────────────────────────────────────────
echo "─── 6. DynamoDB ─────────────────────────────────────────────"
check_table "pqc-workshop-devices"          # dashboard device state (listDevices)
check_table "pqc-workshop-device-registry"  # device-builder registry (certs)
check_table "pqc-workshop-message-log"      # dashboard message log view
echo ""

# ─── 7. AppSync API ─────────────────────────────────────────────────────────
echo "─── 7. AppSync API ──────────────────────────────────────────"
APPSYNC=$(aws appsync list-graphql-apis \
    --query "graphqlApis[?name=='pqc-workshop-device-api'].{id:apiId,uri:uris.GRAPHQL} | [0]" \
    --output json 2>/dev/null) || APPSYNC=""
APPSYNC_URI=$(echo "$APPSYNC" | python3 -c "import sys,json; d=json.load(sys.stdin) if sys.stdin.read else None; print((d or {}).get('uri','') if d else '')" 2>/dev/null) || APPSYNC_URI=""
if [[ -n "$APPSYNC_URI" ]]; then
    pass "AppSync API 'pqc-workshop-device-api' at: $APPSYNC_URI"
else
    fail "AppSync API 'pqc-workshop-device-api' not found"
fi
echo ""

# ─── 8. Cognito (dashboard sign-in with the workshop passcode) ──────────────
echo "─── 8. Cognito ──────────────────────────────────────────────"
POOL_ID=$(aws cognito-identity list-identity-pools --max-results 60 \
    --query "IdentityPools[?IdentityPoolName=='pqc_workshop_dashboard'].IdentityPoolId | [0]" \
    --output text 2>/dev/null) || POOL_ID=""
if [[ -n "$POOL_ID" && "$POOL_ID" != "None" ]]; then
    pass "Cognito identity pool 'pqc_workshop_dashboard' exists ($POOL_ID)"
    # Guest credentials must be off: only signed-in users may call AppSync.
    GUEST=$(aws cognito-identity describe-identity-pool --identity-pool-id "$POOL_ID" \
        --query 'AllowUnauthenticatedIdentities' --output text 2>/dev/null) || GUEST=""
    if [[ "$GUEST" == "False" ]]; then
        pass "Dashboard guest (unauthenticated) access is off"
    else
        fail "Identity pool allows guest access (AllowUnauthenticatedIdentities=${GUEST:-unknown})"
    fi
else
    fail "Cognito identity pool 'pqc_workshop_dashboard' not found"
fi
USER_POOL_ID=$(aws cloudformation describe-stacks --stack-name "$MASTER_STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='DashboardUserPoolId'].OutputValue | [0]" \
    --output text 2>/dev/null) || USER_POOL_ID=""
if [[ -n "$USER_POOL_ID" && "$USER_POOL_ID" != "None" ]]; then
    pass "Dashboard user pool exists ($USER_POOL_ID)"
    USER_STATUS=$(aws cognito-idp admin-get-user --user-pool-id "$USER_POOL_ID" \
        --username workshop --query 'UserStatus' --output text 2>/dev/null) || USER_STATUS=""
    if [[ "$USER_STATUS" == "CONFIRMED" ]]; then
        pass "Workshop passcode user is ready (CONFIRMED)"
    else
        fail "Workshop passcode user is not ready (status: ${USER_STATUS:-missing}); re-run deploy-workshop.sh"
    fi
    PASSCODE_TYPE=$(aws ssm get-parameter --name /pqc-workshop/dashboard-auth/passcode \
        --query 'Parameter.Type' --output text 2>/dev/null) || PASSCODE_TYPE=""
    if [[ "$PASSCODE_TYPE" == "SecureString" ]]; then
        pass "Workshop passcode stored in SSM (/pqc-workshop/dashboard-auth/passcode)"
    else
        fail "Workshop passcode missing from SSM; re-run deploy-workshop.sh"
    fi
else
    fail "DashboardUserPoolId stack output not found"
fi
echo ""

# ─── 9. v2 Dashboard Hosting (S3 + CloudFront) ───────────────────────────────
echo "─── 9. Dashboard Hosting (v2 Firmware Manager) ──────────────"
# The dashboard site bucket is CloudFormation auto-named (the old fixed name
# pqc-workshop-firmware-dashboard-<acct> tripped a resource-name-conflict check
# on redeploy), so resolve the real name from the master stack's
# DashboardBucketName output. Fall back to the legacy literal only if the output
# is absent (e.g. an older deploy).
DASH_BUCKET=$(aws cloudformation describe-stacks --stack-name "$MASTER_STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='DashboardBucketName'].OutputValue | [0]" \
    --output text 2>/dev/null) || DASH_BUCKET=""
if [[ -z "$DASH_BUCKET" || "$DASH_BUCKET" == "None" ]]; then
    DASH_BUCKET="pqc-workshop-firmware-dashboard-${ACCOUNT_ID}"
fi
FILE_COUNT=$(aws s3 ls "s3://$DASH_BUCKET/" --recursive 2>/dev/null | grep -c "index.html") || FILE_COUNT=0
if [[ "$FILE_COUNT" -ge 1 ]]; then
    pass "Dashboard bucket '$DASH_BUCKET' has the built app deployed"
else
    warn "Dashboard bucket '$DASH_BUCKET' missing index.html (run the build+sync step)"
fi
CF_DIST=$(aws cloudfront list-distributions \
    --query "DistributionList.Items[?Comment=='PQC Workshop Firmware Manager Dashboard'].{Id:Id,Domain:DomainName,Status:Status} | [0]" \
    --output json 2>/dev/null) || CF_DIST=""
CF_DOMAIN=$(echo "$CF_DIST" | python3 -c "import sys,json; d=json.load(sys.stdin) if sys.stdin.read else None; print((d or {}).get('Domain','') if d else '')" 2>/dev/null) || CF_DOMAIN=""
if [[ -n "$CF_DOMAIN" ]]; then
    pass "CloudFront distribution for the v2 dashboard: https://$CF_DOMAIN"
else
    warn "CloudFront distribution for the v2 dashboard not found"
fi
echo ""

# ─── 10. PQC Broker (ECS Fargate + NLB + Private CA) ─────────────────────────
echo "─── 10. PQC Broker (ECS Fargate) ────────────────────────────"
# Broker log group (the single, live group — the Pi group is retired).
LOG_GROUP=$(aws logs describe-log-groups --log-group-name-prefix /pqc-workshop/broker-container \
    --query "logGroups[?logGroupName=='/pqc-workshop/broker-container'].logGroupName | [0]" \
    --output text 2>/dev/null) || LOG_GROUP=""
if [[ -n "$LOG_GROUP" && "$LOG_GROUP" != "None" ]]; then
    pass "Broker log group '/pqc-workshop/broker-container' exists"
else
    fail "Broker log group '/pqc-workshop/broker-container' not found"
fi
# Running ECS service/task for the broker.
CLUSTER_ARN=$(aws ecs list-clusters --query "clusterArns[?contains(@,'pqc-workshop') || contains(@,'broker')] | [0]" --output text 2>/dev/null) || CLUSTER_ARN=""
if [[ -n "$CLUSTER_ARN" && "$CLUSTER_ARN" != "None" ]]; then
    RUNNING=$(aws ecs list-tasks --cluster "$CLUSTER_ARN" --desired-status RUNNING \
        --query 'length(taskArns)' --output text 2>/dev/null) || RUNNING=0
    if [[ "$RUNNING" -ge 1 ]]; then
        pass "Broker ECS cluster has $RUNNING running task(s)"
    else
        warn "Broker ECS cluster found but no running tasks"
    fi
else
    warn "Broker ECS cluster not found"
fi
# Private CAs (issue device + broker server certs) — from the broker stack.
# Step 2 adds a SECOND CA: a classical EC (EC_prime256v1) CA for the 8883 path
# and an ML-DSA-44 CA for the 8884 path. Read each ACTIVE CA's KeyAlgorithm so
# we can confirm BOTH are present, not just count them.
CA_KEY_ALGS=$(aws acm-pca list-certificate-authorities \
    --query "CertificateAuthorities[?Status=='ACTIVE'].CertificateAuthorityConfiguration.KeyAlgorithm" \
    --output text 2>/dev/null) || CA_KEY_ALGS=""
ACTIVE_CA_COUNT=$(echo "$CA_KEY_ALGS" | wc -w | tr -d ' ')
if [[ "$ACTIVE_CA_COUNT" -ge 1 ]]; then
    pass "Active Private CA(s): $ACTIVE_CA_COUNT [$CA_KEY_ALGS]"
else
    fail "No ACTIVE Private CA found (device/broker cert issuance depends on it)"
fi
# Classical CA (EC_prime256v1) — 8883 path.
if echo "$CA_KEY_ALGS" | grep -qw "EC_prime256v1"; then
    pass "Classical EC Private CA (EC_prime256v1) is ACTIVE"
else
    warn "No ACTIVE EC_prime256v1 Private CA found (classical 8883 cert path)"
fi
# ML-DSA-44 CA (Step 2) — 8884 path. This is the second CA WS1 adds.
if echo "$CA_KEY_ALGS" | grep -qw "ML_DSA_44"; then
    pass "ML-DSA-44 Private CA (ML_DSA_44) is ACTIVE (Step 2 second CA)"
else
    fail "No ACTIVE ML_DSA_44 Private CA found (Step 2 ML-DSA-44 cert path)"
fi
# Firmware-signing roots (T024): two dedicated CAs that issue ONLY the OTA
# signer certs. Checked by the stack's own ARNs, so a device CA can never be
# mistaken for one.
for out_key in FirmwareSignerCAArn MlDsaFirmwareSignerCAArn; do
    sig_arn=$(aws cloudformation describe-stacks --stack-name "$MASTER_STACK" \
        --query "Stacks[0].Outputs[?OutputKey=='$out_key'].OutputValue | [0]" \
        --output text 2>/dev/null) || sig_arn=""
    if [[ -z "$sig_arn" || "$sig_arn" == "None" ]]; then
        fail "Firmware-signing root CA output $out_key missing (OTA signer trust)"
        continue
    fi
    sig_status=$(aws acm-pca describe-certificate-authority --certificate-authority-arn "$sig_arn" \
        --query 'CertificateAuthority.Status' --output text 2>/dev/null) || sig_status=""
    if [[ "$sig_status" == "ACTIVE" ]]; then
        pass "Firmware-signing root CA ($out_key) is ACTIVE"
    else
        fail "Firmware-signing root CA ($out_key) is ${sig_status:-not found}, not ACTIVE"
    fi
done
echo ""

# ─── 10b. ML-DSA-44 device listener (NLB port 8884) ─────────────────────────
echo "─── 10b. ML-DSA-44 Listener (NLB 8884) ──────────────────────"
# The broker NLB gains a second listener + target group on 8884 for the
# ML-DSA-44 device path (Step 2). Resolve the broker NLB, then confirm both the
# 8884 listener and the pqc-broker-mldsa-tg target group exist.
BROKER_NLB_ARN=$(aws elbv2 describe-load-balancers \
    --query "LoadBalancers[?contains(LoadBalancerName, 'pqc-broker')].LoadBalancerArn | [0]" \
    --output text 2>/dev/null) || BROKER_NLB_ARN=""
if [[ -z "$BROKER_NLB_ARN" || "$BROKER_NLB_ARN" == "None" ]]; then
    warn "Broker NLB not found (cannot check the 8884 listener)"
else
    LISTENER_PORTS=$(aws elbv2 describe-listeners --load-balancer-arn "$BROKER_NLB_ARN" \
        --query "Listeners[].Port" --output text 2>/dev/null) || LISTENER_PORTS=""
    if echo "$LISTENER_PORTS" | grep -qw "8883"; then
        pass "Broker NLB has the classical listener on 8883"
    else
        warn "Broker NLB missing the 8883 listener (ports: ${LISTENER_PORTS:-none})"
    fi
    if echo "$LISTENER_PORTS" | grep -qw "8884"; then
        pass "Broker NLB has the ML-DSA-44 listener on 8884 (Step 2)"
    else
        fail "Broker NLB missing the 8884 listener (ports: ${LISTENER_PORTS:-none})"
    fi
fi
# ML-DSA target group (pqc-broker-mldsa-tg), and whether it has a healthy target.
MLDSA_TG_ARN=$(aws elbv2 describe-target-groups \
    --query "TargetGroups[?TargetGroupName=='pqc-broker-mldsa-tg'].TargetGroupArn | [0]" \
    --output text 2>/dev/null) || MLDSA_TG_ARN=""
if [[ -n "$MLDSA_TG_ARN" && "$MLDSA_TG_ARN" != "None" ]]; then
    pass "ML-DSA-44 target group 'pqc-broker-mldsa-tg' (8884) exists"
    HEALTHY_MLDSA=$(aws elbv2 describe-target-health --target-group-arn "$MLDSA_TG_ARN" \
        --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" \
        --output text 2>/dev/null) || HEALTHY_MLDSA=0
    if [[ "$HEALTHY_MLDSA" -ge 1 ]]; then
        pass "ML-DSA-44 target group has $HEALTHY_MLDSA healthy target(s)"
    else
        warn "ML-DSA-44 target group has no healthy targets yet (broker task may be starting)"
    fi
else
    fail "ML-DSA-44 target group 'pqc-broker-mldsa-tg' not found (Step 2 8884 path)"
fi
echo ""

# ─── 10c. Firmware builder image + shared firmware images ────────────────────
# The firmware-builder image build (workshop 99.4) chains
# build-shared-firmware.sh, which builds every variant once into
# shared/<version>/. Register & Flash and every migration use these images, so
# they must exist before the first device (99.8). Missing = warn, because they
# legitimately do not exist yet when this runs right after the deploy (99.5).
echo "─── 10c. Firmware images (builder image + shared/<version>/) ─"
if [[ "$(aws ecr describe-images --repository-name pqc-workshop-firmware-builder \
        --query 'length(imageDetails)' --output text 2>/dev/null || echo 0)" =~ ^[1-9] ]]; then
    pass "Firmware-builder image present in ECR"
else
    warn "Firmware-builder image not built yet (aws codebuild start-build --project-name pqc-workshop-build-image)"
fi
FW_BUCKET="pqc-workshop-firmware-${ACCOUNT_ID}"
# Same variant table the builds and migrations use.
VARIANTS_JSON="$(cd "$(dirname "$0")" && pwd)/raw_device_builder/lambda/prepare-build/variants.json"
SHARED_VERSIONS=$(python3 -c "import json,sys;print(' '.join(v['version'] for v in json.load(open(sys.argv[1]))['variants'].values()))" "$VARIANTS_JSON" 2>/dev/null) \
    || SHARED_VERSIONS="1.0.0-classical"
for ver in $SHARED_VERSIONS; do
    if aws s3api head-object --bucket "$FW_BUCKET" --key "shared/$ver/firmware.bin" >/dev/null 2>&1; then
        pass "Shared firmware $ver built"
    else
        warn "Shared firmware $ver missing (built after the firmware-builder image; or run raw_device_builder/codebuild/build-shared-firmware.sh --wait)"
    fi
done
echo ""

# ─── 11. SSM Hybrid Managed Instance (Builder-Pi) ────────────────────────────
echo "─── 11. Builder-Pi (SSM Hybrid) ─────────────────────────────"
PI_COUNT=$(aws ssm describe-instance-information \
    --query "length(InstanceInformationList[?PingStatus=='Online'])" --output text 2>/dev/null) || PI_COUNT=0
if [[ "$PI_COUNT" -ge 1 ]]; then
    pass "Online SSM managed instance(s) (Builder-Pi): $PI_COUNT"
else
    warn "No Online SSM managed instances found (Builder-Pi may be offline)"
fi
echo ""

# ─── Summary ─────────────────────────────────────────────────────────────────
echo "═══════════════════════════════════════════════════════════════"
echo "  RESULT: $PASS passed, $WARN warnings, $FAIL failed"
echo "═══════════════════════════════════════════════════════════════"
[[ "$FAIL" -eq 0 ]] && exit 0 || exit 1
