# WinSW (binary not in the repository)

VerrouDNS uses **WinSW v2.12.0** (MIT license, https://github.com/winsw/winsw) to run the engine and the guardian as Windows services.

The binary is **not** in git. On each Windows machine, put here:

- `WinSW-x64.exe` of version **v2.12.0**, downloaded from the official WinSW releases page;
- size: 18,243,033 bytes;
- SHA-256: `05B82D46AD331CC16BDC00DE5C6332C1EF818DF8CEEFCD49C726553209B3A0DA`.

Check:
```powershell
Get-FileHash -Algorithm SHA256 third_party\winsw\WinSW-x64.exe
```
The build and the installer refuse a file whose hash differs.
