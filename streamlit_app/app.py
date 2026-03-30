"""
CV Analyzer - Streamlit Application
Uploads CVs to S3 and displays AI-powered analysis results.
"""

import os
import json
import time
import uuid
import streamlit as st
import boto3
from botocore.exceptions import ClientError, NoCredentialsError
from dotenv import load_dotenv

# Load environment variables
load_dotenv()

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
AWS_REGION = os.getenv("AWS_REGION", "us-east-1")
S3_BUCKET_NAME = os.getenv("S3_BUCKET_NAME", "cv-analyzer-bucket")
S3_UPLOAD_PREFIX = os.getenv("S3_UPLOAD_PREFIX", "uploads/")
S3_RESULTS_PREFIX = os.getenv("S3_RESULTS_PREFIX", "results/")
MAX_FILE_SIZE_MB = int(os.getenv("MAX_FILE_SIZE_MB", "10"))
ALLOWED_EXTENSIONS = {".pdf", ".docx", ".doc", ".txt"}

# ---------------------------------------------------------------------------
# AWS Clients
# ---------------------------------------------------------------------------


@st.cache_resource
def get_s3_client():
    """Create a cached S3 client."""
    return boto3.client("s3", region_name=AWS_REGION)


# ---------------------------------------------------------------------------
# Helper Functions
# ---------------------------------------------------------------------------


def validate_file(uploaded_file) -> tuple[bool, str]:
    """Validate the uploaded file type and size."""
    if uploaded_file is None:
        return False, "No file uploaded."

    file_ext = os.path.splitext(uploaded_file.name)[1].lower()
    if file_ext not in ALLOWED_EXTENSIONS:
        return (
            False,
            f"Unsupported file type: **{file_ext}**. Allowed: {', '.join(ALLOWED_EXTENSIONS)}",
        )

    size_mb = uploaded_file.size / (1024 * 1024)
    if size_mb > MAX_FILE_SIZE_MB:
        return (
            False,
            f"File too large ({size_mb:.1f} MB). Maximum allowed: {MAX_FILE_SIZE_MB} MB.",
        )

    return True, "File is valid."


def upload_to_s3(uploaded_file, s3_client) -> tuple[bool, str, str]:
    """Upload a file to S3 and return (success, message, s3_key)."""
    try:
        file_ext = os.path.splitext(uploaded_file.name)[1].lower()
        unique_id = str(uuid.uuid4())
        safe_name = uploaded_file.name.replace(" ", "_")
        s3_key = f"{S3_UPLOAD_PREFIX}{unique_id}/{safe_name}"

        content_types = {
            ".pdf": "application/pdf",
            ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            ".doc": "application/msword",
            ".txt": "text/plain",
        }

        s3_client.upload_fileobj(
            uploaded_file,
            S3_BUCKET_NAME,
            s3_key,
            ExtraArgs={
                "ContentType": content_types.get(file_ext, "application/octet-stream"),
                "Metadata": {
                    "original-filename": uploaded_file.name,
                    "upload-id": unique_id,
                },
            },
        )
        return True, "File uploaded successfully!", s3_key

    except NoCredentialsError:
        return (
            False,
            "❌ AWS credentials not found. Please configure your AWS credentials.",
            "",
        )
    except ClientError as e:
        return False, f"❌ AWS Error: {e.response['Error']['Message']}", ""
    except Exception as e:
        return False, f"❌ Unexpected error: {str(e)}", ""


def poll_for_results(
    s3_client, s3_key: str, max_wait: int = 120, interval: int = 5
) -> dict | None:
    """
    Poll S3 for the Lambda analysis result.
    The Lambda writes results to:  results/<upload-id>/analysis.json
    """
    # Extract the unique_id from the upload key
    # Key format: uploads/<uuid>/filename.ext
    parts = s3_key.split("/")
    if len(parts) < 3:
        return None
    unique_id = parts[1]
    result_key = f"{S3_RESULTS_PREFIX}{unique_id}/analysis.json"

    elapsed = 0
    while elapsed < max_wait:
        try:
            response = s3_client.get_object(Bucket=S3_BUCKET_NAME, Key=result_key)
            body = response["Body"].read().decode("utf-8")
            return json.loads(body)
        except s3_client.exceptions.NoSuchKey:
            time.sleep(interval)
            elapsed += interval
        except ClientError as e:
            if e.response["Error"]["Code"] == "NoSuchKey":
                time.sleep(interval)
                elapsed += interval
            else:
                st.error(f"Error checking results: {e.response['Error']['Message']}")
                return None
    return None


