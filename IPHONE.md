# Test Sceneo on an iPhone from Windows

The iPhone workflow builds the Release target for iphoneos on macos-15. It does not collect Apple credentials. The IPA requires personal signing before installation. It is separate from the simulator workflow.

## Receive the package

The development branch contains the public half of a package encryption identity. Only the Windows account that created the matching key can open its packages. Keep the Windows profile intact. If you need to change the recipient, deliberately rotate the identity and build again. Never commit the private key.

1. Select the successful Sceneo iPhone package run matching the desired commit. Download its encrypted ZIP within three days. Check that the source and workflow are trusted before proceeding.
2. Copy the IPA SHA-256 from the build summary. Use PowerShell 7.4 or later from this checkout. Replace the three values below. The receiver checks the digest and package layout and writes to DeviceBuilds.

```powershell
.\Scripts\Receive-DeviceBuild.ps1 -Artifact "C:\path\artifact.zip" -Commit "commit-sha" -ExpectedSHA256 "ipa-sha256-from-the-run"
```

## Sign and install

Use the [official Sideloadly instructions](https://sideloadly.io/) to check Windows dependencies and obtain the client from its publisher. Only enter account details into software you have verified and trust.

1. Connect the unlocked iPhone by USB. Approve the trust prompt. The app requires iOS 17 or later.
2. Open Sideloadly, select the phone, and drop the unsigned Sceneo IPA onto the app. Use Apple ID Sideload mode with automatic bundle identifier management. Keep the same account and identifier for updates.
3. Start signing and installation. Complete authentication locally. Never send account credentials, verification codes, profiles or private keys to this repository.
4. If prompted by iOS, trust your development profile under Settings → General → VPN & Device Management. Follow [Apple's Developer Mode instructions](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device) if required.
5. Open Sceneo. Import a disposable MP4 from Files or follow [the network test guide](TESTING.md). The simulator's loopback demo address does not point to your PC from an iPhone.

A [free Apple Account](https://developer.apple.com/help/account/basics/about-your-developer-account/) has a seven-day provisioning period and app limits. Refresh before expiration. Keep originals outside the app, especially before uninstalling or changing the bundle ID.
