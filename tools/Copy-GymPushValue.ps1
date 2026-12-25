param(
    [Parameter(Mandatory)]
    [ValidateSet('VAPID_PUBLIC_KEY','VAPID_PRIVATE_KEY','GYM_PUSH_TOKEN')]
    [string]$Name,
    [guid]$CleanupId = [guid]::Empty
)

# Windows PowerShell, under the Windows account that created the DPAPI file.
$ErrorActionPreference = 'Stop'
if ($CleanupId -ne [guid]::Empty) {
    Start-Sleep -Seconds 120
}
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.Windows.Forms
$path = Join-Path $env:LOCALAPPDATA 'GymWebAppSecrets\push.dpapi'
$bytes = [Security.Cryptography.ProtectedData]::Unprotect(
    [IO.File]::ReadAllBytes($path), $null, 'CurrentUser'
)
try {
    $values = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
    $value = $values.$Name
    if (!$value) { throw 'Missing value' }
    if ($CleanupId -ne [guid]::Empty) {
        # A fresh copy of the same key gets its own full timeout.
        if ([Windows.Forms.Clipboard]::ContainsData("GymPush-$CleanupId") -and
            [Windows.Forms.Clipboard]::GetText() -ceq $value) {
            [Windows.Forms.Clipboard]::Clear()
        }
        return
    }
    $copyId = [guid]::NewGuid()
    $data = New-Object System.Windows.Forms.DataObject
    $data.SetText($value, [Windows.Forms.TextDataFormat]::UnicodeText)
    $data.SetData('ExcludeClipboardContentFromMonitorProcessing', [IO.MemoryStream]::new([byte[]](0,0,0,0)))
    $data.SetData("GymPush-$copyId", [IO.MemoryStream]::new([byte[]](1)))
    [Windows.Forms.Clipboard]::SetDataObject($data, $true)
    try {
        # Only the key name and copy identifier go on the command line.
        $arguments = @('-NoProfile','-NonInteractive','-STA','-File',('"{0}"' -f $PSCommandPath),
                       '-Name',$Name,'-CleanupId',$copyId)
        Start-Process -FilePath "$PSHOME\powershell.exe" -WindowStyle Hidden -ArgumentList $arguments
    } catch {
        if ([Windows.Forms.Clipboard]::ContainsData("GymPush-$copyId") -and
            [Windows.Forms.Clipboard]::GetText() -ceq $value) {
            [Windows.Forms.Clipboard]::Clear()
        }
        throw
    }
    Write-Output "Copied $Name. Paste within 120 seconds."
} finally {
    [Array]::Clear($bytes, 0, $bytes.Length)
}
