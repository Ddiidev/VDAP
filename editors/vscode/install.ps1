param(
    [string]$ProfileName,
    [switch]$PackageOnly,
    [string]$ProgramPath
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root = (Resolve-Path "$PSScriptRoot/../..").Path
$manifest = Get-Content -LiteralPath "$PSScriptRoot/package.json" -Raw | ConvertFrom-Json
$manifest.contributes.debuggers[0].program = if ($ProgramPath) { $ProgramPath } else { (Resolve-Path "$root/bin/vdap.exe").Path }
$id = "$($manifest.publisher).$($manifest.name)"
$version = $manifest.version
$null = New-Item -ItemType Directory -Force -Path "$root/.build"
$package = "$root/.build/$id-$version.vsix"

function Write-VdapEntry($Archive, $Name, $Text) {
    $stream = $Archive.CreateEntry($Name).Open()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
}

# Keep the executable shared with Winc and Zed. Only the registration is packaged.
$file = [IO.File]::Create($package)
try {
    $zip = [IO.Compression.ZipArchive]::new($file, [IO.Compression.ZipArchiveMode]::Create)
    try {
        Write-VdapEntry $zip 'extension/package.json' ($manifest | ConvertTo-Json -Depth 20)
        Write-VdapEntry $zip '[Content_Types].xml' @'
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="json" ContentType="application/json"/>
  <Default Extension="vsixmanifest" ContentType="text/xml"/>
</Types>
'@
        Write-VdapEntry $zip 'extension.vsixmanifest' @"
<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">
  <Metadata>
    <Identity Language="en-US" Id="$($manifest.name)" Publisher="$($manifest.publisher)" Version="$version"/>
    <DisplayName>$($manifest.displayName)</DisplayName>
    <Description>Local VDAP debugger registration for Windows</Description>
    <Categories>Debuggers</Categories>
    <Properties><Property Id="Microsoft.VisualStudio.Code.Engine" Value="$($manifest.engines.vscode)"/></Properties>
  </Metadata>
  <Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>
  <Dependencies/>
  <Assets><Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/></Assets>
</PackageManifest>
"@
    } finally { $zip.Dispose() }
} finally { $file.Dispose() }
if ($PackageOnly) { Write-Output $package; return }

$selection = @()
if ($ProfileName) { $selection = @('--profile', $ProfileName) }
& code @selection --install-extension $package --force
if ($LASTEXITCODE -ne 0) { throw 'VS Code installation failed' }
$installed = & code @selection --list-extensions --show-versions
if ($LASTEXITCODE -ne 0 -or "$id@$version" -notin $installed) {
    throw "VS Code did not register $id@$version in the selected profile"
}
Write-Output "Installed $id@$version. Run Developer: Reload Window in VS Code."
