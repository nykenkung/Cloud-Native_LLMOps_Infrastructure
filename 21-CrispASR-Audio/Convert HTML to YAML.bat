@echo off
setlocal enabledelayedexpansion

REM Double-click to convert My-CrispASR-Kokoro-ONNX-WebUI.html in the same folder,
REM or drag and drop any .html file onto this .bat file.

set "INPUT_HTML=%~1"
if "%INPUT_HTML%"=="" set "INPUT_HTML=%~dp0My-CrispASR-Kokoro-ONNX-WebUI.html"
set "OUTPUT_YAML=%~dp0My-CrispASR-Kokoro-ONNX-WebUI.yaml"

if not exist "%INPUT_HTML%" (
  echo [ERROR] Input HTML file not found: "%INPUT_HTML%"
  pause
  exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$inPath = '%INPUT_HTML%';" ^
  "$outPath = '%OUTPUT_YAML%';" ^
  "$lines = [System.IO.File]::ReadAllLines($inPath, [System.Text.UTF8Encoding]::new($false));" ^
  "$sb = [System.Text.StringBuilder]::new();" ^
  "[void]$sb.AppendLine('apiVersion: v1');" ^
  "[void]$sb.AppendLine('kind: ConfigMap');" ^
  "[void]$sb.AppendLine('metadata:');" ^
  "[void]$sb.AppendLine('  name: my-crispasr-kokoro-onnx-webui');" ^
  "[void]$sb.AppendLine('  namespace: crispasr');" ^
  "[void]$sb.AppendLine('data:');" ^
  "[void]$sb.AppendLine('  My-CrispASR-Kokoro-ONNX-WebUI.html: |');" ^
  "foreach ($line in $lines) {" ^
  "  if ($line.Length -eq 0) { [void]$sb.AppendLine(''); }" ^
  "  else { [void]$sb.AppendLine('    ' + $line); }" ^
  "}" ^
  "[System.IO.File]::WriteAllText($outPath, $sb.ToString(), [System.Text.UTF8Encoding]::new($false));"

if errorlevel 1 (
  echo [ERROR] Failed to generate YAML.
  pause
  exit /b 1
)

echo [OK] Generated: "%OUTPUT_YAML%"
pause