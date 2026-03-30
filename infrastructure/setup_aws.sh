#!/usr/bin/env bash
# =============================================================================
# CV Analyzer – AWS Infrastructure Setup Script
# =============================================================================
# This script creates all AWS resources needed for the CV Analyzer application.
#
# Prerequisites:
#   - AWS CLI v2 installed and configured (aws configure)
#   - uv installed (https://docs.astral.sh/uv/)
#   - Appropriate IAM permissions to create resources
#   - The Lambda deployment ZIP (run lambda/package.sh first)
#
# Usage:
#   chmod +x setup_aws.sh
#   ./setup_aws.sh
# =============================================================================
set -euo pipefail

# ---- CONFIGURATION (edit these) --------------------------------------------
AWS_REGION="${AWS_REGION:-us-east-1}"
BUCKET_NAME="${S3_BUCKET_NAME:-cv-analyzer-bucket-$(date +%s)}"
LAMBDA_FUNCTION_NAME="cv-analyzer-lambda"
LAMBDA_ROLE_NAME="cv-analyzer-lambda-role"
LAMBDA_POLICY_NAME="cv-analyzer-lambda-policy"
STREAMLIT_USER_NAME="cv-analyzer-streamlit-user"
STREAMLIT_POLICY_NAME="cv-analyzer-streamlit-policy"
BEDROCK_MODEL_ID="anthropic.claude-3-sonnet-20240229-v1:0"
LAMBDA_ZIP_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lambda" && pwd)/lambda_deployment.zip"
INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "============================================================"
echo "  CV Analyzer – AWS Infrastructure Setup"
echo "============================================================"
echo "  Region          : ${AWS_REGION}"
echo "  S3 Bucket       : ${BUCKET_NAME}"
echo "  Lambda Function : ${LAMBDA_FUNCTION_NAME}"
echo "  Bedrock Model   : ${BEDROCK_MODEL_ID}"
echo "============================================================"
echo ""

# Confirm
read -p "Continue? (y/N) " -n 1 -r
echo
[[ $REPLY =~ ^[Yy]$ ]] || { echo "Aborted."; exit 1; }

# ---- HELPER ----------------------------------------------------------------
aws_account_id() {
    aws sts get-caller-identity --query Account --output text
}

ACCOUNT_ID=$(aws_account_id)
echo "AWS Account ID: ${ACCOUNT_ID}"
echo ""

# =============================================================================
# STEP 1: Create S3 Bucket
# =============================================================================
echo "==> Step 1: Creating S3 bucket..."
if aws s3api head-bucket --bucket "${BUCKET_NAME}" 2>/dev/null; then
    echo "    Bucket already exists: ${BUCKET_NAME}"
else
    if [ "${AWS_REGION}" = "us-east-1" ]; then
        aws s3api create-bucket \
            --bucket "${BUCKET_NAME}" \
            --region "${AWS_REGION}"
    else
        aws s3api create-bucket \
            --bucket "${BUCKET_NAME}" \
            --region "${AWS_REGION}" \
            --create-bucket-configuration LocationConstraint="${AWS_REGION}"
    fi
    echo "    ✅ Bucket created: ${BUCKET_NAME}"
fi

# Block public access
aws s3api put-public-access-block \
    --bucket "${BUCKET_NAME}" \
    --public-access-block-configuration \
    "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"
echo "    ✅ Public access blocked."

# Enable versioning (optional but recommended)
aws s3api put-bucket-versioning \
    --bucket "${BUCKET_NAME}" \
    --versioning-configuration Status=Enabled
echo "    ✅ Versioning enabled."
echo ""

# =============================================================================
# STEP 2: Create IAM Role for Lambda
# =============================================================================
echo "==> Step 2: Creating IAM role for Lambda..."
if aws iam get-role --role-name "${LAMBDA_ROLE_NAME}" 2>/dev/null; then
    echo "    Role already exists: ${LAMBDA_ROLE_NAME}"
