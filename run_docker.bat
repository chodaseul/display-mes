@echo off
REM Display MES - run shop-floor + monitoring screens with Docker (double-click). Needs Docker Desktop and .env
cd /d "%~dp0"
docker info >nul 2>nul
if errorlevel 1 (
  echo [!] Docker is not running. Start Docker Desktop and run this file again.
  pause
  exit /b 1
)
if not exist ".env" (
  echo [!] .env not found. Copy .env.example to .env and fill in DATABASE_URL.
  pause
  exit /b 1
)
docker compose up -d --build --wait
if errorlevel 1 (
  docker compose logs --tail 30
  pause
  exit /b 1
)
start http://localhost:8501
start http://localhost:8080
echo [OK] Shop floor http://localhost:8501 / Monitoring http://localhost:8080
echo Press any key to stop both screens.
pause >nul
docker compose down
