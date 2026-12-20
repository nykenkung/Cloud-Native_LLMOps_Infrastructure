@echo off
set "IN=%~1"
if "%IN%"=="" set "IN=%~dp0My-CrispASR-Kokoro-ONNX-WebUI.html"
set "OUT=%~dp0My-CrispASR-Kokoro-ONNX-WebUI.yaml"
set "SELF=%~f0"

powershell -NoProfile -Command "$h=([IO.File]::ReadAllText($env:SELF)-split'(?m)^:HEADER\r?\n',2)[1].TrimEnd();$b=[IO.File]::ReadAllLines($env:IN)|%%{if($_){'    '+$_}else{''}};[IO.File]::WriteAllLines($env:OUT,[string[]](@($h)+$b),[Text.UTF8Encoding]::new($false))"
pause
exit /b

:HEADER
apiVersion: v1
kind: ConfigMap
metadata:
  name: my-crispasr-kokoro-onnx-webui
  namespace: crispasr
data:
  My-CrispASR-Kokoro-ONNX-WebUI.html: |