def render_analysis(analysis: dict):
    """Render the CV analysis results in a nice Streamlit layout."""

    st.markdown("---")
    st.header("📄 CV Analysis Report")

    # Summary
    if "summary" in analysis:
        st.subheader("📝 Summary")
        st.markdown(analysis["summary"])

    # Strengths
    if "strengths" in analysis:
        st.subheader("💪 Strengths")
        strengths = analysis["strengths"]
        if isinstance(strengths, list):
            for s in strengths:
                st.markdown(f"✅ {s}")
        else:
            st.markdown(strengths)

    # Gaps / Areas for Improvement
    if "gaps" in analysis:
        st.subheader("🔍 Gaps & Areas for Improvement")
        gaps = analysis["gaps"]
        if isinstance(gaps, list):
            for g in gaps:
                st.markdown(f"⚠️ {g}")
        else:
            st.markdown(gaps)

    # Overall Score (if provided)
    if "overall_score" in analysis:
        st.subheader("⭐ Overall Score")
        score = analysis["overall_score"]
        st.metric(label="Score", value=f"{score}/10")

    # Recommendations
    if "recommendations" in analysis:
        st.subheader("💡 Recommendations")
        recs = analysis["recommendations"]
        if isinstance(recs, list):
            for r in recs:
                st.markdown(f"🔹 {r}")
        else:
            st.markdown(recs)

    # Raw JSON expander
    with st.expander("🔧 View Raw JSON Response"):
        st.json(analysis)


# ---------------------------------------------------------------------------
# Streamlit UI
# ---------------------------------------------------------------------------


def main():
    st.set_page_config(
        page_title="CV Analyzer",
        page_icon="📄",
        layout="wide",
        initial_sidebar_state="expanded",
    )

    # Sidebar
    with st.sidebar:
        st.image("https://img.icons8.com/fluency/96/resume.png", width=80)
        st.title("CV Analyzer")
        st.markdown(
            """
            **Powered by AWS Bedrock AI**

            Upload your CV and get an instant AI-powered analysis including:
            - 📝 Professional summary
            - 💪 Key strengths
            - 🔍 Gaps & improvements
            - 💡 Recommendations
            """
        )
        st.markdown("---")
        st.caption(f"Region: `{AWS_REGION}`")
        st.caption(f"Bucket: `{S3_BUCKET_NAME}`")
        st.caption(f"Max file size: `{MAX_FILE_SIZE_MB} MB`")

    # Main content
    st.title("📄 CV Analyzer")
    st.markdown(
        "Upload your CV to receive an AI-powered analysis of your strengths and areas for improvement."
    )

    # File uploader
    uploaded_file = st.file_uploader(
        "Choose your CV file",
        type=["pdf", "docx", "doc", "txt"],
        help=f"Supported formats: PDF, DOCX, DOC, TXT. Max size: {MAX_FILE_SIZE_MB} MB.",
    )

    if uploaded_file is not None:
        # Show file info
        col1, col2, col3 = st.columns(3)
        with col1:
            st.metric("File Name", uploaded_file.name)
        with col2:
            st.metric("File Size", f"{uploaded_file.size / 1024:.1f} KB")
        with col3:
            st.metric("File Type", os.path.splitext(uploaded_file.name)[1].upper())

    # Upload button
    if st.button(
        "🚀 Upload & Analyze", type="primary", disabled=(uploaded_file is None)
    ):
        # Validate
        is_valid, message = validate_file(uploaded_file)
        if not is_valid:
            st.error(message)
            return

        s3_client = get_s3_client()

        # Upload to S3
        with st.spinner("⬆️ Uploading CV to S3..."):
            success, msg, s3_key = upload_to_s3(uploaded_file, s3_client)

        if not success:
            st.error(msg)
            return

        st.success(f"✅ {msg}")
        st.info(f"S3 Key: `{s3_key}`")

        # Poll for results
        with st.spinner("🤖 AI is analyzing your CV... This may take up to 2 minutes."):
            progress_bar = st.progress(0)
            max_wait = 120
            interval = 5
            steps = max_wait // interval
            result = None

            for i in range(steps):
                progress_bar.progress((i + 1) / steps)
                try:
                    parts = s3_key.split("/")
                    unique_id = parts[1]
                    result_key = f"{S3_RESULTS_PREFIX}{unique_id}/analysis.json"
                    response = s3_client.get_object(
                        Bucket=S3_BUCKET_NAME, Key=result_key
                    )
                    body = response["Body"].read().decode("utf-8")
                    result = json.loads(body)
                    break
                except (ClientError, s3_client.exceptions.NoSuchKey):
                    time.sleep(interval)
                except Exception:
                    time.sleep(interval)

            progress_bar.progress(1.0)

        if result:
            st.balloons()
            render_analysis(result)
        else:
            st.warning(
                "⏱️ Analysis is taking longer than expected. "
                "The results will appear in S3 once processing completes. "
                "Please check back in a few minutes."
            )

    # Footer
    st.markdown("---")
    st.caption("Built with Streamlit • AWS S3 • AWS Lambda • Amazon Bedrock")


if __name__ == "__main__":
    main()
