@echo off
REM Display MES - run shop-floor screen (double-click)
cd /d "%~dp0"
if not exist ".venv\Scripts\python.exe" (
  echo [!] .venv not found. Run in PowerShell: py -m venv .venv
  pause
  exit /b 1
)
".venv\Scripts\python.exe" -m streamlit run streamlit\app.py
pause