else
    aws iam create-role \
        --role-name "${LAMBDA_ROLE_NAME}" \
        --assume-role-policy-document file://"${INFRA_DIR}/lambda-trust-policy.json" \
        --description "Role for CV Analyzer Lambda function"
    echo "    ✅ Role created: ${LAMBDA_ROLE_NAME}"
fi

# Attach the execution policy
echo "    Attaching execution policy..."
# Replace placeholder bucket name in policy
POLICY_FILE=$(mktemp)
sed "s/CV_ANALYZER_BUCKET/${BUCKET_NAME}/g" "${INFRA_DIR}/lambda-execution-policy.json" > "${POLICY_FILE}"

aws iam put-role-policy \
    --role-name "${LAMBDA_ROLE_NAME}" \
    --policy-name "${LAMBDA_POLICY_NAME}" \
    --policy-document file://"${POLICY_FILE}"
rm -f "${POLICY_FILE}"
echo "    ✅ Execution policy attached."

LAMBDA_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${LAMBDA_ROLE_NAME}"
echo "    Role ARN: ${LAMBDA_ROLE_ARN}"

# Wait for role propagation
echo "    Waiting 10 seconds for IAM propagation..."
sleep 10
echo ""

# =============================================================================
# STEP 3: Create / Update Lambda Function
# =============================================================================
echo "==> Step 3: Creating Lambda function..."

if [ ! -f "${LAMBDA_ZIP_PATH}" ]; then
    echo "    ❌ Lambda deployment ZIP not found at: ${LAMBDA_ZIP_PATH}"
    echo "    Run  lambda/package.sh  first."
    exit 1
fi

LAMBDA_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${LAMBDA_ROLE_NAME}"

if aws lambda get-function --function-name "${LAMBDA_FUNCTION_NAME}" 2>/dev/null; then
    echo "    Function already exists. Updating code..."
    aws lambda update-function-code \
        --function-name "${LAMBDA_FUNCTION_NAME}" \
        --zip-file fileb://"${LAMBDA_ZIP_PATH}"
    echo "    ✅ Function code updated."

    # Update configuration
    aws lambda update-function-configuration \
        --function-name "${LAMBDA_FUNCTION_NAME}" \
        --timeout 120 \
        --memory-size 512 \
        --environment "Variables={BEDROCK_MODEL_ID=${BEDROCK_MODEL_ID},BEDROCK_REGION=${AWS_REGION},S3_RESULTS_PREFIX=results/,MAX_CONTENT_LENGTH=50000}"
    echo "    ✅ Function configuration updated."
else
    aws lambda create-function \
        --function-name "${LAMBDA_FUNCTION_NAME}" \
        --runtime python3.12 \
        --role "${LAMBDA_ROLE_ARN}" \
        --handler lambda_function.lambda_handler \
        --zip-file fileb://"${LAMBDA_ZIP_PATH}" \
        --timeout 120 \
        --memory-size 512 \
        --environment "Variables={BEDROCK_MODEL_ID=${BEDROCK_MODEL_ID},BEDROCK_REGION=${AWS_REGION},S3_RESULTS_PREFIX=results/,MAX_CONTENT_LENGTH=50000}" \
        --description "CV Analyzer - processes CVs with Amazon Bedrock"
    echo "    ✅ Lambda function created: ${LAMBDA_FUNCTION_NAME}"
fi

# Get the Lambda ARN
LAMBDA_ARN=$(aws lambda get-function \
    --function-name "${LAMBDA_FUNCTION_NAME}" \
    --query 'Configuration.FunctionArn' --output text)
echo "    Lambda ARN: ${LAMBDA_ARN}"
echo ""

# =============================================================================
# STEP 4: Grant S3 Permission to Invoke Lambda
# =============================================================================
echo "==> Step 4: Adding S3 invoke permission to Lambda..."
aws lambda add-permission \
    --function-name "${LAMBDA_FUNCTION_NAME}" \
    --statement-id "s3-trigger-cv-upload" \
    --action "lambda:InvokeFunction" \
    --principal s3.amazonaws.com \
    --source-arn "arn:aws:s3:::${BUCKET_NAME}" \
    --source-account "${ACCOUNT_ID}" 2>/dev/null || \
    echo "    Permission already exists (OK)."
