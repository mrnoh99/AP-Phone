# Windows 용 실행 스크립트 예시. PIN·토큰은 이 파일에 적지 않고, 본인만 읽을 수 있는 별도 파일에서 읽는다.
#   %USERPROFILE%\.apphone-bridge.env  (한 줄에 KEY=VALUE:  APPHONE_PIN=...  /  APPHONE_BRIDGE_TOKEN=...)
#   권한 제한: icacls "$env:USERPROFILE\.apphone-bridge.env" /inheritance:r /grant:r "$($env:USERNAME):R"
$envFile = Join-Path $env:USERPROFILE ".apphone-bridge.env"
Get-Content $envFile | ForEach-Object {
    if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.+?)\s*$') { Set-Item -Path "Env:$($Matches[1])" -Value $Matches[2] }
}
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
# 본체 IP·포트를 모르면 `pip install zeroconf` 후 --host/--port 를 빼고 Bonjour 검색을 쓴다
py -3 (Join-Path $dir "..\apphone_bridge.py") --host 본체IP --port 본체포트 --listen 127.0.0.1
