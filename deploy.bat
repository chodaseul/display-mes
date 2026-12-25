@echo off
REM Display MES - upload changes to GitHub (double-click). Streamlit Cloud / Vercel redeploy automatically.
cd /d "%~dp0"
git add .
git commit -m "update %date% %time:~0,5%"
git push
echo.
echo [OK] Pushed. Deployed sites update in 1-2 minutes.
pause
