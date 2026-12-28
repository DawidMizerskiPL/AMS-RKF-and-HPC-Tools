#requires -Version 5.1

<#
.SYNOPSIS
    Prepares AMS .input files and uploads them to the Helios cluster.

.DESCRIPTION
    1. Prompts for the full PLGrid login, e.g. plglogin@helios.cyfronet.pl, and password.
    2. Allows selection of one or more .run files.
    3. Prompts for the destination directory on Helios.
    4. Creates .input files, uploads them, and copies shared files from $HOME/Codes.
    5. Allows uploading additional files without re-entering the password.

    The login and password are not saved to a file. The password remains
    in memory only while the program is running.

.REQUIREMENTS
    - Windows PowerShell 5.1
    - WinSCP with the WinSCPnet.dll library
    - tar.exe available on Windows
    - Access to the Helios service in PLGrid
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

# ============================================================
# 1. CONFIGURATION
# ============================================================

$DefaultPlgridLogin = ''
$ExpectedHeliosHost = 'helios.cyfronet.pl'

# The $ character will not be expanded by the local PowerShell.
# The $HOME variable will only be expanded by the shell on Helios.
$RemoteCodesDirectory = '$HOME/codes'

$WinScpDllCandidates = @(
    "$env:ProgramFiles\WinSCP\WinSCPnet.dll"
    "${env:ProgramFiles(x86)}\WinSCP\WinSCPnet.dll"
    (Join-Path $PSScriptRoot 'WinSCPnet.dll')
)

# ============================================================
# 2. HELPER FUNCTIONS
# ============================================================

function Show-ErrorMessage {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [string]$Title = 'Error'
    )

    [System.Windows.Forms.MessageBox]::Show(
        $Message,
        $Title,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
}

function Stop-WithError {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    Show-ErrorMessage -Message $Message
    exit 1
}

function Show-LoginDialog {
    param(
        [string]$DefaultLogin = ''
    )

    $Form = New-Object System.Windows.Forms.Form
    $Form.Text = 'Helios Login'
    $Form.StartPosition = 'CenterScreen'
    $Form.ClientSize = New-Object System.Drawing.Size(445, 205)
    $Form.FormBorderStyle = 'FixedDialog'
    $Form.MaximizeBox = $false
    $Form.MinimizeBox = $false

    $Info = New-Object System.Windows.Forms.Label
    $Info.Location = New-Object System.Drawing.Point(20, 15)
    $Info.Size = New-Object System.Drawing.Size(405, 45)
    $Info.Text = 'Enter your full PLGrid login, e.g. plglogin@helios.cyfronet.pl, and password. Your credentials will not be saved.'
    $Form.Controls.Add($Info)

    $LoginLabel = New-Object System.Windows.Forms.Label
    $LoginLabel.Location = New-Object System.Drawing.Point(20, 72)
    $LoginLabel.Size = New-Object System.Drawing.Size(90, 22)
    $LoginLabel.Text = 'Login:'
    $Form.Controls.Add($LoginLabel)

    $LoginBox = New-Object System.Windows.Forms.TextBox
    $LoginBox.Location = New-Object System.Drawing.Point(120, 69)
    $LoginBox.Size = New-Object System.Drawing.Size(305, 24)
    $LoginBox.Text = $DefaultLogin
    $Form.Controls.Add($LoginBox)

    $PasswordLabel = New-Object System.Windows.Forms.Label
    $PasswordLabel.Location = New-Object System.Drawing.Point(20, 112)
    $PasswordLabel.Size = New-Object System.Drawing.Size(90, 22)
    $PasswordLabel.Text = 'Password:'
    $Form.Controls.Add($PasswordLabel)

    $PasswordBox = New-Object System.Windows.Forms.TextBox
    $PasswordBox.Location = New-Object System.Drawing.Point(120, 109)
    $PasswordBox.Size = New-Object System.Drawing.Size(305, 24)
    $PasswordBox.UseSystemPasswordChar = $true
    $Form.Controls.Add($PasswordBox)

    $OkButton = New-Object System.Windows.Forms.Button
    $OkButton.Location = New-Object System.Drawing.Point(250, 155)
    $OkButton.Size = New-Object System.Drawing.Size(80, 30)
    $OkButton.Text = 'Log In'
    $OkButton.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $Form.AcceptButton = $OkButton
    $Form.Controls.Add($OkButton)

    $CancelButton = New-Object System.Windows.Forms.Button
    $CancelButton.Location = New-Object System.Drawing.Point(345, 155)
    $CancelButton.Size = New-Object System.Drawing.Size(80, 30)
    $CancelButton.Text = 'Cancel'
    $CancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $Form.CancelButton = $CancelButton
    $Form.Controls.Add($CancelButton)

    if ([string]::IsNullOrWhiteSpace($DefaultLogin)) {
        $LoginBox.Select()
    }
    else {
        $PasswordBox.Select()
    }

    $Result = $Form.ShowDialog()

    if ($Result -ne [System.Windows.Forms.DialogResult]::OK) {
        $Form.Dispose()
        return $null
    }

    $Login = $LoginBox.Text.Trim()
    $PlainPassword = $PasswordBox.Text
    $Form.Dispose()

    if ([string]::IsNullOrWhiteSpace($Login) -or
        [string]::IsNullOrWhiteSpace($PlainPassword)) {
        Stop-WithError 'Login and password cannot be empty.'
    }

    $SecurePassword = ConvertTo-SecureString $PlainPassword -AsPlainText -Force
    $PlainPassword = $null

    return New-Object System.Management.Automation.PSCredential(
        $Login,
        $SecurePassword
    )
}

