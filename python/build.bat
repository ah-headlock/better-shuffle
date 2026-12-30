@echo off
setlocal
title Building Better Shuffle
rem Makes dist\BetterShuffle.exe. Needs Python 3.10+ on this PC and an internet connection.
rem The people you give the exe to don't need Python.
set "SRC=%~dp0"
set "WORK=%TEMP%\BetterShuffleBuild"

set "PY=python"
python -c "import sys; sys.exit(sys.version_info < (3,10))" >nul 2>&1
if errorlevel 1 set "PY=py -3"
%PY% -c "import sys; sys.exit(sys.version_info < (3,10))" >nul 2>&1
if errorlevel 1 (
  echo Can't find Python 3.10 or later. Install it from python.org, then try again.
  goto :fail
)

echo [1/3] Getting the packaging tool...
%PY% -m venv "%WORK%\venv" || goto :fail
"%WORK%\venv\Scripts\python.exe" -m pip install --quiet --disable-pip-version-check --upgrade "pyinstaller>=6.11,<7" || goto :fail

echo [2/3] Building. This takes a minute or two...
"%WORK%\venv\Scripts\python.exe" -m PyInstaller --noconfirm --clean --onefile --windowed --log-level ERROR ^
  --name BetterShuffle --icon "%SRC%app.ico" --version-file "%SRC%version.txt" ^
  --add-data "%SRC%ui.html;." --add-data "%SRC%app.ico;." ^
  --distpath "%SRC%dist" --workpath "%WORK%\work" --specpath "%WORK%" "%SRC%app.py" || goto :fail

echo [3/3] Checking it works...
start "" /wait "%SRC%dist\BetterShuffle.exe" selftest
if errorlevel 1 (
  echo It built, but the check failed.
  goto :fail
)
echo.
echo Done: "%SRC%dist\BetterShuffle.exe"
explorer /select,"%SRC%dist\BetterShuffle.exe"
pause
exit /b 0

:fail
echo.
echo The build didn't finish. Copy the text above and send it to Claude.
pause
exit /b 1
