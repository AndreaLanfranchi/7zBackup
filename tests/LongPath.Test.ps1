# Test for folders whose path is 258 characters or longer.
# Without long path support Windows cannot list them and reports "path not found",
# so the scan logged DirectoryNotFoundException and left them out of the backup.
# powershell.exe supports long paths where the registry allows it, which hides the
# problem: the scan runs in a small host program that never has that support.
#
# Usage: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\LongPath.Test.ps1

$ErrorActionPreference = "SilentlyContinue"   # same as 7zBackup.ps1

$scriptFile = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\7zBackup.ps1"))

$Failures = 0
Function Assert ([bool]$condition, [string]$message) {
	If($condition) { Write-Host " PASS : $message" -ForegroundColor Green }
	Else { Write-Host " FAIL : $message" -ForegroundColor Red; $script:Failures++ }
}

$work = Join-Path $env:TEMP ("7zb-test-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory "$work\source", "$work\root", "$work\bin" -Force | Out-Null

# source\<long>\<long>\... until the path through the link in the root dir passes the limit
$longName = "a" * 60
$deep = $longName
While("$work\root\Alias\$deep".Length -lt 270) { $deep += "\$longName" }
cmd /c "mkdir `"\\?\$work\source\$deep\below`""
cmd /c "echo deep> `"\\?\$work\source\$deep\deep.txt`""
cmd /c "echo below> `"\\?\$work\source\$deep\below\below.txt`""
Set-Content -LiteralPath "$work\source\short.txt" -Value "short"
cmd /c "mklink /J `"$work\root\Alias`" `"$work\source`"" | Out-Null

# The host: a PowerShell runspace in a program with no long path support, built for .NET 4.6.2
# so that .NET itself accepts long paths and Windows is the one refusing them
Add-Type -OutputType ConsoleApplication -OutputAssembly "$work\bin\host.exe" -ReferencedAssemblies ([System.Management.Automation.PSObject].Assembly.Location) -TypeDefinition @"
using System.IO;
using System.Management.Automation;
[assembly: System.Runtime.Versioning.TargetFramework(".NETFramework,Version=v4.6.2")]
class Host {
	static void Main(string[] args) {
		using (PowerShell shell = PowerShell.Create()) {
			shell.AddScript(File.ReadAllText(args[0])).AddArgument(args[1]).AddArgument(args[2]).Invoke();
		}
	}
}
"@

# Runs in the host: scans the root dir the way the 7zBackup.ps1 script body does
Set-Content -LiteralPath "$work\scan.ps1" -Encoding UTF8 -Value @'
param($scriptFile, $work)
$ErrorActionPreference = "SilentlyContinue"
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptFile, [ref]$null, [ref]$null)
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $False)) {
	. ([scriptblock]::Create($fn.Extent.Text))
}
$BkType = "full"; $BkRootDir = "$work\root"
$BkSources = @{ Alias = "$work\source" }
$Counters  = @{ Exclusions = 0; Exceptions = 0; FoldersDone = 0; FilesProcessed = 0; FilesSelected = 0; BytesSelected = [int64]0; PlaceHolders = @(); Extensions = @{} }
$MyContext = [hashtable]::Synchronized(@{ Cancelling = $False; Logger = (New-Object System.Text.StringBuilder); SelectionStart = (Get-Date); SevenZBinVersionInfo = @{ Major = 24 } })
$SWriters  = @{}
foreach ($name in "Inclusions", "Exclusions", "Exceptions") { $SWriters[$name] = New-Object System.IO.StreamWriter("$work\$name.txt", $False, (New-Object System.Text.UTF8Encoding $False)) }
Set-Location -Path $BkRootDir
Invoke-SelectionScan
$SWriters.Values | ForEach-Object { $_.Close() }

# Archive what was selected, then run the post archive step twice: clearing the archive bit, then as a "move"
$Bk7ZipBin = "$env:ProgramFiles\7-Zip\7z.exe"
If(!(Test-Path -LiteralPath $Bk7ZipBin)) { Return }
& $Bk7ZipBin a "$work\test.7z" "-scsUTF-8" "@$work\Inclusions.txt" | Out-Null
$BkDestFile = "$work\test.7z"; $BkCatalogInclude = "$work\Inclusions.txt"; $BkDryRun = $False
$files = @(Get-Content -LiteralPath $BkCatalogInclude -Encoding UTF8)
Function Get-State { foreach ($file in $files) { $path = "\\?\$BkRootDir\$file"; If(![System.IO.File]::Exists($path)) { "gone" } ElseIf([System.IO.File]::GetAttributes($path) -band [System.IO.FileAttributes]::Archive) { "set" } Else { "clear" } } }
$results = @("before " + (@(Get-State) -join ","))
$BkClearBit = $True
Complete-Archiving
$results += "clearbit " + (@(Get-State) -join ",")
$BkClearBit = $False; $BkType = "move"
Complete-Archiving
$results += "move " + (@(Get-State) -join ",")
Set-Content -LiteralPath "$work\Results.txt" -Value $results
'@

& "$work\bin\host.exe" "$work\scan.ps1" $scriptFile $work
$included   = @(Get-Content -LiteralPath "$work\Inclusions.txt" -Encoding UTF8)
$exceptions = @(Get-Content -LiteralPath "$work\Exceptions.txt" -Encoding UTF8)

Assert ($included -contains "Alias\short.txt")                 "precondition, the scan ran in the host"
Assert ($exceptions.Count -eq 0)                               "no exception [$($exceptions.Count): $(@($exceptions | ForEach-Object { $_.Split("`t")[1] }) -join ', ')]"
Assert ($included -contains "Alias\$deep\deep.txt")            "file in a folder over the limit is selected"
Assert ($included -contains "Alias\$deep\below\below.txt")     "file one level further down is selected"

# 7-Zip must be able to read what the scan selects, and the post archive step must reach the same files
$sevenZip = Join-Path $env:ProgramFiles "7-Zip\7z.exe"
If(Test-Path -LiteralPath $sevenZip) {
	$listing = @(& $sevenZip l "$work\test.7z")
	Assert (@($listing | Where-Object { $_ -match '(deep|below|short)\.txt$' }).Count -eq 3) "7-Zip archives the 3 files"
	$results = @(Get-Content -LiteralPath "$work\Results.txt")
	Assert ($results -contains "before set,set,set")       "precondition, the archive bit is set [$($results[0])]"
	Assert ($results -contains "clearbit clear,clear,clear") "the archive bit is cleared on all files [$($results[1])]"
	Assert ($results -contains "move gone,gone,gone")        "a move deletes all files [$($results[2])]"
} Else {
	Write-Host " SKIP : $sevenZip not found"
}

cmd /c "rd `"$work\root\Alias`""
cmd /c "rmdir /s /q `"\\?\$work`""

Write-Host ""
If($Failures -gt 0) { Write-Host " $Failures assertion(s) failed" -ForegroundColor Red; exit 1 }
Write-Host " All assertions passed" -ForegroundColor Green
exit 0
