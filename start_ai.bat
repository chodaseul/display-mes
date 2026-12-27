@echo off
REM Display MES - local AI screen (double-click). Checks this PC, downloads the two models once, then opens the screen.
setlocal
cd /d "%~dp0"
set OUT=prep_check.txt
echo [%date% %time%] > %OUT%

echo [1/4] Checking this PC...
powershell -NoProfile -Command "'RAM_GB=' + [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory/1GB); 'DISK_FREE_GB=' + [math]::Round((Get-PSDrive C).Free/1GB); 'CAMERA=' + ((Get-PnpDevice -Class Camera -PresentOnly -ErrorAction SilentlyContinue).FriendlyName -join ', '); 'XG5000=' + [bool](Get-ChildItem 'C:\','C:\Program Files (x86)','C:\Program Files' -Directory -Filter 'XG5000*' -ErrorAction SilentlyContinue)" >> %OUT%
where docker >nul 2>nul && (docker --version >> %OUT% 2>&1) || (echo DOCKER=none >> %OUT%)

where ollama >nul 2>nul
if errorlevel 1 (
  if exist "%LOCALAPPDATA%\Programs\Ollama\ollama.exe" (
    set "PATH=%LOCALAPPDATA%\Programs\Ollama;%PATH%"
  ) else (
    echo OLLAMA=none >> %OUT%
    echo [!] Ollama not found. Install it from https://ollama.com and run this file again.
    pause
    exit /b 1
  )
)
ollama --version >> %OUT% 2>&1

echo [2/4] Starting Ollama...
ollama list >nul 2>nul
if errorlevel 1 (
  start "Ollama" /min ollama serve
  timeout /t 6 /nobreak >nul
)

echo [3/4] Downloading models (first time only, about 2.2 GB)...
ollama pull qwen2.5:3b
if errorlevel 1 echo PULL_CHAT=failed >> %OUT%
ollama pull nomic-embed-text
if errorlevel 1 echo PULL_EMBED=failed >> %OUT%
ollama list >> %OUT% 2>&1

echo [4/4] Opening the screen...
if not exist ".venv\Scripts\python.exe" (
  echo VENV=none >> %OUT%
  echo [!] .venv not found. Run in PowerShell: py -m venv .venv
  pause
  exit /b 1
)
".venv\Scripts\python.exe" -m pip install -q -r streamlit\requirements.txt
if errorlevel 1 (echo PIP=failed >> %OUT%) else (echo PIP=ok >> %OUT%)
".venv\Scripts\python.exe" -m streamlit run streamlit\app.py
pause
