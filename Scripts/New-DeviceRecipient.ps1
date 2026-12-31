#Requires -Version 7.4
# This is an artifact encryption key, never an Apple signing identity.
using namespace System.Security.Cryptography
using namespace System.Security.Cryptography.X509Certificates
$ErrorActionPreference = 'Stop'
$homeDir = Join-Path $env:LOCALAPPDATA 'Sceneo\DeviceBuilds'
$private = Join-Path $homeDir 'recipient.dpapi'
$public = Join-Path $PSScriptRoot 'device-recipient.crt'
if ((Test-Path $private) -or (Test-Path $public)) {
    throw 'A recipient already exists. Do not overwrite its private key.'
}
New-Item -ItemType Directory -Force -Path $homeDir | Out-Null
$rsa = [RSA]::Create(3072)
try {
    $request = [CertificateRequest]::new('CN=Sceneo device package', $rsa, [HashAlgorithmName]::SHA256, [RSASignaturePadding]::Pkcs1)
    $request.CertificateExtensions.Add([X509KeyUsageExtension]::new([X509KeyUsageFlags]::KeyEncipherment, $true))
    $cert = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-10), [DateTimeOffset]::UtcNow.AddYears(1))
    $keyData = $cert.Export([X509ContentType]::Pfx)
    try {
        $protected = [ProtectedData]::Protect($keyData, $null, [DataProtectionScope]::CurrentUser)
        [IO.File]::WriteAllBytes($private, $protected)
        [IO.File]::WriteAllText($public, $cert.ExportCertificatePem() + [Environment]::NewLine)
    } finally { [Array]::Clear($keyData, 0, $keyData.Length) }
    Write-Output "Created a public encryption certificate for Sceneo. Its key is protected by Windows DPAPI."
} finally { $rsa.Dispose() }