function Get-RemoteDirectoryFromUser {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PlgridUserName
    )

    $RemoteDirectory = [Microsoft.VisualBasic.Interaction]::InputBox(
        "Enter the full destination directory path, e.g.:`n/net/scratch/people/$PlgridUserName/project",
        'Destination Directory on Helios',
        "/net/scratch/people/$PlgridUserName/"
    ).Trim()

    if ([string]::IsNullOrWhiteSpace($RemoteDirectory)) {
        return $null
    }

    if (-not $RemoteDirectory.StartsWith('/')) {
        Stop-WithError 'The path must be absolute and start with /.'
    }

    if ($RemoteDirectory -notmatch '^/[A-Za-z0-9._/-]+$') {
        Stop-WithError 'The path may contain only letters, digits, periods, underscores, hyphens, and slashes.'
    }

    $TrimmedDirectory = $RemoteDirectory.TrimEnd('/')

    if ([string]::IsNullOrWhiteSpace($TrimmedDirectory)) {
        return '/'
    }

    return $TrimmedDirectory
}

function Select-RunFiles {
    $FileDialog = New-Object System.Windows.Forms.OpenFileDialog
    $FileDialog.Title = 'Select AMS .run Files'
    $FileDialog.Filter = 'RUN Files (*.run)|*.run|All Files (*.*)|*.*'
    $FileDialog.Multiselect = $true
    $FileDialog.CheckFileExists = $true

    if ($FileDialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) {
        $FileDialog.Dispose()
        return $null
    }

    $SelectedFiles = @($FileDialog.FileNames)
    $FileDialog.Dispose()

    $DuplicateNames = @(
        $SelectedFiles |
            ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) } |
            Group-Object |
            Where-Object { $_.Count -gt 1 }
    )

    if ($DuplicateNames.Count -gt 0) {
        $Names = $DuplicateNames.Name -join ', '
        Stop-WithError "Files with duplicate names were selected: $Names. Each project must have a unique name."
    }

    return $SelectedFiles
}

function Convert-RunFileToInput {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RunFile,

        [Parameter(Mandatory = $true)]
        [string]$InputPath
    )

    $Content = [System.IO.File]::ReadAllText($RunFile)
    $Content = $Content -replace "`r`n", "`n"
    $Content = $Content -replace "`r", "`n"
    $Content = $Content.TrimStart([char]0xFEFF)

    # Removes the standard AMS file wrapper:
    # #!/bin/sh or #!/bin/bash
    # "$AMSBIN/ams" << eor
    $HeaderPattern = '(?s)\A\s*#!/bin/(?:ba)?sh\s*\n+\s*"\$AMSBIN/ams"\s*<<\s*eor\s*\n'
    $Content = [regex]::Replace($Content, $HeaderPattern, '', 1)

    # Removes the trailing eor marker.
    $FooterPattern = '(?m)^\s*eor\s*\z'
    $Content = [regex]::Replace($Content.TrimEnd(), $FooterPattern, '')
    $Content = $Content.Trim() + "`n"

    $Utf8WithoutBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($InputPath, $Content, $Utf8WithoutBom)
}

