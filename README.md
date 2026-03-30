# 📄 CV Analyzer

AI-powered CV/Resume analysis using **Streamlit**, **AWS S3**, **AWS Lambda**, and **Amazon Bedrock (Claude 3)**.

Upload your CV and instantly receive:
- 📝 Professional summary
- 💪 Key strengths
- 🔍 Gaps & areas for improvement
- ⭐ Overall score (1-10)
- 💡 Actionable recommendations

## Architecture

```
Streamlit App  ──▶  S3 (uploads/)  ──▶  Lambda  ──▶  Bedrock (Claude 3)
     ◀──────────  S3 (results/)  ◀───────┘
```

## Quick Start

### 1. Set Up AWS Infrastructure

```bash
# Install uv (if not already installed)
curl -LsSf https://astral.sh/uv/install.sh | sh

# Package the Lambda function
cd lambda && chmod +x package.sh && ./package.sh && cd ..

# Run the automated setup script
cd infrastructure && chmod +x setup_aws.sh && ./setup_aws.sh && cd ..
```

### 2. Run the Streamlit App

```bash
# Install project dependencies with uv
uv sync

# Configure environment
cd streamlit_app
cp .env.example .env  # Edit with your bucket name

# Run the app
cd ..
uv run streamlit run streamlit_app/app.py
```

### 3. Upload a CV and Get Analysis!

Open **http://localhost:8501** in your browser.

## Documentation

See **[docs/SETUP.md](docs/SETUP.md)** for the complete step-by-step AWS setup guide, including:
- Manual setup instructions for each AWS service
- IAM policies explained
- Troubleshooting guide
- Cost estimates
- Cleanup instructions

## Supported File Types

| Format | Extension | Library Used |
|---|---|---|
| PDF | `.pdf` | PyPDF2 |
| Word Document | `.docx` / `.doc` | python-docx |
| Plain Text | `.txt` | Built-in |

## License

MIT
