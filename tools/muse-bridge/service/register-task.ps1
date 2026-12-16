# 로그온할 때 중계기를 자동 실행하는 작업 스케줄러 등록 예시(관리자 권한 PowerShell 에서 한 번 실행).
# 실패하면 다시 시작하도록 해 두었다. 지우려면: Unregister-ScheduledTask -TaskName "AP-Phone Bridge" -Confirm:$false
$script = Join-Path $PSScriptRoot "run-bridge.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
$trigger = New-ScheduledTaskTrigger -AtLogOn
$settings = New-ScheduledTaskSettingsSet -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName "AP-Phone Bridge" -Action $action -Trigger $trigger -Settings $settings -Description "AP-Phone bridge" -Force
