# CV Analyzer – AWS Setup & Deployment Guide

A complete guide to setting up, deploying, and running the **CV Analyzer** application, which uses **Streamlit**, **AWS S3**, **AWS Lambda**, and **Amazon Bedrock** to analyze CVs/resumes with AI.

---

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [Prerequisites](#2-prerequisites)
3. [Step 1 – Enable Amazon Bedrock Model Access](#step-1--enable-amazon-bedrock-model-access)
4. [Step 2 – Create the S3 Bucket](#step-2--create-the-s3-bucket)
5. [Step 3 – Create the IAM Role for Lambda](#step-3--create-the-iam-role-for-lambda)
6. [Step 4 – Package and Deploy the Lambda Function](#step-4--package-and-deploy-the-lambda-function)
7. [Step 5 – Configure S3 Event Notification](#step-5--configure-s3-event-notification)
8. [Step 6 – Create IAM User for Streamlit](#step-6--create-iam-user-for-streamlit)
9. [Step 7 – Run the Streamlit Application](#step-7--run-the-streamlit-application)
10. [Automated Setup (Script)](#automated-setup-script)
11. [Testing the Pipeline](#testing-the-pipeline)
12. [Troubleshooting](#troubleshooting)
13. [Cost Considerations](#cost-considerations)
14. [Cleanup](#cleanup)

---

## 1. Architecture Overview

```
┌─────────────────┐        ┌──────────────┐        ┌──────────────────┐
│                  │  PUT   │              │ Event  │                  │
│   Streamlit App  │───────▶│   S3 Bucket  │───────▶│  Lambda Function │
│   (Frontend)     │        │  uploads/*   │        │                  │
│                  │◀───────│  results/*   │◀───────│  (CV Processor)  │
│                  │  GET   │              │  PUT   │                  │
└─────────────────┘        └──────────────┘        └────────┬─────────┘
                                                            │
                                                            │ InvokeModel
                                                            ▼
                                                   ┌──────────────────┐
                                                   │  Amazon Bedrock  │
                                                   │  (Claude 3)      │
                                                   └──────────────────┘
```

### Flow

1. User uploads a CV file (PDF/DOCX/TXT) via the **Streamlit** web app.
2. Streamlit uploads the file to **S3** under the `uploads/` prefix.
3. The S3 PUT event triggers an **AWS Lambda** function.
4. Lambda extracts text from the CV, sends it to **Amazon Bedrock** (Claude 3 Sonnet).
5. Bedrock returns a structured analysis (summary, strengths, gaps, score, recommendations).
6. Lambda writes the JSON result to S3 under the `results/` prefix.
7. Streamlit polls S3 for the result and displays it to the user.

---

## 2. Prerequisites

| Requirement | Details |
|---|---|
| **AWS Account** | Active AWS account with billing enabled |
| **AWS CLI v2** | [Install AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) |
| **Python 3.10+** | Required for Streamlit and Lambda packaging |
| **uv** | Fast Python package manager – [Install uv](https://docs.astral.sh/uv/getting-started/installation/) |
| **IAM Permissions** | Your AWS CLI user needs permissions to create S3, Lambda, IAM, and Bedrock resources |

### Install uv

```bash
# macOS / Linux
curl -LsSf https://astral.sh/uv/install.sh | sh

# Or via pip (if you prefer)
pip install uv

# Verify installation
uv --version
```

### Configure AWS CLI

```bash
aws configure
# Enter your:
#   AWS Access Key ID
#   AWS Secret Access Key
#   Default region (e.g., us-east-1)
#   Default output format (json)
```

Verify:

```bash
aws sts get-caller-identity
```

---

## Step 1 – Enable Amazon Bedrock Model Access

> ⚠️ **This step MUST be done in the AWS Console. It cannot be automated via CLI.**

1. Sign in to the [AWS Console](https://console.aws.amazon.com/).
2. Navigate to **Amazon Bedrock** service.
3. In the left sidebar, click **Model access**.
4. Click **Manage model access** (or **Modify model access**).
5. Find **Anthropic → Claude 3 Sonnet** and check the box.
6. Click **Request model access** / **Save changes**.
7. Wait for the status to show **Access granted** (usually instant, sometimes takes a few minutes).

### Verify via CLI

```bash
aws bedrock list-foundation-models \
    --region us-east-1 \
    --query "modelSummaries[?modelId=='anthropic.claude-3-sonnet-20240229-v1:0'].{id:modelId,status:modelLifecycle.status}" \
    --output table
```

> **Note:** Bedrock is available in select regions. Recommended: **us-east-1** (N. Virginia) or **us-west-2** (Oregon).

---

## Step 2 – Create the S3 Bucket

### 2.1 Create the Bucket

```bash
# Choose a globally unique bucket name
export BUCKET_NAME="cv-analyzer-bucket-$(date +%s)"
export AWS_REGION="us-east-1"

# Create the bucket
aws s3api create-bucket \
    --bucket "${BUCKET_NAME}" \
    --region "${AWS_REGION}"

# For regions OTHER than us-east-1, add:
#    --create-bucket-configuration LocationConstraint="${AWS_REGION}"
```

### 2.2 Block Public Access

```bash
aws s3api put-public-access-block \
    --bucket "${BUCKET_NAME}" \
    --public-access-block-configuration \
    "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"
```

### 2.3 Enable Versioning (Recommended)

```bash
aws s3api put-bucket-versioning \
    --bucket "${BUCKET_NAME}" \
    --versioning-configuration Status=Enabled
```

### 2.4 Verify

```bash
aws s3api head-bucket --bucket "${BUCKET_NAME}"
echo "Bucket created: ${BUCKET_NAME}"
```

---

## Step 3 – Create the IAM Role for Lambda

### 3.1 Create the Trust Policy

The trust policy allows Lambda to assume the role. It's already in `infrastructure/lambda-trust-policy.json`:

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Principal": { "Service": "lambda.amazonaws.com" },
            "Action": "sts:AssumeRole"
        }
    ]
}
```

### 3.2 Create the IAM Role

```bash
aws iam create-role \
    --role-name cv-analyzer-lambda-role \
    --assume-role-policy-document file://infrastructure/lambda-trust-policy.json \
    --description "Role for CV Analyzer Lambda function"
```

### 3.3 Attach the Execution Policy

First, update the bucket name in the policy file:

```bash
sed "s/CV_ANALYZER_BUCKET/${BUCKET_NAME}/g" \
    infrastructure/lambda-execution-policy.json > /tmp/lambda-policy.json
```

Then attach:

```bash
aws iam put-role-policy \
    --role-name cv-analyzer-lambda-role \
    --policy-name cv-analyzer-lambda-policy \
    --policy-document file:///tmp/lambda-policy.json
```

### 3.4 Wait for IAM Propagation

```bash
echo "Waiting 10 seconds for IAM role propagation..."
sleep 10
```

### 3.5 Get the Role ARN

```bash
LAMBDA_ROLE_ARN=$(aws iam get-role \
    --role-name cv-analyzer-lambda-role \
    --query 'Role.Arn' --output text)
echo "Role ARN: ${LAMBDA_ROLE_ARN}"
```

---

## Step 4 – Package and Deploy the Lambda Function

### 4.1 Package the Lambda

```bash
cd lambda/
chmod +x package.sh
./package.sh
cd ..
```

This creates `lambda/lambda_deployment.zip` containing the function code and all dependencies (PyPDF2, python-docx, boto3). The script uses `uv pip install` for fast dependency resolution.

### 4.2 Deploy the Lambda Function

```bash
aws lambda create-function \
    --function-name cv-analyzer-lambda \
    --runtime python3.12 \
    --role "${LAMBDA_ROLE_ARN}" \
    --handler lambda_function.lambda_handler \
    --zip-file fileb://lambda/lambda_deployment.zip \
    --timeout 120 \
    --memory-size 512 \
    --environment "Variables={
        BEDROCK_MODEL_ID=anthropic.claude-3-sonnet-20240229-v1:0,
        BEDROCK_REGION=${AWS_REGION},
        S3_RESULTS_PREFIX=results/,
        MAX_CONTENT_LENGTH=50000
    }" \
    --description "CV Analyzer - processes CVs with Amazon Bedrock"
```

### 4.3 Get the Lambda ARN

```bash
LAMBDA_ARN=$(aws lambda get-function \
    --function-name cv-analyzer-lambda \
    --query 'Configuration.FunctionArn' --output text)
echo "Lambda ARN: ${LAMBDA_ARN}"
```

---

## Step 5 – Configure S3 Event Notification

### 5.1 Grant S3 Permission to Invoke Lambda

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

aws lambda add-permission \
    --function-name cv-analyzer-lambda \
    --statement-id s3-trigger-cv-upload \
    --action lambda:InvokeFunction \
    --principal s3.amazonaws.com \
    --source-arn "arn:aws:s3:::${BUCKET_NAME}" \
    --source-account "${ACCOUNT_ID}"
```

### 5.2 Configure S3 Bucket Notification

Update the notification config with the Lambda ARN:

```bash
sed "s|LAMBDA_FUNCTION_ARN|${LAMBDA_ARN}|g" \
    infrastructure/s3-notification-config.json > /tmp/s3-notif.json

aws s3api put-bucket-notification-configuration \
    --bucket "${BUCKET_NAME}" \
    --notification-configuration file:///tmp/s3-notif.json
```

### 5.3 Verify the Notification

```bash
aws s3api get-bucket-notification-configuration --bucket "${BUCKET_NAME}"
```

You should see a `LambdaFunctionConfigurations` entry with your Lambda ARN and the `uploads/` prefix filter.

---

## Step 6 – Create IAM User for Streamlit

> This creates a dedicated IAM user with **minimal permissions** for the Streamlit app. Alternatively, you can use your own AWS credentials or an EC2 instance role.

### 6.1 Create the IAM User

```bash
aws iam create-user --user-name cv-analyzer-streamlit-user
```

### 6.2 Attach the Policy

```bash
sed "s/CV_ANALYZER_BUCKET/${BUCKET_NAME}/g" \
    infrastructure/streamlit-user-policy.json > /tmp/streamlit-policy.json

aws iam put-user-policy \
    --user-name cv-analyzer-streamlit-user \
    --policy-name cv-analyzer-streamlit-policy \
    --policy-document file:///tmp/streamlit-policy.json
```

### 6.3 Create Access Keys

```bash
aws iam create-access-key --user-name cv-analyzer-streamlit-user
```

> ⚠️ **Save the `AccessKeyId` and `SecretAccessKey` immediately!** They are shown only once.

### 6.4 Configure Credentials for Streamlit

Option A — **AWS CLI profile**:
```bash
aws configure --profile cv-analyzer
# Enter the access key and secret from above
```
Then set: `export AWS_PROFILE=cv-analyzer`

Option B — **Environment variables**:
```bash
export AWS_ACCESS_KEY_ID=AKIA...
export AWS_SECRET_ACCESS_KEY=...
export AWS_DEFAULT_REGION=us-east-1
```

Option C — **~/.aws/credentials** file (added automatically by `aws configure`).

---

## Step 7 – Run the Streamlit Application

### 7.1 Install Dependencies

```bash
# From the project root (cv-analyzer/)
uv sync
```

This reads `pyproject.toml`, creates a virtual environment in `.venv/`, and installs all dependencies.

### 7.2 Configure Environment

```bash
cd streamlit_app/
cp .env.example .env
```

Edit `.env` and set your bucket name:

```env
AWS_REGION=us-east-1
S3_BUCKET_NAME=cv-analyzer-bucket-YOUR-UNIQUE-SUFFIX
S3_UPLOAD_PREFIX=uploads/
S3_RESULTS_PREFIX=results/
MAX_FILE_SIZE_MB=10
```

### 7.3 Run the App

```bash
# From the project root
uv run streamlit run streamlit_app/app.py
```

The app will open at **http://localhost:8501**.

---

## Automated Setup (Script)

Instead of manual steps, you can use the provided setup script:

```bash
# 0. Install uv (if not already installed)
curl -LsSf https://astral.sh/uv/install.sh | sh

# 1. Package the Lambda first
cd lambda/
chmod +x package.sh
./package.sh
cd ..

# 2. Run the infrastructure setup
cd infrastructure/
chmod +x setup_aws.sh
export AWS_REGION=us-east-1
export S3_BUCKET_NAME=cv-analyzer-bucket-$(date +%s)
./setup_aws.sh
cd ..

# 3. Install project dependencies
uv sync
```

The script will:
- Create the S3 bucket with security settings
- Create the IAM role and policies for Lambda
- Deploy the Lambda function
- Configure S3 → Lambda event notification
- Create a dedicated IAM user for the Streamlit app
- Print the access keys (save them!)

---

## Testing the Pipeline

### Test 1: Direct Lambda Invocation

Create a test file in S3:

```bash
echo "John Doe - Software Engineer with 5 years of experience in Python, AWS, and React." > /tmp/test_cv.txt

aws s3 cp /tmp/test_cv.txt "s3://${BUCKET_NAME}/uploads/test-001/test_cv.txt"
```

Check Lambda logs:

```bash
aws logs tail "/aws/lambda/cv-analyzer-lambda" --follow
```

Check for results:

```bash
# Wait ~30 seconds, then:
aws s3 ls "s3://${BUCKET_NAME}/results/test-001/"
aws s3 cp "s3://${BUCKET_NAME}/results/test-001/analysis.json" -
```

### Test 2: End-to-End via Streamlit

1. Start the Streamlit app.
2. Upload a sample PDF or DOCX CV.
3. Watch the progress bar – results should appear in ~30-60 seconds.

---

## Troubleshooting

### Common Issues

| Problem | Solution |
|---|---|
| **"NoCredentialsError"** in Streamlit | Run `aws configure` or set `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` env vars |
| **Lambda times out** | Increase timeout: `aws lambda update-function-configuration --function-name cv-analyzer-lambda --timeout 180` |
| **"AccessDeniedException" from Bedrock** | Ensure Bedrock model access is enabled in the Console (Step 1) |
| **S3 notification not triggering Lambda** | Check the notification config: `aws s3api get-bucket-notification-configuration --bucket $BUCKET_NAME` |
| **Empty text extracted from PDF** | The PDF may be image-based (scanned). This demo supports text-based PDFs only |
| **"ResourceNotFoundException" for Lambda** | Ensure the Lambda function was created in the same region |
| **Results not appearing** | Check Lambda CloudWatch logs: `aws logs tail /aws/lambda/cv-analyzer-lambda --follow` |

### Viewing Lambda Logs

```bash
# Recent logs
aws logs tail "/aws/lambda/cv-analyzer-lambda" --since 1h

# Follow in real-time
aws logs tail "/aws/lambda/cv-analyzer-lambda" --follow

# Filter errors only
aws logs filter-log-events \
    --log-group-name "/aws/lambda/cv-analyzer-lambda" \
    --filter-pattern "ERROR"
```

### Testing Bedrock Directly

```bash
aws bedrock-runtime invoke-model \
    --model-id anthropic.claude-3-sonnet-20240229-v1:0 \
    --content-type "application/json" \
    --accept "application/json" \
    --body '{"anthropic_version":"bedrock-2023-05-31","max_tokens":100,"messages":[{"role":"user","content":"Say hello"}]}' \
    /tmp/bedrock-test.json

cat /tmp/bedrock-test.json
```

---

## Cost Considerations

| Service | Approximate Cost |
|---|---|
| **S3** | ~$0.023/GB/month storage + $0.005/1000 PUT requests |
| **Lambda** | First 1M requests free, then $0.20/1M requests + compute time |
| **Bedrock (Claude 3 Sonnet)** | ~$0.003/1K input tokens + $0.015/1K output tokens |
| **CloudWatch Logs** | ~$0.50/GB ingested |

**Estimated cost per CV analysis:** $0.01 – $0.05 depending on CV length.

---

## Cleanup

To delete all resources when you're done:

```bash
# 1. Empty and delete the S3 bucket
aws s3 rm "s3://${BUCKET_NAME}" --recursive
aws s3api delete-bucket --bucket "${BUCKET_NAME}"

# 2. Delete the Lambda function
aws lambda delete-function --function-name cv-analyzer-lambda

# 3. Delete the IAM role and policies
aws iam delete-role-policy \
    --role-name cv-analyzer-lambda-role \
    --policy-name cv-analyzer-lambda-policy
aws iam delete-role --role-name cv-analyzer-lambda-role

# 4. Delete the Streamlit IAM user
aws iam delete-user-policy \
    --user-name cv-analyzer-streamlit-user \
    --policy-name cv-analyzer-streamlit-policy
# List and delete access keys first
ACCESS_KEY_ID=$(aws iam list-access-keys \
    --user-name cv-analyzer-streamlit-user \
    --query 'AccessKeyMetadata[0].AccessKeyId' --output text)
aws iam delete-access-key \
    --user-name cv-analyzer-streamlit-user \
    --access-key-id "${ACCESS_KEY_ID}"
aws iam delete-user --user-name cv-analyzer-streamlit-user

# 5. Delete CloudWatch log group
aws logs delete-log-group \
    --log-group-name /aws/lambda/cv-analyzer-lambda
```

---

## Project Structure

```
cv-analyzer/
├── pyproject.toml                     # Project config & dependencies (uv)
├── uv.lock                            # Locked dependency versions
├── README.md                          # This file
├── docs/
│   └── SETUP.md                       # Detailed setup guide (same content)
├── streamlit_app/
│   ├── app.py                         # Streamlit frontend application
│   └── .env.example                   # Environment variable template
├── lambda/
│   ├── lambda_function.py             # Lambda handler + Bedrock integration
│   ├── requirements.txt               # Lambda Python dependencies
│   └── package.sh                     # Script to build Lambda deployment ZIP
└── infrastructure/
    ├── setup_aws.sh                   # Automated AWS resource creation
    ├── lambda-trust-policy.json       # IAM trust policy for Lambda role
    ├── lambda-execution-policy.json   # IAM permissions for Lambda
    ├── streamlit-user-policy.json     # IAM permissions for Streamlit user
    └── s3-notification-config.json    # S3 event notification template
```

---

## Alternative Bedrock Models

You can switch the Bedrock model by changing the `BEDROCK_MODEL_ID` environment variable on the Lambda function:

| Model | Model ID | Notes |
|---|---|---|
| Claude 3 Sonnet | `anthropic.claude-3-sonnet-20240229-v1:0` | Default – good balance of speed/quality |
| Claude 3 Haiku | `anthropic.claude-3-haiku-20240307-v1:0` | Faster and cheaper |
| Claude 3.5 Sonnet | `anthropic.claude-3-5-sonnet-20241022-v2:0` | Higher quality |
| Amazon Titan Text | `amazon.titan-text-express-v1` | Amazon's own model |

Update via CLI:
```bash
aws lambda update-function-configuration \
    --function-name cv-analyzer-lambda \
    --environment "Variables={BEDROCK_MODEL_ID=anthropic.claude-3-haiku-20240307-v1:0,BEDROCK_REGION=us-east-1,S3_RESULTS_PREFIX=results/,MAX_CONTENT_LENGTH=50000}"
```