echo "    ✅ S3 invoke permission configured."
echo ""

# =============================================================================
# STEP 5: Configure S3 Event Notification
# =============================================================================
echo "==> Step 5: Configuring S3 event notification..."
NOTIF_FILE=$(mktemp)
sed "s|LAMBDA_FUNCTION_ARN|${LAMBDA_ARN}|g" "${INFRA_DIR}/s3-notification-config.json" > "${NOTIF_FILE}"

aws s3api put-bucket-notification-configuration \
    --bucket "${BUCKET_NAME}" \
    --notification-configuration file://"${NOTIF_FILE}"
rm -f "${NOTIF_FILE}"
echo "    ✅ S3 event notification configured (uploads/ -> Lambda)."
echo ""

# =============================================================================
# STEP 6: Create IAM User for Streamlit App (optional)
# =============================================================================
echo "==> Step 6: Creating IAM user for Streamlit app..."
if aws iam get-user --user-name "${STREAMLIT_USER_NAME}" 2>/dev/null; then
    echo "    User already exists: ${STREAMLIT_USER_NAME}"
else
    aws iam create-user --user-name "${STREAMLIT_USER_NAME}"
    echo "    ✅ User created: ${STREAMLIT_USER_NAME}"
fi

# Attach the Streamlit user policy
POLICY_FILE=$(mktemp)
sed "s/CV_ANALYZER_BUCKET/${BUCKET_NAME}/g" "${INFRA_DIR}/streamlit-user-policy.json" > "${POLICY_FILE}"
aws iam put-user-policy \
    --user-name "${STREAMLIT_USER_NAME}" \
    --policy-name "${STREAMLIT_POLICY_NAME}" \
    --policy-document file://"${POLICY_FILE}"
rm -f "${POLICY_FILE}"
echo "    ✅ Streamlit user policy attached."

# Create access keys
echo ""
echo "    Creating access keys for Streamlit user..."
KEYS=$(aws iam create-access-key --user-name "${STREAMLIT_USER_NAME}" 2>/dev/null || echo "SKIP")
if [ "${KEYS}" != "SKIP" ]; then
    ACCESS_KEY=$(echo "${KEYS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['AccessKey']['AccessKeyId'])")
    SECRET_KEY=$(echo "${KEYS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['AccessKey']['SecretAccessKey'])")
    echo "    ┌──────────────────────────────────────────────────┐"
    echo "    │  SAVE THESE CREDENTIALS – shown only once!       │"
    echo "    │  Access Key ID    : ${ACCESS_KEY}                │"
    echo "    │  Secret Access Key: ${SECRET_KEY}  │"
    echo "    └──────────────────────────────────────────────────┘"
else
    echo "    ⚠️  Access keys already exist. Delete old keys first if needed."
fi
echo ""

# =============================================================================
# DONE
# =============================================================================
echo "============================================================"
echo "  ✅ Setup Complete!"
echo "============================================================"
echo ""
echo "  S3 Bucket       : ${BUCKET_NAME}"
echo "  Lambda Function : ${LAMBDA_FUNCTION_NAME}"
echo "  Lambda ARN      : ${LAMBDA_ARN}"
echo "  Bedrock Model   : ${BEDROCK_MODEL_ID}"
echo ""
echo "  Next steps:"
echo "  1. Enable Bedrock model access in the AWS Console"
echo "     (see docs/SETUP.md for instructions)"
echo "  2. Copy  streamlit_app/.env.example  to  streamlit_app/.env"
echo "     and update S3_BUCKET_NAME=${BUCKET_NAME}"
echo "  3. Configure AWS credentials for the Streamlit app"
echo "  4. Run:  uv sync && uv run streamlit run streamlit_app/app.py"
echo ""
echo "============================================================"
