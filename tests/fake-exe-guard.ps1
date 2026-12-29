# Dot-sourced by the suites that compile a stand-in rogue-hook.exe on Windows. Antivirus reports an
# unsigned program that was just built and runs from a temp folder as malware, so a developer PC never
# builds one by accident.
if (($PSVersionTable.PSVersion.Major -lt 6 -or $IsWindows) -and -not $env:CI -and $env:ROGUE_TEST_FAKE_EXE -ne '1') {
    throw 'This suite builds and runs a fake rogue-hook.exe, which antivirus reports as malware. Run it in CI, or in a Windows VM with ROGUE_TEST_FAKE_EXE=1.'
}
