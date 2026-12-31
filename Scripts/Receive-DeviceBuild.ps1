#Requires -Version 7.4
using namespace System.Security.Cryptography
using namespace System.Security.Cryptography.X509Certificates
using namespace System.Security.Cryptography.Pkcs
using namespace System.IO.Compression
param(
    [Parameter(Mandatory)][string]$Artifact,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$ExpectedSHA256,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{7,40}$')][string]$Commit
)
$ErrorActionPreference = 'Stop'
$private = Join-Path $env:LOCALAPPDATA 'Sceneo\DeviceBuilds\recipient.dpapi'
$blob = [IO.File]::ReadAllBytes($private)
$keyData = [ProtectedData]::Unprotect($blob, $null, [DataProtectionScope]::CurrentUser)
try {
    $cert = [X509Certificate2]::new($keyData, [string]::Empty, [X509KeyStorageFlags]::EphemeralKeySet)
} finally { [Array]::Clear($keyData, 0, $keyData.Length) }
$zip = [ZipFile]::OpenRead((Resolve-Path -LiteralPath $Artifact).Path)
try {
    $entry = $zip.GetEntry('Sceneo.ipa.cms')
    if (!$entry -or $entry.Length -gt 250MB) { throw 'Unexpected artifact' }
    $buffer = [IO.MemoryStream]::new()
    $entry.Open().CopyTo($buffer)
    $cms = [EnvelopedCms]::new()
    $cms.Decode($buffer.ToArray())
    $cms.Decrypt([X509Certificate2Collection]::new($cert))
    $ipa = $cms.ContentInfo.Content
} finally {
    $cert.Dispose()
    $zip.Dispose()
}
$actual = [Convert]::ToHexString([SHA256]::HashData($ipa))
if ($actual -ne $ExpectedSHA256) { throw 'The IPA does not match the trusted build log.' }
$package = [ZipArchive]::new([IO.MemoryStream]::new($ipa), [ZipArchiveMode]::Read)
try {
    foreach ($name in 'Sceneo','Info.plist','Frameworks/AMSMB2.framework/AMSMB2') {
        if (!$package.GetEntry("Payload/Sceneo.app/$name")) { throw "Missing $name" }
    }
    foreach ($entry in $package.Entries) {
        if (!$entry.FullName.StartsWith('Payload/') -or $entry.FullName -match '\.\./|\\|\.mobileprovision$|\.p12$|\.p8$') {
            throw 'Unexpected file in unsigned package.'
        }
    }
} finally { $package.Dispose() }
$folder = Join-Path $PSScriptRoot '..\DeviceBuilds'
New-Item -ItemType Directory -Force -Path $folder | Out-Null
$output = Join-Path (Resolve-Path $folder).Path ("Sceneo-" + $Commit.Substring(0,7) + "-Unsigned.ipa")
if (Test-Path -LiteralPath $output) {
    if ((Get-FileHash -LiteralPath $output).Hash -ne $actual) { throw 'Different file already exists at destination.' }
} else {
    [IO.File]::WriteAllBytes($output, $ipa)
}
Write-Output "Verified iPhone package for local signing: $output"
