# Display MES 현장 화면 (Streamlit) · 비밀값은 이미지에 넣지 않고 실행할 때 .env 를 붙인다
FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 TZ=Asia/Seoul
WORKDIR /app
COPY streamlit/requirements.txt streamlit/requirements.txt
RUN pip install --no-cache-dir -r streamlit/requirements.txt
COPY .streamlit/config.toml .streamlit/config.toml
COPY README.md ./
COPY docs/features.md docs/screens-guide.md docs/database.md docs/setup.md docs/
COPY ml/README.md ml/README.md
COPY streamlit streamlit
COPY web/dashboard web/dashboard
RUN useradd --create-home mes
USER mes
EXPOSE 8501
HEALTHCHECK --interval=15s --timeout=4s --start-period=20s CMD ["python", "-c", "import urllib.request as u; u.urlopen('http://localhost:8501/_stcore/health', timeout=3)"]
CMD ["streamlit", "run", "streamlit/app.py", "--server.port=8501", "--server.address=0.0.0.0", "--server.headless=true", "--browser.gatherUsageStats=false"]