function Invoke-HeliosUploadBatch {
    param(
        [Parameter(Mandatory = $true)]
        $Session,

        [Parameter(Mandatory = $true)]
        [string]$PlgridUserName,

        [Parameter(Mandatory = $true)]
        [string]$RemoteCodesDirectory
    )

    $SelectedFiles = @(Select-RunFiles)

    if ($null -eq $SelectedFiles -or $SelectedFiles.Count -eq 0) {
        return $false
    }

    $RemoteDirectory = Get-RemoteDirectoryFromUser -PlgridUserName $PlgridUserName

    if ($null -eq $RemoteDirectory) {
        return $false
    }

    $TemporaryRoot = Join-Path (
        [System.IO.Path]::GetTempPath()
    ) ("helios_upload_" + [guid]::NewGuid().ToString('N'))

    $PackageDirectory = Join-Path $TemporaryRoot 'inputs'
    $ArchivePath = Join-Path $TemporaryRoot 'helios_inputs.tar.gz'
    $RemoteScriptLocalPath = Join-Path $TemporaryRoot 'prepare_on_helios.sh'
    $CreatedProjects = New-Object System.Collections.Generic.List[string]

    New-Item -ItemType Directory -Path $PackageDirectory -Force | Out-Null

    try {
        foreach ($RunFile in $SelectedFiles) {
            $ProjectName = [System.IO.Path]::GetFileNameWithoutExtension($RunFile)

            if ($ProjectName -notmatch '^[A-Za-z0-9._-]+$') {
                throw "Project name '$ProjectName' contains invalid characters."
            }

            $ProjectDirectory = Join-Path $PackageDirectory $ProjectName
            $InputPath = Join-Path $ProjectDirectory ($ProjectName + '.input')

            New-Item -ItemType Directory -Path $ProjectDirectory -Force | Out-Null
            Convert-RunFileToInput -RunFile $RunFile -InputPath $InputPath
            $CreatedProjects.Add($ProjectName)
        }

        Push-Location $PackageDirectory
        try {
            & tar.exe -czf $ArchivePath .

            if ($LASTEXITCODE -ne 0) {
                throw "Failed to create the archive. tar.exe exit code: $LASTEXITCODE"
            }
        }
        finally {
            Pop-Location
        }

        $RemoteScript = @'
set -euo pipefail

target_directory="$1"
archive_path="$2"
Codes_directory="$3"
script_path="$4"

cleanup() {
    rm -f "$archive_path" "$script_path"
}
trap cleanup EXIT

if [ ! -d "$Codes_directory" ]; then
    echo "Directory does not exist: $Codes_directory" >&2
    exit 20
fi

if [ ! -f "$Codes_directory/run.slurm" ]; then
    echo "File not found: $Codes_directory/run.slurm" >&2
    exit 21
fi

mkdir -p "$target_directory"
tar -xzf "$archive_path" -C "$target_directory"

# Copy shared files except run.slurm.
find "$Codes_directory" -mindepth 1 -maxdepth 1 ! -name 'run.slurm' \
    -exec cp -a --target-directory="$target_directory" -- {} +

# Each project directory receives a separate copy of run.slurm.
while IFS= read -r -d '' input_file; do
    project_directory=$(dirname "$input_file")
    cp "$Codes_directory/run.slurm" "$project_directory/run.slurm"
done < <(find "$target_directory" -mindepth 2 -maxdepth 2 -type f -name '*.input' -print0)

echo "Files prepared in directory: $target_directory"
find "$target_directory" -mindepth 1 -maxdepth 2 -type f -printf '%P\n' | sort
'@

        # Bash requires LF line endings. UTF-8 without BOM alone is not sufficient
        # if the PowerShell script was saved with CRLF line endings.
        $RemoteScript = $RemoteScript -replace "`r`n", "`n"
        $RemoteScript = $RemoteScript -replace "`r", "`n"

        $Utf8WithoutBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText(
            $RemoteScriptLocalPath,
            $RemoteScript,
            $Utf8WithoutBom
        )

        $RemoteArchiveName = '.helios_upload_' + [guid]::NewGuid().ToString('N') + '.tar.gz'
        $RemoteScriptName = '.helios_prepare_' + [guid]::NewGuid().ToString('N') + '.sh'
        $RemoteArchivePath = "$RemoteDirectory/$RemoteArchiveName"
        $RemoteScriptPath = "$RemoteDirectory/$RemoteScriptName"

        $CreateResult = $Session.ExecuteCommand("mkdir -p '$RemoteDirectory'")
        $CreateResult.Check()

        $TransferOptions = New-Object WinSCP.TransferOptions
        $TransferOptions.TransferMode = [WinSCP.TransferMode]::Binary

        $ArchiveUpload = $Session.PutFiles(
            $ArchivePath,
            $RemoteArchivePath,
            $false,
            $TransferOptions
        )
        $ArchiveUpload.Check()

        $ScriptUpload = $Session.PutFiles(
            $RemoteScriptLocalPath,
            $RemoteScriptPath,
            $false,
            $TransferOptions
        )
        $ScriptUpload.Check()

        # Remote paths are restricted to a safe set of characters.
        # Double quotes allow the remote shell to expand $HOME/Codes.
        $Command = "bash '$RemoteScriptPath' '$RemoteDirectory' '$RemoteArchivePath' `"$RemoteCodesDirectory`" '$RemoteScriptPath'"
        $CommandResult = $Session.ExecuteCommand($Command)
        $CommandResult.Check()

        $ProjectList = (
            $CreatedProjects |
                ForEach-Object { [char]0x2022 + ' ' + $_ }
        ) -join "`n"

        [System.Windows.Forms.MessageBox]::Show(
            "Upload completed successfully.`n`nDirectory:`n$RemoteDirectory`n`nProjects:`n$ProjectList",
            'Helios - Upload Complete',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null

        return $true
    }
    finally {
        if (Test-Path -LiteralPath $TemporaryRoot) {
            Remove-Item -LiteralPath $TemporaryRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ============================================================
# 3. CHECK REQUIRED SOFTWARE
# ============================================================

$WinScpDll = $WinScpDllCandidates |
    Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } |
    Select-Object -First 1

if (-not $WinScpDll) {
    Stop-WithError @"
WinSCPnet.dll library not found.

Install WinSCP in the default location or copy WinSCPnet.dll to the directory containing this script.
"@
}

if (-not (Get-Command tar.exe -ErrorAction SilentlyContinue)) {
    Stop-WithError 'tar.exe was not found. It is normally available in newer versions of Windows 10 and 11.'
}

try {
    Add-Type -Path $WinScpDll
}
catch {
    Stop-WithError "Failed to load WinSCPnet.dll.`n`n$($_.Exception.Message)"
}

# ============================================================
# 4. LOGIN
# ============================================================

$Credential = Show-LoginDialog -DefaultLogin $DefaultPlgridLogin

if ($null -eq $Credential) {
    exit 0
}

$FullLogin = $Credential.UserName.Trim()

if ($FullLogin -notmatch '^([A-Za-z0-9._-]+)@([A-Za-z0-9.-]+)$') {
    Stop-WithError 'Enter your full login in the format login@helios.cyfronet.pl, e.g. plgdm309462@helios.cyfronet.pl.'
}

$PlgridUserName = $Matches[1]
$HeliosHost = $Matches[2].ToLowerInvariant()

if ($HeliosHost -ne $ExpectedHeliosHost) {
    Stop-WithError "Invalid server address. Enter your login in the format login@$ExpectedHeliosHost."
}

# ============================================================
# 5. CONNECTION AND UPLOAD LOOP
# ============================================================

$Session = $null

try {
    $SessionOptions = New-Object WinSCP.SessionOptions
    $SessionOptions.Protocol = [WinSCP.Protocol]::Sftp
    $SessionOptions.HostName = $HeliosHost
    $SessionOptions.UserName = $PlgridUserName
    $SessionOptions.SecurePassword = $Credential.Password

    # The first valid host key may be remembered by WinSCP.
    # Any subsequent change to the host key will terminate the connection.
    $SessionOptions.SshHostKeyPolicy = [WinSCP.SshHostKeyPolicy]::AcceptNew

    $Session = New-Object WinSCP.Session
    $Session.Open($SessionOptions)

    while ($true) {
        try {
            $DidUpload = Invoke-HeliosUploadBatch `
                -Session $Session `
                -PlgridUserName $PlgridUserName `
                -RemoteCodesDirectory $RemoteCodesDirectory

            if (-not $DidUpload) {
                break
            }

            $Again = [System.Windows.Forms.MessageBox]::Show(
                'Do you want to upload more files without logging in again?',
                'Upload More Files?',
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Question
            )

            if ($Again -ne [System.Windows.Forms.DialogResult]::Yes) {
                break
            }
        }
        catch {
            Show-ErrorMessage -Message $_.Exception.Message -Title 'Upload Error'

            $AgainAfterError = [System.Windows.Forms.MessageBox]::Show(
                'Do you want to try uploading other files without logging in again?',
                'Continue?',
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Question
            )

            if ($AgainAfterError -ne [System.Windows.Forms.DialogResult]::Yes) {
                break
            }
        }
    }
}
catch {
    Show-ErrorMessage -Message $_.Exception.Message
    exit 1
}
finally {
    if ($null -ne $Session) {
        $Session.Dispose()
    }

    $Credential = $null
}