# Install transaction / recovery / watcher identity tests (offline: temp directories only).
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'tools\security-common.ps1')

$script:pass = 0
$script:fail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Output ("PASS: " + $name) }
    else { $script:fail++; Write-Output ("FAIL: " + $name) }
}

$tmp = New-SecureTempDir -Prefix 'w11cat_insttest'
$watcherProc = $null

function New-InstallDir([string]$name) {
    $d = Join-Path $tmp $name
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    return $d
}
function New-OldInstall([string]$d) {
    $files = @('w11cat.dll', 'w11cat-watch.exe', 'watch.ps1', 'uninstall.ps1', 'security-common.ps1', 'SHA256SUMS.txt', 'release.json')
    foreach ($n in $files) { [IO.File]::WriteAllText((Join-Path $d $n), ('old-' + $n), (New-Object Text.UTF8Encoding($false))) }
    $marker = [ordered]@{ product = 'w11cat'; version = '0.9'; installDir = $d; artifacts = [ordered]@{ 'w11cat.dll' = @{ sha256 = (Get-FileSha256Hex -Path (Join-Path $d 'w11cat.dll')) }; 'w11cat-watch.exe' = @{ sha256 = (Get-FileSha256Hex -Path (Join-Path $d 'w11cat-watch.exe')) } } }
    [IO.File]::WriteAllText((Join-Path $d 'install.json'), ($marker | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    return @($files + 'install.json')
}
function New-NewSources([string]$s) {
    New-Item -ItemType Directory -Force -Path $s | Out-Null
    $map = [ordered]@{}
    $hashes = @{}
    foreach ($n in @('w11cat.dll', 'w11cat-watch.exe', 'watch.ps1', 'uninstall.ps1', 'security-common.ps1', 'SHA256SUMS.txt', 'release.json', 'install.json')) {
        $p = Join-Path $s $n
        [IO.File]::WriteAllText($p, ('new-' + $n), (New-Object Text.UTF8Encoding($false)))
        $map[$n] = $p
        if ($n -eq 'w11cat.dll' -or $n -eq 'w11cat-watch.exe') { $hashes[$n] = Get-FileSha256Hex -Path $p }
    }
    return @{ Files = $map; Hashes = $hashes }
}
function Get-DirSnapshot([string]$d, [string[]]$names) {
    $h = @{}
    foreach ($n in $names) { $p = Join-Path $d $n; if (Test-Path -LiteralPath $p -PathType Leaf) { $h[$n] = Get-FileSha256Hex -Path $p } }
    return $h
}

try {
    $allNames = @('w11cat.dll', 'w11cat-watch.exe', 'watch.ps1', 'uninstall.ps1', 'security-common.ps1', 'SHA256SUMS.txt', 'release.json', 'install.json')

    # ---- 1. successful transactional deploy ----
    $d1 = New-InstallDir 'd1'
    [void](New-OldInstall $d1)
    $s1 = New-NewSources (Join-Path $tmp 'src_new')
    $dep = Invoke-W11CatFileDeploy -InstallDir $d1 -Files $s1.Files -Hashes $s1.Hashes -Version '1.0.0' -SourceCommit 'abc'
    Check ($dep.Ok) 'deploy: succeeds'
    Check ((Get-FileSha256Hex -Path (Join-Path $d1 'w11cat.dll')) -eq $s1.Hashes['w11cat.dll']) 'deploy: new dll installed with expected hash'
    Check ((Get-Content -Raw (Join-Path $d1 'watch.ps1')) -eq 'new-watch.ps1') 'deploy: script replaced'
    Check (-not (Test-Path -LiteralPath (Join-Path $d1 '.txn'))) 'deploy: committed transaction dir cleaned'
    Check ((Invoke-W11CatTransactionRecovery -InstallDir $d1).Ok) 'deploy: no recovery needed after clean deploy'

    # ---- 2. failed verification rolls back every file ----
    $d2 = New-InstallDir 'd2'
    [void](New-OldInstall $d2)
    $before = Get-DirSnapshot $d2 $allNames
    $s2 = New-NewSources (Join-Path $tmp 'src_new2')
    $dep2 = Invoke-W11CatFileDeploy -InstallDir $d2 -Files $s2.Files -Hashes $s2.Hashes -PostVerify { throw 'simulated verification failure' }
    $after = Get-DirSnapshot $d2 $allNames
    Check (-not $dep2.Ok) 'rollback: deploy reports failure'
    Check ($dep2.Rollback -and $dep2.Rollback.Ok) 'rollback: rollback succeeded'
    $same = $true
    foreach ($n in $allNames) { if ($before[$n] -ne $after[$n]) { $same = $false } }
    Check $same 'rollback: every file restored to previous content'
    Check (-not (Test-Path -LiteralPath (Join-Path $d2 '.txn'))) 'rollback: transaction dir cleaned after successful rollback'

    # ---- 3. crash during BackingUp (one file moved, one not yet) ----
    $d3 = New-InstallDir 'd3'
    [void](New-OldInstall $d3)
    $oldDllSha = Get-FileSha256Hex -Path (Join-Path $d3 'w11cat.dll')
    $oldWatchSha = Get-FileSha256Hex -Path (Join-Path $d3 'w11cat-watch.exe')
    $tx3 = New-W11CatTransaction -InstallDir $d3 -Version '1' -SourceCommit 'c'
    $newDll = Join-Path $tmp 'crash_new_dll.bin'; [IO.File]::WriteAllText($newDll, 'new-dll-bytes')
    $newDllSha = Get-FileSha256Hex -Path $newDll
    $tx3.State.files = @(
        [pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = $oldDllSha; newSha = $newDllSha },
        [pscustomobject]@{ name = 'w11cat-watch.exe'; existed = $true; preSha = $oldWatchSha; newSha = $oldWatchSha }
    )
    Set-W11CatTxPhase -TxDir $tx3.Dir -State $tx3.State -Phase 'BackingUp'
    Move-Item -LiteralPath (Join-Path $d3 'w11cat.dll') -Destination (Join-Path (Join-Path $tx3.Dir 'old') 'w11cat.dll') -Force
    $rec3 = Invoke-W11CatTransactionRecovery -InstallDir $d3
    Check ($rec3.Ok) 'recovery BackingUp: reports ok'
    Check ((Get-FileSha256Hex -Path (Join-Path $d3 'w11cat.dll')) -eq $oldDllSha) 'recovery BackingUp: moved file restored from backup'
    Check ((Get-FileSha256Hex -Path (Join-Path $d3 'w11cat-watch.exe')) -eq $oldWatchSha) 'recovery BackingUp: untouched file kept'
    Check (-not (Test-Path -LiteralPath $tx3.Dir)) 'recovery BackingUp: transaction dir cleaned'
    Check ((@($rec3.Actions) -join ' ') -match 'rolled back') 'recovery BackingUp: action recorded'

    # ---- 4. crash during Deploying (old backed up, new partially deployed) ----
    $d4 = New-InstallDir 'd4'
    [void](New-OldInstall $d4)
    $oldDllSha4 = Get-FileSha256Hex -Path (Join-Path $d4 'w11cat.dll')
    $tx4 = New-W11CatTransaction -InstallDir $d4 -Version '1' -SourceCommit 'c'
    $newSrc = Join-Path $tmp 'new4.dll'; [IO.File]::WriteAllText($newSrc, 'new-dll-4')
    $newSha4 = Get-FileSha256Hex -Path $newSrc
    $tx4.State.files = @(
        [pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = $oldDllSha4; newSha = $newSha4 },
        [pscustomobject]@{ name = 'new-only.txt'; existed = $false; preSha = ''; newSha = $newSha4 }
    )
    Set-W11CatTxPhase -TxDir $tx4.Dir -State $tx4.State -Phase 'Deploying'
    Move-Item -LiteralPath (Join-Path $d4 'w11cat.dll') -Destination (Join-Path (Join-Path $tx4.Dir 'old') 'w11cat.dll') -Force
    Copy-Item -LiteralPath $newSrc -Destination (Join-Path $d4 'new-only.txt') -Force
    $rec4 = Invoke-W11CatTransactionRecovery -InstallDir $d4
    Check ($rec4.Ok) 'recovery Deploying: reports ok'
    Check ((Get-FileSha256Hex -Path (Join-Path $d4 'w11cat.dll')) -eq $oldDllSha4) 'recovery Deploying: old dll restored'
    Check (-not (Test-Path -LiteralPath (Join-Path $d4 'new-only.txt'))) 'recovery Deploying: new-only file removed'

    # ---- 5. crash after Committed (backup dir still present) ----
    $d5 = New-InstallDir 'd5'
    [void](New-OldInstall $d5)
    $tx5 = New-W11CatTransaction -InstallDir $d5 -Version '1' -SourceCommit 'c'
    $newContent = 'committed-new-content'
    [IO.File]::WriteAllText((Join-Path $d5 'w11cat.dll'), $newContent)
    $newSha5 = Get-FileSha256Hex -Path (Join-Path $d5 'w11cat.dll')
    $tx5.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = $newSha5 })
    [IO.File]::WriteAllText((Join-Path (Join-Path $tx5.Dir 'old') 'w11cat.dll'), 'old-backup')
    Set-W11CatTxPhase -TxDir $tx5.Dir -State $tx5.State -Phase 'Committed'
    $rec5 = Invoke-W11CatTransactionRecovery -InstallDir $d5
    Check ($rec5.Ok) 'recovery Committed: verified deployed files -> reports ok'
    Check (-not (Test-Path -LiteralPath $tx5.Dir)) 'recovery Committed: stale backup dir removed after verification'
    Check ((Get-Content -Raw (Join-Path $d5 'w11cat.dll')) -eq $newContent) 'recovery Committed: deployed file untouched'

    # 5b. Committed but deployed file was tampered (current install no longer self-consistent) -> backup kept, error reported
    $d5b = New-InstallDir 'd5b'
    [void](New-OldInstall $d5b)
    [IO.File]::WriteAllText((Join-Path $d5b 'w11cat.dll'), 'tampered-content')
    $tx5b = New-W11CatTransaction -InstallDir $d5b -Version '1' -SourceCommit 'c'
    $tx5b.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('a' * 64) })
    [IO.File]::WriteAllText((Join-Path (Join-Path $tx5b.Dir 'old') 'w11cat.dll'), 'precious-old')
    Set-W11CatTxPhase -TxDir $tx5b.Dir -State $tx5b.State -Phase 'Committed'
    $rec5b = Invoke-W11CatTransactionRecovery -InstallDir $d5b
    Check (-not $rec5b.Ok) 'recovery Committed mismatch: reports failure'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $tx5b.Dir 'old') 'w11cat.dll')) 'recovery Committed mismatch: backup preserved'
    Check ((@($rec5b.Errors) -join ' ') -match 'deployed hash mismatch') 'recovery Committed mismatch: reason recorded'

    # 5c. Committed but deployed file missing -> backup kept, error reported
    $d5c = New-InstallDir 'd5c'
    [void](New-OldInstall $d5c)
    $tx5c = New-W11CatTransaction -InstallDir $d5c -Version '1' -SourceCommit 'c'
    $tx5c.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('b' * 64) })
    [IO.File]::WriteAllText((Join-Path (Join-Path $tx5c.Dir 'old') 'w11cat.dll'), 'precious-old')
    Set-W11CatTxPhase -TxDir $tx5c.Dir -State $tx5c.State -Phase 'Committed'
    Remove-Item -LiteralPath (Join-Path $d5c 'w11cat.dll') -Force
    $rec5c = Invoke-W11CatTransactionRecovery -InstallDir $d5c
    Check (-not $rec5c.Ok) 'recovery Committed missing: reports failure'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $tx5c.Dir 'old') 'w11cat.dll')) 'recovery Committed missing: backup preserved'
    Check ((@($rec5c.Errors) -join ' ') -match 'deployed file missing') 'recovery Committed missing: reason recorded'

    # 5d. Committed with no recorded files -> unconfirmable, kept
    $d5d = New-InstallDir 'd5d'
    [void](New-OldInstall $d5d)
    $tx5d = New-W11CatTransaction -InstallDir $d5d -Version '1' -SourceCommit 'c'
    [IO.File]::WriteAllText((Join-Path (Join-Path $tx5d.Dir 'old') 'w11cat.dll'), 'precious-old')
    Set-W11CatTxPhase -TxDir $tx5d.Dir -State $tx5d.State -Phase 'Committed'
    $rec5d = Invoke-W11CatTransactionRecovery -InstallDir $d5d
    Check (-not $rec5d.Ok) 'recovery Committed no-records: reports failure'
    Check (Test-Path -LiteralPath $tx5d.Dir) 'recovery Committed no-records: backup kept'
    Check ((@($rec5d.Errors) -join ' ') -match 'no file records') 'recovery Committed no-records: reason recorded'

    # 5e. Committed mismatch but the CURRENT install is proven self-consistent (marker + dll/exe hashes):
    #     older txn was superseded by a newer verified install -> backup kept (never deleted), non-fatal
    $d5e = New-InstallDir 'd5e'
    [void](New-OldInstall $d5e)
    $tx5e = New-W11CatTransaction -InstallDir $d5e -Version '1' -SourceCommit 'c'
    $tx5e.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('d' * 64) })
    [IO.File]::WriteAllText((Join-Path (Join-Path $tx5e.Dir 'old') 'w11cat.dll'), 'older-backup')
    Set-W11CatTxPhase -TxDir $tx5e.Dir -State $tx5e.State -Phase 'Committed'
    $rec5e = Invoke-W11CatTransactionRecovery -InstallDir $d5e
    Check ($rec5e.Ok) 'recovery Committed superseded: non-fatal when current install is self-consistent'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $tx5e.Dir 'old') 'w11cat.dll')) 'recovery Committed superseded: backup kept (not deleted)'
    Check ((@($rec5e.Actions) -join ' ') -match 'superseded') 'recovery Committed superseded: note recorded'

    # 5f. Committed mismatch in a dir with no installed marker/binaries (e.g. after uninstall with locked backup):
    #     orphaned backup -> kept, non-fatal
    $d5f = New-InstallDir 'd5f'
    $tx5f = New-W11CatTransaction -InstallDir $d5f -Version '1' -SourceCommit 'c'
    $tx5f.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('f' * 64) })
    [IO.File]::WriteAllText((Join-Path (Join-Path $tx5f.Dir 'old') 'w11cat.dll'), 'orphan-backup')
    Set-W11CatTxPhase -TxDir $tx5f.Dir -State $tx5f.State -Phase 'Committed'
    $rec5f = Invoke-W11CatTransactionRecovery -InstallDir $d5f
    Check ($rec5f.Ok) 'recovery Committed orphaned: non-fatal without installed marker/binaries'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $tx5f.Dir 'old') 'w11cat.dll')) 'recovery Committed orphaned: backup kept'
    Check ((@($rec5f.Actions) -join ' ') -match 'orphaned') 'recovery Committed orphaned: note recorded'

    # ---- 6. unreadable state must stop and preserve backups ----
    $d6 = New-InstallDir 'd6'
    [void](New-OldInstall $d6)
    $badTx = Join-Path (Join-Path $d6 '.txn') 'bad'
    New-Item -ItemType Directory -Force -Path (Join-Path $badTx 'old') | Out-Null
    [IO.File]::WriteAllText((Join-Path $badTx 'state.json'), '{ not json')
    [IO.File]::WriteAllText((Join-Path (Join-Path $badTx 'old') 'w11cat.dll'), 'precious-backup')
    $rec6 = Invoke-W11CatTransactionRecovery -InstallDir $d6
    Check (-not $rec6.Ok) 'recovery corrupt state: reports failure'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $badTx 'old') 'w11cat.dll')) 'recovery corrupt state: backup preserved'
    Check ((@($rec6.Errors) -join ' ') -match 'unreadable') 'recovery corrupt state: reason recorded'

    # ---- 7. rollback impossible: backup missing and target missing -> keeps txn, reports file ----
    $d7 = New-InstallDir 'd7'
    [void](New-OldInstall $d7)
    $tx7 = New-W11CatTransaction -InstallDir $d7 -Version '1' -SourceCommit 'c'
    $tx7.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = $oldDllSha; newSha = $oldDllSha })
    Set-W11CatTxPhase -TxDir $tx7.Dir -State $tx7.State -Phase 'Deploying'
    Remove-Item -LiteralPath (Join-Path $d7 'w11cat.dll') -Force
    $rec7 = Invoke-W11CatTransactionRecovery -InstallDir $d7
    Check (-not $rec7.Ok) 'recovery rollback-failure: reports failure'
    Check ((@($rec7.Errors) -join ' ') -match 'backup missing') 'recovery rollback-failure: names missing backup'
    Check (Test-Path -LiteralPath $tx7.Dir) 'recovery rollback-failure: transaction dir kept for retry'

    # ---- 8. legacy residue: ownership must be proven (snapshot or trusted hashes) ----
    $d8 = New-InstallDir 'd8'
    [void](New-OldInstall $d8)
    $oldDllPath = Join-Path $d8 'w11cat.dll'
    $goodDllBytes = [IO.File]::ReadAllBytes($oldDllPath)
    function New-ResidueDir([string]$installDir, [string]$name) {
        $p = Join-Path $installDir $name
        New-Item -ItemType Directory -Force -Path $p | Out-Null
        return $p
    }
    # (a) self-consistent snapshot: own install.json + matching dll hash -> owned
    $bkSnap = New-ResidueDir $d8 '.backup-snap'
    [IO.File]::WriteAllBytes((Join-Path $bkSnap 'w11cat.dll'), $goodDllBytes)
    Copy-Item -LiteralPath (Join-Path $d8 'install.json') -Destination (Join-Path $bkSnap 'install.json') -Force
    # (b) binary hash matches current install trusted hashes -> owned
    $bkTrusted = New-ResidueDir $d8 '.backup-trusted'
    [IO.File]::WriteAllBytes((Join-Path $bkTrusted 'w11cat.dll'), $goodDllBytes)
    # (c) mixed with an unknown user file -> kept
    $bkMixed = New-ResidueDir $d8 '.backup-mixed'
    [IO.File]::WriteAllBytes((Join-Path $bkMixed 'w11cat.dll'), $goodDllBytes)
    [IO.File]::WriteAllText((Join-Path $bkMixed 'notes.txt'), 'user data')
    # (d) same file name but hash differs (not matching marker/snapshot) -> kept
    $bkBadHash = New-ResidueDir $d8 '.backup-badhash'
    [IO.File]::WriteAllText((Join-Path $bkBadHash 'w11cat.dll'), 'same-name-different-content')
    Copy-Item -LiteralPath (Join-Path $d8 'install.json') -Destination (Join-Path $bkBadHash 'install.json') -Force
    # (e) abnormal subdirectory -> kept
    $bkSub = New-ResidueDir $d8 '.backup-sub'
    New-Item -ItemType Directory -Force -Path (Join-Path $bkSub 'nested') | Out-Null
    [IO.File]::WriteAllBytes((Join-Path (Join-Path $bkSub 'nested') 'w11cat.dll'), $goodDllBytes)
    # (f) foreign dir -> kept
    $bkForeign = New-ResidueDir $d8 '.backup-foreign'
    [IO.File]::WriteAllText((Join-Path $bkForeign 'notes.txt'), 'user data')
    # (g) only script files (no verifiable marker or binary hash) -> unprovable, kept
    $bkScripts = New-ResidueDir $d8 '.backup-scripts'
    [IO.File]::WriteAllText((Join-Path $bkScripts 'watch.ps1'), 'old-script')
    [IO.File]::WriteAllText((Join-Path $bkScripts 'uninstall.ps1'), 'old-script')
    Check (Test-W11CatOwnedResidueDir -Dir $bkSnap -InstallDir $d8) 'residue: self-consistent snapshot recognised (marker + matching hash)'
    Check (Test-W11CatOwnedResidueDir -Dir $bkTrusted -InstallDir $d8) 'residue: binary hash matching trusted install hashes recognised'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $bkMixed -InstallDir $d8)) 'residue: unknown file mixed in rejected'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $bkBadHash -InstallDir $d8)) 'residue: same-name file with wrong hash rejected'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $bkSub -InstallDir $d8)) 'residue: abnormal subdirectory rejected'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $bkForeign -InstallDir $d8)) 'residue: foreign dir rejected'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $bkScripts -InstallDir $d8)) 'residue: scripts without provable hashes rejected'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $bkTrusted -InstallDir (New-InstallDir 'd8other'))) 'residue: dir outside given install dir rejected'
    $rr = Remove-W11CatLegacyResidue -InstallDir $d8
    Check (-not (Test-Path -LiteralPath $bkSnap)) 'residue: proven snapshot leftover removed after commit'
    Check (-not (Test-Path -LiteralPath $bkTrusted)) 'residue: hash-verified leftover removed after commit'
    Check (Test-Path -LiteralPath (Join-Path $bkMixed 'notes.txt')) 'residue: mixed dir left untouched'
    Check (Test-Path -LiteralPath (Join-Path $bkBadHash 'w11cat.dll')) 'residue: wrong-hash dir left untouched'
    Check (Test-Path -LiteralPath (Join-Path $bkSub 'nested')) 'residue: subdir dir left untouched'
    Check (Test-Path -LiteralPath (Join-Path $bkForeign 'notes.txt')) 'residue: foreign dir untouched'
    Check (@($rr.Removed).Count -eq 2 -and @($rr.Kept).Count -eq 5) 'residue: removal/keep counts reported correctly'

    # ---- 9. watcher identity + status file (real watcher binary, isolated temp install) ----
    $wSrc = Join-Path $root 'dist\w11cat-watch.exe'
    $dSrc = Join-Path $root 'dist\w11cat.dll'
    if ((Test-Path -LiteralPath $wSrc) -and (Test-Path -LiteralPath $dSrc)) {
        $w9 = New-InstallDir 'w9'
        $w9exe = Join-Path $w9 'w11cat-watch.exe'
        $w9dll = Join-Path $w9 'w11cat.dll'
        Copy-Item -LiteralPath $wSrc -Destination $w9exe -Force
        Copy-Item -LiteralPath $dSrc -Destination $w9dll -Force
        $watcherProc = Start-Process -FilePath $w9exe -ArgumentList @('--dll', $w9dll) -WindowStyle Hidden -PassThru
        $ready = Wait-W11CatWatcherReady -InstallDir $w9 -ProcessId ([int]$watcherProc.Id) -TimeoutSeconds 8
        Check ($ready.Ok) 'watcher: startup confirmed via watch.state (pid + paths + start time)'
        if ($ready.Ok) {
            Check ($ready.DllSha256 -eq (Get-FileSha256Hex -Path $w9dll)) 'watcher: reported dll sha equals installed dll'
            Check ($ready.Exe -eq '' -or ($ready.Exe -ieq $w9exe)) 'watcher: executable path matches install dir'
        }
        $st = Read-W11CatKeyValueFile -Path (Join-Path $w9 'watch.state')
        Check ($st -and $st['pid'] -eq [string]$watcherProc.Id) 'watcher: status file names the started pid'
        $info9 = Get-W11CatWatcherInfo -InstallDir $w9
        Check (@($info9.Confirmed | Where-Object { $_.Pid -eq [int]$watcherProc.Id }).Count -eq 1) 'watcher identity: own process confirmed'
        $w10 = New-InstallDir 'w10'
        $info10 = Get-W11CatWatcherInfo -InstallDir $w10
        Check (@($info10.Confirmed | Where-Object { $_.Pid -eq [int]$watcherProc.Id }).Count -eq 0) 'watcher identity: other install dir does not claim this process'
        Check (@($info10.Unknown | Where-Object { $_.Pid -eq [int]$watcherProc.Id }).Count -eq 1) 'watcher identity: foreign-process view is unknown, not confirmed'
        $stopWrong = Stop-W11CatWatchers -InstallDir $w10
        Check (@($stopWrong.Stopped).Count -eq 0) 'watcher identity: wrong install dir stops nothing'
        Check ([bool](Get-Process -Id $watcherProc.Id -ErrorAction SilentlyContinue)) 'watcher identity: process survives stop from wrong install dir'
        # duplicate watcher start in the same dir: mutex already exists -> exits 0, state pid unchanged
        $dup = Start-Process -FilePath $w9exe -ArgumentList @('--dll', $w9dll) -WindowStyle Hidden -PassThru
        $dupExited = $dup.WaitForExit(5000)
        Check ($dupExited -and ($dup.ExitCode -eq 0)) 'watcher mutex: second instance in same dir exits normally (code 0)'
        $stAfterDup = Read-W11CatKeyValueFile -Path (Join-Path $w9 'watch.state')
        Check ($stAfterDup -and ($stAfterDup['pid'] -eq [string]$watcherProc.Id)) 'watcher mutex: state pid unchanged by duplicate instance'
        # stop-failure simulation: stop action does nothing, short timeout -> Failed, process stays alive
        $stopFail = Stop-W11CatWatchers -InstallDir $w9 -TimeoutMs 300 -StopAction { param($id) }
        Check (@($stopFail.Failed | Where-Object { $_ -like ([string]$watcherProc.Id + ':*still alive*') }).Count -eq 1) 'watcher stop: still alive at timeout reported as Failed'
        Check ([bool](Get-Process -Id $watcherProc.Id -ErrorAction SilentlyContinue)) 'watcher stop: process still alive after failed stop'
        # PID reuse guard: same pid with a different creation time or exe path is NOT our process
        $cim9 = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $watcherProc.Id)
        $creation9 = $cim9.CreationDate.ToUniversalTime()
        Check ((Test-W11CatProcessInstance -ProcessId ([int]$watcherProc.Id) -CreationUtc $creation9 -ExpectedExe $w9exe) -eq 'same') 'watcher identity: same pid + creation time + path -> same'
        Check ((Test-W11CatProcessInstance -ProcessId ([int]$watcherProc.Id) -CreationUtc $creation9.AddSeconds(-30) -ExpectedExe $w9exe) -eq 'reused') 'watcher identity: same pid with different creation time -> reused (not stopped)'
        Check ((Test-W11CatProcessInstance -ProcessId ([int]$watcherProc.Id) -CreationUtc $creation9 -ExpectedExe (Join-Path $w10 'w11cat-watch.exe')) -eq 'reused') 'watcher identity: same pid with different exe path -> reused (not stopped)'
        $stop9 = Stop-W11CatWatchers -InstallDir $w9
        Check (@($stop9.Stopped | Where-Object { $_.Pid -eq [int]$watcherProc.Id }).Count -eq 1) 'watcher stop: confirmed process stopped'
        Check (-not (Get-Process -Id $watcherProc.Id -ErrorAction SilentlyContinue)) 'watcher stop: process gone after stop'
        $watcherProc = $null

        # ---- 10. state file write failure: previous state preserved, watcher keeps running ----
        $w11 = New-InstallDir 'w11'
        $w11exe = Join-Path $w11 'w11cat-watch.exe'
        $w11dll = Join-Path $w11 'w11cat.dll'
        Copy-Item -LiteralPath $wSrc -Destination $w11exe -Force
        Copy-Item -LiteralPath $dSrc -Destination $w11dll -Force
        $oldStateText = "version=1`npid=424242`n"
        [IO.File]::WriteAllText((Join-Path $w11 'watch.state'), $oldStateText, (New-Object Text.UTF8Encoding($false)))
        # A directory named watch.state.tmp blocks temp-file creation, forcing the state write to fail.
        New-Item -ItemType Directory -Force -Path (Join-Path $w11 'watch.state.tmp') | Out-Null
        $proc11 = Start-Process -FilePath $w11exe -ArgumentList @('--dll', $w11dll) -WindowStyle Hidden -PassThru
        try {
            Start-Sleep -Milliseconds 1500
            Check ([bool](Get-Process -Id $proc11.Id -ErrorAction SilentlyContinue)) 'state write failure: watcher keeps running'
            $stateAfter = [IO.File]::ReadAllText((Join-Path $w11 'watch.state'))
            Check ($stateAfter -eq $oldStateText) 'state write failure: previous state file preserved (not deleted first)'
            $logPath = Join-Path $env:LOCALAPPDATA 'w11cat\logs\watch.log'
            if (Test-Path -LiteralPath $logPath) {
                $tail = Get-Content -LiteralPath $logPath -Tail 40 -ErrorAction SilentlyContinue | Out-String
                Check ($tail -match 'state write FAILED') 'state write failure: failure is logged'
            } else {
                Check $false 'state write failure: watch.log present for failure log check'
            }
        } finally {
            if (-not $proc11.HasExited) { Stop-Process -Id $proc11.Id -Force -ErrorAction SilentlyContinue }
        }
    } else {
        Check $false 'watcher: dist binaries present'
    }

    # ---- 11. uninstall transaction guard ----
    $u1 = New-InstallDir 'u1'
    [void](New-OldInstall $u1)
    $txu1 = New-W11CatTransaction -InstallDir $u1 -Version '1' -SourceCommit 'c'
    $uNew = Join-Path $u1 'w11cat.dll'; [IO.File]::WriteAllText($uNew, 'deployed-v2')
    $uNewSha = Get-FileSha256Hex -Path $uNew
    $txu1.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = $uNewSha })
    [IO.File]::WriteAllText((Join-Path (Join-Path $txu1.Dir 'old') 'w11cat.dll'), 'old-dll')
    Set-W11CatTxPhase -TxDir $txu1.Dir -State $txu1.State -Phase 'Committed'
    $g1 = Invoke-W11CatUninstallTxnGuard -InstallDir $u1
    Check ($g1.Ok) 'uninstall guard: committed txn with matching deployed files accepted'
    Check (-not (Test-Path -LiteralPath $txu1.Dir)) 'uninstall guard: verified committed backup cleaned'
    Check (Test-Path -LiteralPath $uNew) 'uninstall guard: deployed file untouched by guard'

    $u2 = New-InstallDir 'u2'
    [void](New-OldInstall $u2)
    [IO.File]::WriteAllText((Join-Path $u2 'w11cat.dll'), 'tampered-content')
    $txu2 = New-W11CatTransaction -InstallDir $u2 -Version '1' -SourceCommit 'c'
    $txu2.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('a' * 64) })
    [IO.File]::WriteAllText((Join-Path (Join-Path $txu2.Dir 'old') 'w11cat.dll'), 'only-backup')
    Set-W11CatTxPhase -TxDir $txu2.Dir -State $txu2.State -Phase 'Committed'
    $g2 = Invoke-W11CatUninstallTxnGuard -InstallDir $u2
    Check (-not $g2.Ok) 'uninstall guard: committed txn with hash mismatch rejected'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $txu2.Dir 'old') 'w11cat.dll')) 'uninstall guard: backup preserved on mismatch'
    Check ((@($g2.Errors) -join ' ') -match 'hash mismatch') 'uninstall guard: mismatch reason recorded'

    $u3 = New-InstallDir 'u3'
    [void](New-OldInstall $u3)
    $oldSha3 = Get-FileSha256Hex -Path (Join-Path $u3 'w11cat.dll')
    $txu3 = New-W11CatTransaction -InstallDir $u3 -Version '1' -SourceCommit 'c'
    $newSrc3 = Join-Path $tmp 'u3new.dll'; [IO.File]::WriteAllText($newSrc3, 'new-v2')
    $txu3.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = $oldSha3; newSha = (Get-FileSha256Hex -Path $newSrc3) })
    Set-W11CatTxPhase -TxDir $txu3.Dir -State $txu3.State -Phase 'Deploying'
    Move-Item -LiteralPath (Join-Path $u3 'w11cat.dll') -Destination (Join-Path (Join-Path $txu3.Dir 'old') 'w11cat.dll') -Force
    Copy-Item -LiteralPath $newSrc3 -Destination (Join-Path $u3 'w11cat.dll') -Force
    $g3 = Invoke-W11CatUninstallTxnGuard -InstallDir $u3
    Check ($g3.Ok) 'uninstall guard: incomplete txn rolled back successfully'
    Check ((Get-FileSha256Hex -Path (Join-Path $u3 'w11cat.dll')) -eq $oldSha3) 'uninstall guard: old file restored before deletion would proceed'
    Check (-not (Test-Path -LiteralPath $txu3.Dir)) 'uninstall guard: rolled back txn dir cleaned'

    $u4 = New-InstallDir 'u4'
    [void](New-OldInstall $u4)
    $txu4 = New-W11CatTransaction -InstallDir $u4 -Version '1' -SourceCommit 'c'
    $txu4.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('b' * 64); newSha = ('c' * 64) })
    Set-W11CatTxPhase -TxDir $txu4.Dir -State $txu4.State -Phase 'Deploying'
    Remove-Item -LiteralPath (Join-Path $u4 'w11cat.dll') -Force
    $g4 = Invoke-W11CatUninstallTxnGuard -InstallDir $u4
    Check (-not $g4.Ok) 'uninstall guard: rollback failure rejected'
    Check (Test-Path -LiteralPath $txu4.Dir) 'uninstall guard: txn dir kept on rollback failure'
    Check ((@($g4.Errors) -join ' ') -match 'backup missing') 'uninstall guard: rollback failure reason recorded'

    $u5 = New-InstallDir 'u5'
    [void](New-OldInstall $u5)
    $bad5 = Join-Path (Join-Path $u5 '.txn') 'bad'; New-Item -ItemType Directory -Force -Path (Join-Path $bad5 'old') | Out-Null
    [IO.File]::WriteAllText((Join-Path $bad5 'state.json'), 'not json')
    [IO.File]::WriteAllText((Join-Path (Join-Path $bad5 'old') 'w11cat.dll'), 'keep-me')
    $g5 = Invoke-W11CatUninstallTxnGuard -InstallDir $u5
    Check (-not $g5.Ok) 'uninstall guard: corrupt state rejected'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $bad5 'old') 'w11cat.dll')) 'uninstall guard: corrupt txn backup preserved'

    $u6 = New-InstallDir 'u6'
    [void](New-OldInstall $u6)
    $txu6 = New-W11CatTransaction -InstallDir $u6 -Version '1' -SourceCommit 'c'
    $txu6.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('e' * 64) })
    [IO.File]::WriteAllText((Join-Path (Join-Path $txu6.Dir 'old') 'w11cat.dll'), 'older-backup')
    Set-W11CatTxPhase -TxDir $txu6.Dir -State $txu6.State -Phase 'Committed'
    $g6 = Invoke-W11CatUninstallTxnGuard -InstallDir $u6
    Check ($g6.Ok) 'uninstall guard: superseded committed txn non-fatal on self-consistent install'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $txu6.Dir 'old') 'w11cat.dll')) 'uninstall guard: superseded backup kept'
    Check ((@($g6.Warnings) -join ' ') -match 'superseded') 'uninstall guard: superseded backup reported as warning'

    $u7 = New-InstallDir 'u7'
    $txu7 = New-W11CatTransaction -InstallDir $u7 -Version '1' -SourceCommit 'c'
    $txu7.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('1' * 64) })
    [IO.File]::WriteAllText((Join-Path (Join-Path $txu7.Dir 'old') 'w11cat.dll'), 'orphan-backup')
    Set-W11CatTxPhase -TxDir $txu7.Dir -State $txu7.State -Phase 'Committed'
    $g7 = Invoke-W11CatUninstallTxnGuard -InstallDir $u7
    Check ($g7.Ok) 'uninstall guard: orphaned committed txn non-fatal without installed state'
    Check (Test-Path -LiteralPath (Join-Path (Join-Path $txu7.Dir 'old') 'w11cat.dll')) 'uninstall guard: orphaned backup kept'
    Check ((@($g7.Warnings) -join ' ') -match 'orphaned') 'uninstall guard: orphaned backup reported as warning'

    # ---- 12. transaction manifest integrity (missing/partial/duplicate/invalid + recovery/guard) ----
    function New-RawTxn([string]$installDir, [string]$name, [string]$stateJson, [hashtable]$oldFiles = @{}) {
        $tx = Join-Path (Join-Path $installDir '.txn') $name
        New-Item -ItemType Directory -Force -Path (Join-Path $tx 'old') | Out-Null
        [IO.File]::WriteAllText((Join-Path $tx 'state.json'), $stateJson, (New-Object Text.UTF8Encoding($false)))
        foreach ($k in @($oldFiles.Keys)) {
            [IO.File]::WriteAllText((Join-Path (Join-Path $tx 'old') $k), [string]$oldFiles[$k], (New-Object Text.UTF8Encoding($false)))
        }
        return $tx
    }
    function Test-BadTxnCase([string]$label, [string]$stateJson, [hashtable]$oldFiles, [string]$errorPattern) {
        $oldNames = @($oldFiles.Keys)
        foreach ($kind in @('recovery', 'guard')) {
            $d = New-InstallDir ($label + '-' + $kind)
            [void](New-OldInstall $d)
            $targetBefore = Get-FileSha256Hex -Path (Join-Path $d 'w11cat.dll')
            $tx = New-RawTxn -InstallDir $d -Name 'tx' -StateJson $stateJson -OldFiles $oldFiles
            $before = @{}
            foreach ($n in $oldNames) { $before[$n] = Get-FileSha256Hex -Path (Join-Path (Join-Path $tx 'old') $n) }
            if ($kind -eq 'recovery') { $r = Invoke-W11CatTransactionRecovery -InstallDir $d; $errText = @($r.Errors) -join ' ' }
            else { $r = Invoke-W11CatUninstallTxnGuard -InstallDir $d; $errText = @($r.Errors) -join ' ' }
            Check (-not $r.Ok) ($label + ' [' + $kind + ']: reports failure')
            Check (Test-Path -LiteralPath $tx) ($label + ' [' + $kind + ']: transaction dir preserved')
            $same = $true
            foreach ($n in $oldNames) {
                $p = Join-Path (Join-Path $tx 'old') $n
                if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $same = $false }
                elseif ((Get-FileSha256Hex -Path $p) -ne $before[$n]) { $same = $false }
            }
            Check $same ($label + ' [' + $kind + ']: backup bytes unchanged')
            Check ($errText -match $errorPattern) ($label + ' [' + $kind + ']: reason recorded')
            Check ((Get-FileSha256Hex -Path (Join-Path $d 'w11cat.dll')) -eq $targetBefore) ($label + ' [' + $kind + ']: installed target untouched')
        }
    }
    $shaOk = ('1' * 64)
    $recDll = '{"name":"w11cat.dll","existed":true,"preSha":"' + $shaOk + '","newSha":"' + $shaOk + '"}'
    Test-BadTxnCase 'm-nofiles' ('{"schema":1,"phase":"Failed"}') @{ 'w11cat.dll' = 'precious-backup-1' } 'files|manifest'
    Test-BadTxnCase 'm-emptybackup' ('{"schema":1,"phase":"Deploying","files":[]}') @{ 'w11cat.dll' = 'precious-backup-2' } 'unregistered backup|manifest'
    Test-BadTxnCase 'm-partial' ('{"schema":1,"phase":"Failed","files":[' + $recDll + ']}') @{ 'w11cat.dll' = 'precious-backup-3'; 'watch.ps1' = 'unregistered-backup' } 'unregistered backup'
    Test-BadTxnCase 'm-duplicate' ('{"schema":1,"phase":"Failed","files":[' + $recDll + ',' + $recDll + ']}') @{ 'w11cat.dll' = 'precious-backup-4' } 'duplicate'
    $recBadSha = '{"name":"w11cat.dll","existed":true,"preSha":"' + $shaOk + '","newSha":"zz"}'
    Test-BadTxnCase 'm-badsha' ('{"schema":1,"phase":"Deploying","files":[' + $recBadSha + ']}') @{ 'w11cat.dll' = 'precious-backup-5' } 'invalid newSha'
    Test-BadTxnCase 'm-badname' ('{"schema":1,"phase":"Deploying","files":[{"name":"../evil.txt","existed":true,"preSha":"' + $shaOk + '","newSha":"' + $shaOk + '"}]}') @{ 'w11cat.dll' = 'precious-backup-6' } 'invalid manifest name'
    Test-BadTxnCase 'm-missingfield' ('{"schema":1,"phase":"Failed","files":[{"name":"w11cat.dll","existed":true,"newSha":"' + $shaOk + '"}]}') @{ 'w11cat.dll' = 'precious-backup-7' } 'missing field preSha'
    foreach ($ph in @('BackingUp', 'Deploying', 'Verifying', 'RolledBack', 'Failed')) {
        $dph = New-InstallDir ('m-phase-' + $ph.ToLowerInvariant())
        [void](New-OldInstall $dph)
        $txph = New-RawTxn -InstallDir $dph -Name 'tx' -StateJson ('{"schema":1,"phase":"' + $ph + '"}') -OldFiles @{ 'w11cat.dll' = ('phase-backup-' + $ph) }
        $rph = Invoke-W11CatTransactionRecovery -InstallDir $dph
        Check ((-not $rph.Ok) -and (Test-Path -LiteralPath $txph) -and (Test-Path -LiteralPath (Join-Path (Join-Path $txph 'old') 'w11cat.dll'))) ('m-phase ' + $ph + ': missing manifest keeps backup and fails')
    }

    # early failure with empty manifest and proven-empty old/ is safe to discard (not blocked forever)
    foreach ($kind in @('recovery', 'guard')) {
        $de = New-InstallDir ('m-early-' + $kind)
        [void](New-OldInstall $de)
        $txe = New-W11CatTransaction -InstallDir $de -Version '1' -SourceCommit 'c'
        Set-W11CatTxPhase -TxDir $txe.Dir -State $txe.State -Phase 'Failed'
        if ($kind -eq 'recovery') { $re = Invoke-W11CatTransactionRecovery -InstallDir $de }
        else { $re = Invoke-W11CatUninstallTxnGuard -InstallDir $de }
        Check ($re.Ok) ('m-early [' + $kind + ']: empty manifest + empty old/ cleaned safely')
        Check (-not (Test-Path -LiteralPath $txe.Dir)) ('m-early [' + $kind + ']: early failed txn discarded')
    }

    # Committed with an unregistered backup file must NOT be recursively deleted
    foreach ($kind in @('recovery', 'guard')) {
        $dc = New-InstallDir ('m-comm-extra-' + $kind)
        [void](New-OldInstall $dc)
        $dllShaNow = Get-FileSha256Hex -Path (Join-Path $dc 'w11cat.dll')
        $txc = New-W11CatTransaction -InstallDir $dc -Version '1' -SourceCommit 'c'
        $txc.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = $dllShaNow })
        [IO.File]::WriteAllText((Join-Path (Join-Path $txc.Dir 'old') 'w11cat.dll'), 'registered-backup')
        [IO.File]::WriteAllText((Join-Path (Join-Path $txc.Dir 'old') 'watch.ps1'), 'unregistered-backup')
        Set-W11CatTxPhase -TxDir $txc.Dir -State $txc.State -Phase 'Committed'
        if ($kind -eq 'recovery') { $rc = Invoke-W11CatTransactionRecovery -InstallDir $dc; $cText = @($rc.Errors) -join ' ' }
        else { $rc = Invoke-W11CatUninstallTxnGuard -InstallDir $dc; $cText = @($rc.Errors) -join ' ' }
        Check (-not $rc.Ok) ('m-comm-extra [' + $kind + ']: unregistered backup blocks cleanup')
        Check (Test-Path -LiteralPath (Join-Path (Join-Path $txc.Dir 'old') 'watch.ps1')) ('m-comm-extra [' + $kind + ']: unregistered backup kept')
        Check ($cText -match 'unregistered backup') ('m-comm-extra [' + $kind + ']: reason recorded')
    }

    # ---- 13. process query failures must never be treated as "no watcher" / "exited" ----
    $cimA = New-InstallDir 'cimA'
    $qThrow = { param($f) throw 'cim boom' }
    $infoFail = Get-W11CatWatcherInfo -InstallDir $cimA -ProcessQuery $qThrow
    Check ((-not $infoFail.EnumerationOk) -and ($infoFail.Status -eq 'query-failed') -and ($infoFail.Error -match 'cim boom')) 'cim: enumeration failure is reported (not empty result)'
    Check ((Test-W11CatProcessInstance -ProcessId 4242 -ProcessQuery $qThrow) -eq 'unknown') 'cim: instance recheck failure returns unknown (not gone)'
    $script:stopCalls = 0
    $stopQFail = Stop-W11CatWatchers -InstallDir $cimA -ProcessQuery $qThrow -TimeoutMs 150 -StopAction { param($id) $script:stopCalls++ }
    Check ((@($stopQFail.Failed) -join ' ') -match 'enumeration failed') 'cim: enumeration failure makes Stop report Failed'
    Check ((@($stopQFail.Stopped).Count -eq 0) -and ($script:stopCalls -eq 0)) 'cim: enumeration failure reports nothing stopped and kills nothing'
    $gateFail = Invoke-W11CatPreDeployWatcherStop -InstallDir $cimA -ProcessQuery $qThrow -TimeoutMs 150 -StopAction { param($id) $script:stopCalls++ }
    Check ((-not $gateFail.Ok) -and (@($gateFail.Blocking).Count -ge 1)) 'cim: install pre-deploy gate blocks on query failure'
    $qNone = { param($f) @() }
    $infoNone = Get-W11CatWatcherInfo -InstallDir $cimA -ProcessQuery $qNone
    Check ($infoNone.EnumerationOk -and ($infoNone.Status -eq 'ok') -and (@($infoNone.Confirmed).Count -eq 0)) 'cim: successful empty enumeration is ok'
    $stopNone = Stop-W11CatWatchers -InstallDir $cimA -ProcessQuery $qNone -TimeoutMs 100
    Check ((@($stopNone.Failed).Count -eq 0) -and (@($stopNone.Stopped).Count -eq 0) -and $stopNone.EnumerationOk) 'cim: successful empty enumeration stops nothing and fails nothing'

    # identity recheck query throws after enumeration succeeded
    $cimB = New-InstallDir 'cimB'
    $fakeExeB = Join-Path $cimB 'w11cat-watch.exe'
    $fakeTimeB = [DateTime]::UtcNow
    $fakeB = [pscustomobject]@{ ProcessId = 555551; Name = 'w11cat-watch.exe'; ExecutablePath = $fakeExeB; CreationDate = $fakeTimeB; CommandLine = '--dll fake' }
    $qRecheckFail = { param($f) if ($f -like 'ProcessId=*') { throw 'recheck boom' } else { @($fakeB) } }
    $script:stopCalls = 0
    $stopRecheck = Stop-W11CatWatchers -InstallDir $cimB -ProcessQuery $qRecheckFail -TimeoutMs 200 -StopAction { param($id) $script:stopCalls++ }
    Check ((@($stopRecheck.Failed) -join ' ') -match 're-verify|query failed') 'cim: recheck query failure reported in Failed'
    Check ((@($stopRecheck.Stopped).Count -eq 0) -and ($script:stopCalls -eq 0)) 'cim: recheck failure stops nothing and reports nothing stopped'

    # exit-confirmation poll query throws after stop request
    $cimC = New-InstallDir 'cimC'
    $fakeExeC = Join-Path $cimC 'w11cat-watch.exe'
    $fakeTimeC = [DateTime]::UtcNow
    $fakeC = [pscustomobject]@{ ProcessId = 555552; Name = 'w11cat-watch.exe'; ExecutablePath = $fakeExeC; CreationDate = $fakeTimeC; CommandLine = '--dll fake' }
    $script:pidCalls = 0
    $qPollFail = { param($f) if ($f -like 'ProcessId=*') { $script:pidCalls++; if ($script:pidCalls -ge 2) { throw 'poll boom' }; @($fakeC) } else { @($fakeC) } }
    $script:stopCalls = 0
    $stopPoll = Stop-W11CatWatchers -InstallDir $cimC -ProcessQuery $qPollFail -TimeoutMs 500 -StopAction { param($id) $script:stopCalls++ }
    Check ((@($stopPoll.Failed) -join ' ') -match 'cannot confirm exit|query failed') 'cim: exit-confirmation query failure reported in Failed'
    Check ((@($stopPoll.Stopped).Count -eq 0) -and ($script:stopCalls -eq 1)) 'cim: exit-confirmation query failure not reported as stopped'
    $gatePoll = Invoke-W11CatPreDeployWatcherStop -InstallDir $cimC -ProcessQuery $qPollFail -TimeoutMs 500 -StopAction { param($id) }
    Check (-not $gatePoll.Ok) 'cim: install pre-deploy gate blocks when exit cannot be confirmed'
    $installText = [IO.File]::ReadAllText((Join-Path $root 'tools\install.ps1'), [Text.Encoding]::UTF8)
    $iGate = $installText.IndexOf('Invoke-W11CatPreDeployWatcherStop')
    $iDeploy = $installText.IndexOf('Invoke-W11CatFileDeploy')
    Check (($iGate -ge 0) -and ($iDeploy -gt $iGate) -and ($installText.Substring($iGate, $iDeploy - $iGate) -match 'throw')) 'cim: install.ps1 aborts before file deploy when stop gate fails'

    # ---- 14. residue ownership tightening (all files must be proven; scripts have no trusted hash in old markers) ----
    $d14 = New-InstallDir 'd14'
    [void](New-OldInstall $d14)
    $d14Dll = Join-Path $d14 'w11cat.dll'
    $d14Watch = Join-Path $d14 'w11cat-watch.exe'
    $d14Marker = Join-Path $d14 'install.json'
    function New-D14Residue([string]$name) {
        $p = Join-Path $d14 $name
        New-Item -ItemType Directory -Force -Path $p | Out-Null
        return $p
    }
    $utf8NoBom = New-Object Text.UTF8Encoding($false)
    $rA = New-D14Residue '.backup-modwatch'
    Copy-Item -LiteralPath $d14Marker -Destination (Join-Path $rA 'install.json') -Force
    Copy-Item -LiteralPath $d14Dll -Destination (Join-Path $rA 'w11cat.dll') -Force
    [IO.File]::WriteAllText((Join-Path $rA 'watch.ps1'), 'tampered-watch.ps1', $utf8NoBom)
    $rB = New-D14Residue '.backup-moduninstall'
    Copy-Item -LiteralPath $d14Marker -Destination (Join-Path $rB 'install.json') -Force
    Copy-Item -LiteralPath $d14Watch -Destination (Join-Path $rB 'w11cat-watch.exe') -Force
    [IO.File]::WriteAllText((Join-Path $rB 'uninstall.ps1'), 'tampered-uninstall.ps1', $utf8NoBom)
    $rC = New-D14Residue '.backup-modcommon'
    Copy-Item -LiteralPath $d14Marker -Destination (Join-Path $rC 'install.json') -Force
    Copy-Item -LiteralPath $d14Dll -Destination (Join-Path $rC 'w11cat.dll') -Force
    Copy-Item -LiteralPath $d14Watch -Destination (Join-Path $rC 'w11cat-watch.exe') -Force
    [IO.File]::WriteAllText((Join-Path $rC 'security-common.ps1'), 'tampered-common.ps1', $utf8NoBom)
    $fullNames = @('w11cat.dll', 'w11cat-watch.exe', 'watch.ps1', 'uninstall.ps1', 'security-common.ps1', 'SHA256SUMS.txt', 'release.json')
    $rD = New-D14Residue '.backup-fullsnap'
    $arts = [ordered]@{}
    foreach ($n in $fullNames) {
        Copy-Item -LiteralPath (Join-Path $d14 $n) -Destination (Join-Path $rD $n) -Force
        $arts[$n] = @{ sha256 = (Get-FileSha256Hex -Path (Join-Path $rD $n)) }
    }
    $mFull = [ordered]@{ product = 'w11cat'; version = '0.9'; installDir = $d14; artifacts = $arts }
    [IO.File]::WriteAllText((Join-Path $rD 'install.json'), ($mFull | ConvertTo-Json -Depth 6), $utf8NoBom)
    $rE = New-D14Residue '.backup-allmismatch'
    foreach ($n in $fullNames) { Copy-Item -LiteralPath (Join-Path $d14 $n) -Destination (Join-Path $rE $n) -Force }
    [IO.File]::WriteAllText((Join-Path $rE 'install.json'), ($mFull | ConvertTo-Json -Depth 6), $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $rE 'watch.ps1'), 'changed-after-hash', $utf8NoBom)
    Check (Test-W11CatOwnedResidueDir -Dir $rD -InstallDir $d14) 'residue14: full new-format snapshot (all file hashes) recognised'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $rA -InstallDir $d14)) 'residue14: valid marker + dll + modified watch.ps1 rejected'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $rB -InstallDir $d14)) 'residue14: valid marker + watcher + modified uninstall.ps1 rejected'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $rC -InstallDir $d14)) 'residue14: valid binaries + modified security-common.ps1 rejected'
    Check (-not (Test-W11CatOwnedResidueDir -Dir $rE -InstallDir $d14)) 'residue14: all known names present with one hash mismatch rejected'
    $rr14 = Remove-W11CatLegacyResidue -InstallDir $d14
    Check (-not (Test-Path -LiteralPath $rD)) 'residue14: fully verified snapshot removed'
    Check ((Test-Path -LiteralPath (Join-Path $rA 'watch.ps1')) -and (Test-Path -LiteralPath (Join-Path $rB 'uninstall.ps1')) -and (Test-Path -LiteralPath (Join-Path $rC 'security-common.ps1')) -and (Test-Path -LiteralPath (Join-Path $rE 'watch.ps1'))) 'residue14: all unproven/tampered dirs kept with original files'
    Check (@($rr14.Removed).Count -eq 1 -and @($rr14.Kept).Count -eq 4) 'residue14: removal/keep counts correct'

    # ---- 15. orphaned vs unknown installed-state classification (corrupt marker is never "no installed state") ----
    function Invoke-MarkerUnknownCase([string]$label, [scriptblock]$WriteMarker) {
        foreach ($kind in @('recovery', 'guard')) {
            $d = New-InstallDir ($label + '-' + $kind)
            & $WriteMarker $d
            $mi = Get-InstallMarkerInfo -InstallDir $d
            Check (($mi.State -eq 'invalid') -or ($mi.State -eq 'mismatch')) ($label + ' [' + $kind + ']: marker reported as invalid/mismatch, not absent')
            Check (-not (Test-W11CatNoInstalledState -InstallDir $d)) ($label + ' [' + $kind + ']: not classified as no-installed-state')
            Check ((Get-W11CatInstalledStateKind -InstallDir $d) -eq 'unknown') ($label + ' [' + $kind + ']: installed state kind is unknown')
            $tx = New-W11CatTransaction -InstallDir $d -Version '1' -SourceCommit 'c'
            $tx.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('a' * 64) })
            $backupBytes = 'backup-' + $label + '-' + $kind
            [IO.File]::WriteAllText((Join-Path (Join-Path $tx.Dir 'old') 'w11cat.dll'), $backupBytes, $utf8NoBom)
            Set-W11CatTxPhase -TxDir $tx.Dir -State $tx.State -Phase 'Committed'
            if ($kind -eq 'recovery') { $r = Invoke-W11CatTransactionRecovery -InstallDir $d; $txt = @($r.Errors) -join ' ' }
            else { $r = Invoke-W11CatUninstallTxnGuard -InstallDir $d; $txt = @($r.Errors) -join ' ' }
            Check (-not $r.Ok) ($label + ' [' + $kind + ']: reports failure (not orphaned/non-fatal)')
            Check ($txt -match 'unknown') ($label + ' [' + $kind + ']: unknown state reason recorded')
            $bp = Join-Path (Join-Path $tx.Dir 'old') 'w11cat.dll'
            Check ((Test-Path -LiteralPath $bp) -and ([IO.File]::ReadAllText($bp) -eq $backupBytes)) ($label + ' [' + $kind + ']: backup kept byte-identical')
        }
    }
    Invoke-MarkerUnknownCase 'om-badjson' { param($d) [IO.File]::WriteAllText((Join-Path $d 'install.json'), '{ not json', (New-Object Text.UTF8Encoding($false))) }
    Invoke-MarkerUnknownCase 'om-truncated' { param($d) [IO.File]::WriteAllText((Join-Path $d 'install.json'), '{"product":"w11cat","installDir":"C:\\cut', (New-Object Text.UTF8Encoding($false))) }
    Invoke-MarkerUnknownCase 'om-product' { param($d) [IO.File]::WriteAllText((Join-Path $d 'install.json'), (@{ product = 'other'; installDir = $d } | ConvertTo-Json), (New-Object Text.UTF8Encoding($false))) }
    Invoke-MarkerUnknownCase 'om-dirmismatch' { param($d) [IO.File]::WriteAllText((Join-Path $d 'install.json'), (@{ product = 'w11cat'; installDir = (Join-Path $d 'somewhere-else') } | ConvertTo-Json), (New-Object Text.UTF8Encoding($false))) }

    # absent marker + no binaries is the ONLY orphaned state; still non-fatal and backup kept
    foreach ($kind in @('recovery', 'guard')) {
        $dn = New-InstallDir ('om-none-' + $kind)
        Check ((Get-InstallMarkerInfo -InstallDir $dn).State -eq 'absent') ('orphan [' + $kind + ']: absent marker reported absent')
        Check (Test-W11CatNoInstalledState -InstallDir $dn) ('orphan [' + $kind + ']: absent marker + no binaries is no-installed-state')
        $txn = New-W11CatTransaction -InstallDir $dn -Version '1' -SourceCommit 'c'
        $txn.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = ('a' * 64) })
        [IO.File]::WriteAllText((Join-Path (Join-Path $txn.Dir 'old') 'w11cat.dll'), ('orphan-backup-' + $kind), $utf8NoBom)
        Set-W11CatTxPhase -TxDir $txn.Dir -State $txn.State -Phase 'Committed'
        if ($kind -eq 'recovery') { $ro = Invoke-W11CatTransactionRecovery -InstallDir $dn; $oTxt = @($ro.Actions) -join ' ' }
        else { $ro = Invoke-W11CatUninstallTxnGuard -InstallDir $dn; $oTxt = @($ro.Warnings) -join ' ' }
        Check ($ro.Ok) ('orphan [' + $kind + ']: absent marker + no binaries is non-fatal')
        Check ($oTxt -match 'orphaned') ('orphan [' + $kind + ']: orphaned classification recorded')
        Check (Test-Path -LiteralPath (Join-Path (Join-Path $txn.Dir 'old') 'w11cat.dll')) ('orphan [' + $kind + ']: backup kept')
    }

    # ---- 16. rollback preflight backup hash verification ----
    function Get-TextSha256([string]$text) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($text)
            $hash = $sha.ComputeHash($bytes)
            return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
        } finally { $sha.Dispose() }
    }
    $goodOld = 'previous-good-bytes'
    $newDeployed = 'newly-deployed-bytes'
    $preGood = Get-TextSha256 $goodOld
    $newGood = Get-TextSha256 $newDeployed
    function Invoke-BackupCase([string]$label, [string]$phase, $targetContent, $backupContent, [bool]$expectOk, [string]$errorPattern, [string]$expectTargetHash = '') {
        foreach ($kind in @('recovery', 'guard')) {
            $d = New-InstallDir ($label + '-' + $kind)
            $tx = New-W11CatTransaction -InstallDir $d -Version '1' -SourceCommit 'c'
            $tx.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = $preGood; newSha = $newGood })
            $targetPath = Join-Path $d 'w11cat.dll'
            if ($null -ne $targetContent) { [IO.File]::WriteAllText($targetPath, [string]$targetContent, (New-Object Text.UTF8Encoding($false))) }
            $backupPath = Join-Path (Join-Path $tx.Dir 'old') 'w11cat.dll'
            $backupBytes = $null
            if ($null -ne $backupContent) {
                [IO.File]::WriteAllText($backupPath, [string]$backupContent, (New-Object Text.UTF8Encoding($false)))
                $backupBytes = [IO.File]::ReadAllBytes($backupPath)
            }
            Set-W11CatTxPhase -TxDir $tx.Dir -State $tx.State -Phase $phase
            $beforeHash = $(if (Test-Path -LiteralPath $targetPath -PathType Leaf) { Get-FileSha256Hex -Path $targetPath } else { '' })
            if ($kind -eq 'recovery') { $r = Invoke-W11CatTransactionRecovery -InstallDir $d; $txt = @($r.Errors) -join ' ' }
            else { $r = Invoke-W11CatUninstallTxnGuard -InstallDir $d; $txt = @($r.Errors) -join ' ' }
            $afterHash = $(if (Test-Path -LiteralPath $targetPath -PathType Leaf) { Get-FileSha256Hex -Path $targetPath } else { '' })
            Check ($r.Ok -eq $expectOk) ($label + ' [' + $kind + ']: result Ok=' + $expectOk)
            if (-not $expectOk) {
                Check ($afterHash -eq $beforeHash) ($label + ' [' + $kind + ']: installed target hash unchanged')
                $backupOk = $true
                if ($null -ne $backupBytes) {
                    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) { $backupOk = $false }
                    else {
                        $nowBytes = [IO.File]::ReadAllBytes($backupPath)
                        if ($nowBytes.Length -ne $backupBytes.Length) { $backupOk = $false }
                        else { for ($i = 0; $i -lt $nowBytes.Length; $i++) { if ($nowBytes[$i] -ne $backupBytes[$i]) { $backupOk = $false; break } } }
                    }
                }
                Check $backupOk ($label + ' [' + $kind + ']: backup present and byte-identical')
                Check (Test-Path -LiteralPath $tx.Dir) ($label + ' [' + $kind + ']: transaction dir not cleaned')
                Check ($txt -match $errorPattern) ($label + ' [' + $kind + ']: failure reason recorded')
            } else {
                Check ($afterHash -eq $expectTargetHash) ($label + ' [' + $kind + ']: target restored/unchanged as expected')
                Check (-not (Test-Path -LiteralPath $tx.Dir)) ($label + ' [' + $kind + ']: transaction dir cleaned after verified rollback')
            }
        }
    }
    Invoke-BackupCase 'b-mismatch' 'Deploying' 'current-other-content' 'corrupted-backup' $false 'backup content hash mismatch'
    Invoke-BackupCase 'b-mismatch-newtarget' 'Deploying' $newDeployed 'corrupted-backup' $false 'backup content hash mismatch'
    Invoke-BackupCase 'b-mismatch-other' 'Failed' 'arbitrary-other-content' 'corrupted-backup' $false 'backup content hash mismatch'
    Invoke-BackupCase 'b-good-restore' 'Deploying' $newDeployed $goodOld $true '' $preGood
    Invoke-BackupCase 'b-missing-target-pre' 'Verifying' $goodOld $null $true '' $preGood
    Invoke-BackupCase 'b-missing-target-other' 'Deploying' 'unexpected-current-content' $null $false 'backup missing and installed file differs'
    Invoke-BackupCase 'b-missing-target-none' 'Deploying' $null $null $false 'backup missing and installed file missing'

    # ---- 17. legacy PowerShell watcher stop confirmation (injectable process queries) ----
    $legacyDir = New-InstallDir 'legacy17'
    $legacyWatcherCmd = Join-Path $legacyDir 'watch.ps1'
    $script:lgStopCalls = 0
    $script:lgAlive = $true
    $script:lgPidCalls = 0
    $script:lgTime = [DateTime]::UtcNow
    $script:lgProc = [pscustomobject]@{
        ProcessId = 666001
        Name = 'powershell.exe'
        CommandLine = ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $legacyWatcherCmd + '"')
        CreationDate = $script:lgTime
        ExecutablePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $script:lgProcReused = [pscustomobject]@{
        ProcessId = 666001
        Name = 'powershell.exe'
        CommandLine = $script:lgProc.CommandLine
        CreationDate = $script:lgTime.AddSeconds(30)
        ExecutablePath = $script:lgProc.ExecutablePath
    }
    $qLegacyThrow = { param($f) throw 'legacy cim boom' }
    $liFail = Get-W11CatLegacyWatcherInfo -InstallDir $legacyDir -ProcessQuery $qLegacyThrow
    Check ((-not $liFail.EnumerationOk) -and ($liFail.Status -eq 'query-failed') -and ($liFail.Error -match 'legacy cim boom')) 'legacy: enumeration query failure reported (not empty)'
    $lStopFailQ = Stop-W11CatLegacyWatchers -InstallDir $legacyDir -ProcessQuery $qLegacyThrow -TimeoutMs 100 -StopAction { param($id) $script:lgStopCalls++ }
    Check (((@($lStopFailQ.Failed) -join ' ') -match 'enumeration failed') -and (@($lStopFailQ.Stopped).Count -eq 0) -and ($script:lgStopCalls -eq 0)) 'legacy: enumeration failure blocks and stops nothing'
    $lGateFailQ = Invoke-W11CatPreDeployLegacyWatcherStop -InstallDir $legacyDir -ProcessQuery $qLegacyThrow -TimeoutMs 100 -StopAction { param($id) $script:lgStopCalls++ }
    Check (-not $lGateFailQ.Ok) 'legacy: pre-deploy gate blocks on enumeration failure'

    # normal stop + confirmed exit
    $script:lgAlive = $true
    $script:lgStopCalls = 0
    $qLegacyAlive = { param($f) if ($f -like 'ProcessId=*') { if ($script:lgAlive) { @($script:lgProc) } else { @() } } else { @($script:lgProc) } }
    $lInfo = Get-W11CatLegacyWatcherInfo -InstallDir $legacyDir -ProcessQuery $qLegacyAlive
    Check ($lInfo.EnumerationOk -and (@($lInfo.Confirmed).Count -eq 1) -and ([int]$lInfo.Confirmed[0].Pid -eq 666001)) 'legacy: matching watcher confirmed with pid + creation time'
    $lStopOk = Stop-W11CatLegacyWatchers -InstallDir $legacyDir -ProcessQuery $qLegacyAlive -TimeoutMs 600 -StopAction { param($id) $script:lgStopCalls++; $script:lgAlive = $false }
    Check (((@($lStopOk.Failed).Count -eq 0) -and (@($lStopOk.Stopped).Count -eq 1) -and ($lStopOk.Stopped[0].State -eq 'stopped') -and ($script:lgStopCalls -eq 1))) 'legacy: normal stop request followed by confirmed exit'
    $script:lgAlive = $true
    $script:lgStopCalls = 0
    $lGateOk = Invoke-W11CatPreDeployLegacyWatcherStop -InstallDir $legacyDir -ProcessQuery $qLegacyAlive -TimeoutMs 600 -StopAction { param($id) $script:lgStopCalls++; $script:lgAlive = $false }
    Check ($lGateOk.Ok -and (@($lGateOk.Stop.Stopped).Count -eq 1)) 'legacy: pre-deploy gate passes after confirmed stop'

    # stop request fails
    $script:lgAlive = $true
    $script:lgStopCalls = 0
    $lStopThrow = Stop-W11CatLegacyWatchers -InstallDir $legacyDir -ProcessQuery $qLegacyAlive -TimeoutMs 200 -StopAction { param($id) $script:lgStopCalls++; throw 'access denied' }
    Check (((@($lStopThrow.Failed) -join ' ') -match 'stop request failed') -and (@($lStopThrow.Stopped).Count -eq 0) -and ($script:lgStopCalls -eq 1)) 'legacy: stop request failure is Failed, not counted as stopped'
    Check (-not (Invoke-W11CatPreDeployLegacyWatcherStop -InstallDir $legacyDir -ProcessQuery $qLegacyAlive -TimeoutMs 200 -StopAction { param($id) throw 'access denied' }).Ok) 'legacy: pre-deploy gate blocks on stop request failure'

    # process still alive at timeout
    $script:lgAlive = $true
    $script:lgStopCalls = 0
    $lStopAlive = Stop-W11CatLegacyWatchers -InstallDir $legacyDir -ProcessQuery $qLegacyAlive -TimeoutMs 250 -StopAction { param($id) $script:lgStopCalls++ }
    Check (((@($lStopAlive.Failed) -join ' ') -match 'still alive') -and (@($lStopAlive.Stopped).Count -eq 0) -and ($script:lgStopCalls -eq 1)) 'legacy: still alive at timeout reported Failed, not stopped'

    # process query fails while confirming exit
    $script:lgAlive = $true
    $script:lgStopCalls = 0
    $script:lgPidCalls = 0
    $qLegacyPollFail = { param($f) if ($f -like 'ProcessId=*') { $script:lgPidCalls++; if ($script:lgPidCalls -ge 2) { throw 'legacy poll boom' }; @($script:lgProc) } else { @($script:lgProc) } }
    $lStopPoll = Stop-W11CatLegacyWatchers -InstallDir $legacyDir -ProcessQuery $qLegacyPollFail -TimeoutMs 500 -StopAction { param($id) $script:lgStopCalls++ }
    Check (((@($lStopPoll.Failed) -join ' ') -match 'cannot confirm exit|query failed') -and (@($lStopPoll.Stopped).Count -eq 0) -and ($script:lgStopCalls -eq 1)) 'legacy: exit-confirmation query failure reported Failed, not stopped'
    $script:lgPidCalls = 0
    $lGatePoll = Invoke-W11CatPreDeployLegacyWatcherStop -InstallDir $legacyDir -ProcessQuery $qLegacyPollFail -TimeoutMs 500 -StopAction { param($id) }
    Check (-not $lGatePoll.Ok) 'legacy: pre-deploy gate blocks on exit-confirmation query failure'

    # PID reuse: same PID but different creation time is not killed or reported as stopped
    $script:lgStopCalls = 0
    $qLegacyReused = { param($f) if ($f -like 'ProcessId=*') { @($script:lgProcReused) } else { @($script:lgProc) } }
    $lStopReused = Stop-W11CatLegacyWatchers -InstallDir $legacyDir -ProcessQuery $qLegacyReused -TimeoutMs 200 -StopAction { param($id) $script:lgStopCalls++ }
    Check (($script:lgStopCalls -eq 0) -and (@($lStopReused.Stopped).Count -eq 0) -and (@($lStopReused.Failed).Count -eq 0) -and (@($lStopReused.Skipped).Count -eq 1)) 'legacy: PID reuse (creation time mismatch) not stopped and not reported stopped'
    $lGateReused = Invoke-W11CatPreDeployLegacyWatcherStop -InstallDir $legacyDir -ProcessQuery $qLegacyReused -TimeoutMs 200 -StopAction { param($id) $script:lgStopCalls++ }
    Check ($lGateReused.Ok -and ($script:lgStopCalls -eq 0)) 'legacy: PID reuse treated as original exited, no kill'

    # no matching legacy watcher: unrelated PowerShell process is not touched and install continues
    $script:lgStopCalls = 0
    $qLegacyUnrelated = { param($f) @([pscustomobject]@{ ProcessId = 666002; Name = 'powershell.exe'; CommandLine = 'powershell.exe -File C:\other\script.ps1'; CreationDate = [DateTime]::UtcNow; ExecutablePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' }) }
    $lInfoNone = Get-W11CatLegacyWatcherInfo -InstallDir $legacyDir -ProcessQuery $qLegacyUnrelated
    Check ($lInfoNone.EnumerationOk -and (@($lInfoNone.Confirmed).Count -eq 0)) 'legacy: unrelated PowerShell process not confirmed'
    $lStopNone = Stop-W11CatLegacyWatchers -InstallDir $legacyDir -ProcessQuery $qLegacyUnrelated -TimeoutMs 100 -StopAction { param($id) $script:lgStopCalls++ }
    Check (((@($lStopNone.Stopped).Count -eq 0) -and (@($lStopNone.Failed).Count -eq 0) -and ($script:lgStopCalls -eq 0))) 'legacy: no matching watcher -> nothing stopped, no failure'
    Check ((Invoke-W11CatPreDeployLegacyWatcherStop -InstallDir $legacyDir -ProcessQuery $qLegacyUnrelated -TimeoutMs 100 -StopAction { param($id) $script:lgStopCalls++ }).Ok) 'legacy: no matching watcher -> pre-deploy gate allows continue'
    $qLegacyEmpty = { param($f) @() }
    $lStopEmpty = Stop-W11CatLegacyWatchers -InstallDir $legacyDir -ProcessQuery $qLegacyEmpty -TimeoutMs 100 -StopAction { param($id) $script:lgStopCalls++ }
    Check (((@($lStopEmpty.Stopped).Count -eq 0) -and (@($lStopEmpty.Failed).Count -eq 0) -and ($script:lgStopCalls -eq 0))) 'legacy: empty enumeration -> nothing stopped, no failure'
    $iLegacyGate = $installText.IndexOf('Invoke-W11CatPreDeployLegacyWatcherStop')
    Check (($iLegacyGate -ge 0) -and ($iDeploy -gt $iLegacyGate) -and ($installText.Substring($iLegacyGate, $iDeploy - $iLegacyGate) -match 'throw')) 'legacy: install.ps1 aborts before file deploy when legacy stop gate fails'

    # ---- 18. backup directory enumeration failure disables auto cleanup ----
    $enumOldText = 'enum-old-content'
    $enumNewText = 'enum-new-content'
    $enumPre = Get-TextSha256 $enumOldText
    $enumNew = Get-TextSha256 $enumNewText
    foreach ($kind in @('recovery', 'guard')) {
        # rollback phase with backup present: enumeration failure must keep target/txn/backup
        $d = New-InstallDir ('enumfail-' + $kind)
        $tx = New-W11CatTransaction -InstallDir $d -Version '1' -SourceCommit 'c'
        $tx.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = $enumPre; newSha = $enumNew })
        $targetPath = Join-Path $d 'w11cat.dll'
        [IO.File]::WriteAllText($targetPath, $enumNewText, $utf8NoBom)
        $backupPath = Join-Path (Join-Path $tx.Dir 'old') 'w11cat.dll'
        [IO.File]::WriteAllText($backupPath, $enumOldText, $utf8NoBom)
        Set-W11CatTxPhase -TxDir $tx.Dir -State $tx.State -Phase 'Deploying'
        $beforeTarget = Get-FileSha256Hex -Path $targetPath
        $beforeBackup = Get-FileSha256Hex -Path $backupPath
        $enumThrow = { param($p) throw 'access denied enumerating backup directory' }
        if ($kind -eq 'recovery') { $r = Invoke-W11CatTransactionRecovery -InstallDir $d -BackupEnumerator $enumThrow; $etxt = @($r.Errors) -join ' ' }
        else { $r = Invoke-W11CatUninstallTxnGuard -InstallDir $d -BackupEnumerator $enumThrow; $etxt = @($r.Errors) -join ' ' }
        Check (-not $r.Ok) ('enum ' + $kind + ' Deploying: rejects enumeration failure')
        Check ((Get-FileSha256Hex -Path $targetPath) -eq $beforeTarget) ('enum ' + $kind + ' Deploying: target unchanged')
        Check ((Get-FileSha256Hex -Path $backupPath) -eq $beforeBackup) ('enum ' + $kind + ' Deploying: backup unchanged')
        Check (Test-Path -LiteralPath $tx.Dir) ('enum ' + $kind + ' Deploying: transaction dir kept')
        Check ($etxt -match 'enumeration failed') ('enum ' + $kind + ' Deploying: enumeration error recorded')

        # Preparing/Staging auto-discard path must also refuse on enumeration failure
        $d2 = New-InstallDir ('enumstage-' + $kind)
        $tx2 = New-W11CatTransaction -InstallDir $d2 -Version '1' -SourceCommit 'c'
        Set-W11CatTxPhase -TxDir $tx2.Dir -State $tx2.State -Phase 'Staging'
        if ($kind -eq 'recovery') { $r2 = Invoke-W11CatTransactionRecovery -InstallDir $d2 -BackupEnumerator $enumThrow; $etxt2 = @($r2.Errors) -join ' ' }
        else { $r2 = Invoke-W11CatUninstallTxnGuard -InstallDir $d2 -BackupEnumerator $enumThrow; $etxt2 = @($r2.Errors) -join ' ' }
        Check (-not $r2.Ok) ('enum ' + $kind + ' Staging: rejects enumeration failure')
        Check (Test-Path -LiteralPath $tx2.Dir) ('enum ' + $kind + ' Staging: transaction dir not discarded')
        Check ($etxt2 -match 'enumeration failed') ('enum ' + $kind + ' Staging: enumeration error recorded')

        # Committed cleanup must also refuse when backup enumeration fails
        $d3 = New-InstallDir ('enumcomm-' + $kind)
        [void](New-OldInstall $d3)
        $deployedSha = Get-FileSha256Hex -Path (Join-Path $d3 'w11cat.dll')
        $tx3 = New-W11CatTransaction -InstallDir $d3 -Version '1' -SourceCommit 'c'
        $tx3.State.files = @([pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = ('0' * 64); newSha = $deployedSha })
        [IO.File]::WriteAllText((Join-Path (Join-Path $tx3.Dir 'old') 'w11cat.dll'), 'committed-old-backup', $utf8NoBom)
        Set-W11CatTxPhase -TxDir $tx3.Dir -State $tx3.State -Phase 'Committed'
        if ($kind -eq 'recovery') { $r3 = Invoke-W11CatTransactionRecovery -InstallDir $d3 -BackupEnumerator $enumThrow; $etxt3 = @($r3.Errors) -join ' ' }
        else { $r3 = Invoke-W11CatUninstallTxnGuard -InstallDir $d3 -BackupEnumerator $enumThrow; $etxt3 = @($r3.Errors) -join ' ' }
        Check (-not $r3.Ok) ('enum ' + $kind + ' Committed: rejects enumeration failure')
        Check (Test-Path -LiteralPath $tx3.Dir) ('enum ' + $kind + ' Committed: transaction dir/backup kept')
        Check ((Get-FileSha256Hex -Path (Join-Path $d3 'w11cat.dll')) -eq $deployedSha) ('enum ' + $kind + ' Committed: target unchanged')
        Check ($etxt3 -match 'enumeration failed') ('enum ' + $kind + ' Committed: enumeration error recorded')
    }

    # multi-file transaction: first record valid, second backup corrupted -> preflight fails before any target change
    foreach ($kind in @('recovery', 'guard')) {
        $dm = New-InstallDir ('multifile-' + $kind)
        $txm = New-W11CatTransaction -InstallDir $dm -Version '1' -SourceCommit 'c'
        $firstOld = 'first-old-good'; $firstNew = 'first-new-deployed'
        $secondOld = 'second-old-good'; $secondNew = 'second-new-deployed'
        $txm.State.files = @(
            [pscustomobject]@{ name = 'w11cat.dll'; existed = $true; preSha = (Get-TextSha256 $firstOld); newSha = (Get-TextSha256 $firstNew) },
            [pscustomobject]@{ name = 'w11cat-watch.exe'; existed = $true; preSha = (Get-TextSha256 $secondOld); newSha = (Get-TextSha256 $secondNew) }
        )
        $firstTarget = Join-Path $dm 'w11cat.dll'
        $secondTarget = Join-Path $dm 'w11cat-watch.exe'
        [IO.File]::WriteAllText($firstTarget, $firstNew, $utf8NoBom)
        [IO.File]::WriteAllText($secondTarget, $secondNew, $utf8NoBom)
        $firstBackup = Join-Path (Join-Path $txm.Dir 'old') 'w11cat.dll'
        $secondBackup = Join-Path (Join-Path $txm.Dir 'old') 'w11cat-watch.exe'
        [IO.File]::WriteAllText($firstBackup, $firstOld, $utf8NoBom)
        [IO.File]::WriteAllText($secondBackup, 'second-corrupted-backup', $utf8NoBom)
        Set-W11CatTxPhase -TxDir $txm.Dir -State $txm.State -Phase 'Deploying'
        $firstBefore = Get-FileSha256Hex -Path $firstTarget
        $secondBefore = Get-FileSha256Hex -Path $secondTarget
        $firstBackupBefore = Get-FileSha256Hex -Path $firstBackup
        $secondBackupBefore = Get-FileSha256Hex -Path $secondBackup
        if ($kind -eq 'recovery') { $rm = Invoke-W11CatTransactionRecovery -InstallDir $dm; $mtxt = @($rm.Errors) -join ' ' }
        else { $rm = Invoke-W11CatUninstallTxnGuard -InstallDir $dm; $mtxt = @($rm.Errors) -join ' ' }
        Check (-not $rm.Ok) ('multifile ' + $kind + ': preflight fails on second backup mismatch')
        Check ((Get-FileSha256Hex -Path $firstTarget) -eq $firstBefore) ('multifile ' + $kind + ': first target not modified (preflight before any restore)')
        Check ((Get-FileSha256Hex -Path $secondTarget) -eq $secondBefore) ('multifile ' + $kind + ': second target not modified')
        Check ((Get-FileSha256Hex -Path $firstBackup) -eq $firstBackupBefore) ('multifile ' + $kind + ': first backup unchanged')
        Check ((Get-FileSha256Hex -Path $secondBackup) -eq $secondBackupBefore) ('multifile ' + $kind + ': second backup unchanged')
        Check (Test-Path -LiteralPath $txm.Dir) ('multifile ' + $kind + ': transaction dir kept')
        Check ($mtxt -match 'backup content hash mismatch') ('multifile ' + $kind + ': mismatch reason recorded')
    }

    # ---- 19. real uninstall.ps1 path: watcher stop gates abort before destructive cleanup ----
    $uninstallScript = Join-Path $root 'tools\uninstall.ps1'
    $uninstallWrapper = Join-Path $tmp 'uninstall_mock_wrapper.ps1'
    $uninstallWrapperText = @'
param([string]$UninstallScript, [string]$TargetDir, [string]$Mode, [int]$UnrelatedPid = 0)
$ErrorActionPreference = 'Continue'
$qEmpty = { param($f) @() }
$qThrow = { param($f) throw 'mock cim failure' }
$watcherExe = Join-Path $TargetDir 'w11cat-watch.exe'
$watchPs1 = Join-Path $TargetDir 'watch.ps1'
$WatcherProcessQuery = $null
$LegacyProcessQuery = $null
$WatcherStopAction = $null
$LegacyStopAction = $null
switch ($Mode) {
    'watcher-cim-fail' {
        $WatcherProcessQuery = $qThrow
        $LegacyProcessQuery = $qEmpty
    }
    'watcher-stop-fail' {
        $WatcherProcessQuery = [scriptblock]::Create("param(`$f) @([pscustomobject]@{ ProcessId = 777001; Name = 'w11cat-watch.exe'; ExecutablePath = '" + $watcherExe + "'; CreationDate = [DateTime]::UtcNow; CommandLine = '--dll fake' })")
        $LegacyProcessQuery = $qEmpty
        $WatcherStopAction = { param($id) throw 'mock stop denied' }
    }
    'legacy-cim-fail' {
        $WatcherProcessQuery = $qEmpty
        $LegacyProcessQuery = $qThrow
    }
    'legacy-stop-fail' {
        $WatcherProcessQuery = $qEmpty
        $LegacyProcessQuery = [scriptblock]::Create("param(`$f) @([pscustomobject]@{ ProcessId = 777002; Name = 'powershell.exe'; ExecutablePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'; CreationDate = [DateTime]::UtcNow; CommandLine = 'powershell.exe -NoProfile -File " + $watchPs1 + "' })")
        $LegacyStopAction = { param($id) throw 'mock legacy stop denied' }
    }
    'unrelated' {
        $WatcherProcessQuery = $qEmpty
        $LegacyProcessQuery = [scriptblock]::Create("param(`$f) @([pscustomobject]@{ ProcessId = " + $UnrelatedPid + "; Name = 'powershell.exe'; ExecutablePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'; CreationDate = [DateTime]::UtcNow; CommandLine = 'powershell.exe -NoProfile -Command Start-Sleep' })")
    }
    default {
        $WatcherProcessQuery = $qEmpty
        $LegacyProcessQuery = $qEmpty
    }
}
$params = @{
    InstallDir = $TargetDir
    Unattended = $true
    KeepData = $true
    WatcherProcessQuery = $WatcherProcessQuery
    LegacyProcessQuery = $LegacyProcessQuery
    WatcherStopAction = $WatcherStopAction
    LegacyStopAction = $LegacyStopAction
    SkipSystemIntegration = $true
}
$global:LASTEXITCODE = 0
& $UninstallScript @params
exit $LASTEXITCODE
'@
    [IO.File]::WriteAllText($uninstallWrapper, $uninstallWrapperText, $utf8NoBom)
    function Invoke-UninstallChild([string]$mode, [int]$unrelatedPid = 0) {
        $local = New-InstallDir ('ulocal-' + $mode)
        $cfgDir = Join-Path $local 'Win11StartCategoryStudio'
        New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
        $cfgPath = Join-Path $cfgDir 'config.json'
        [IO.File]::WriteAllText($cfgPath, '{"keep":"user-config"}', $utf8NoBom)
        $inst = New-InstallDir ('uinst-' + $mode)
        [void](New-OldInstall $inst)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $uninstallWrapper + '" -UninstallScript "' + $uninstallScript + '" -TargetDir "' + $inst + '" -Mode "' + $mode + '" -UnrelatedPid ' + $unrelatedPid
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.EnvironmentVariables['LOCALAPPDATA'] = $local
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outText = $proc.StandardOutput.ReadToEnd()
        $errText = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $outText; StdErr = $errText; InstallDir = $inst; ConfigPath = $cfgPath; Local = $local }
    }
    foreach ($m in @(
        @{ Mode = 'watcher-cim-fail'; LogPattern = 'watcher stop gate FAILED' },
        @{ Mode = 'watcher-stop-fail'; LogPattern = 'stop watcher failed' },
        @{ Mode = 'legacy-cim-fail'; LogPattern = 'watcher stop gate FAILED' },
        @{ Mode = 'legacy-stop-fail'; LogPattern = 'stop legacy watcher failed' }
    )) {
        $r = Invoke-UninstallChild -mode $m.Mode
        Check ($r.ExitCode -ne 0) ('uninstall path ' + $m.Mode + ': exits non-zero')
        Check ((Test-Path -LiteralPath (Join-Path $r.InstallDir 'w11cat.dll')) -and (Test-Path -LiteralPath (Join-Path $r.InstallDir 'w11cat-watch.exe')) -and (Test-Path -LiteralPath (Join-Path $r.InstallDir 'install.json'))) ('uninstall path ' + $m.Mode + ': program files untouched')
        Check ((Test-Path -LiteralPath $r.ConfigPath) -and ([IO.File]::ReadAllText($r.ConfigPath) -eq '{"keep":"user-config"}')) ('uninstall path ' + $m.Mode + ': user config untouched')
        $logPath = Join-Path $r.Local 'w11cat-uninstall.log'
        $logText = $(if (Test-Path -LiteralPath $logPath) { [IO.File]::ReadAllText($logPath) } else { '' })
        Check ($logText -match 'watcher stop gate FAILED') ('uninstall path ' + $m.Mode + ': failure written to uninstall log')
        Check ($logText -match $m.LogPattern) ('uninstall path ' + $m.Mode + ': specific stop failure logged')
    }
    $rOk = Invoke-UninstallChild -mode 'success'
    Check ($rOk.ExitCode -eq 0) 'uninstall path success: exits 0'
    Check (-not (Test-Path -LiteralPath (Join-Path $rOk.InstallDir 'w11cat.dll'))) 'uninstall path success: w11cat.dll deleted'
    Check (-not (Test-Path -LiteralPath (Join-Path $rOk.InstallDir 'install.json'))) 'uninstall path success: install.json deleted'
    Check (Test-Path -LiteralPath $rOk.ConfigPath) 'uninstall path success: user config retained with -KeepData'
    $logOk = Join-Path $rOk.Local 'w11cat-uninstall.log'
    Check ((Test-Path -LiteralPath $logOk) -and ([IO.File]::ReadAllText($logOk) -match 'uninstall done')) 'uninstall path success: completion logged'
    $dummy = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 30') -WindowStyle Hidden -PassThru
    try {
        Start-Sleep -Milliseconds 400
        $rUn = Invoke-UninstallChild -mode 'unrelated' -unrelatedPid ([int]$dummy.Id)
        Check ($rUn.ExitCode -eq 0) 'uninstall path unrelated: exits 0'
        Check ([bool](Get-Process -Id $dummy.Id -ErrorAction SilentlyContinue)) 'uninstall path unrelated: unrelated PowerShell process not stopped'
        Check (-not (Test-Path -LiteralPath (Join-Path $rUn.InstallDir 'w11cat.dll'))) 'uninstall path unrelated: own files deleted'
    } finally {
        if ($dummy) { try { if (-not $dummy.HasExited) { Stop-Process -Id $dummy.Id -Force -ErrorAction SilentlyContinue } } catch {} }
    }

    # ---- version comparison and install transition policy (downgrade guard) ----
    Check ((Compare-W11CatVersion -A '1.2.0' -B '1.10.0') -lt 0) 'version: 1.2.0 < 1.10.0 (numeric compare)'
    Check ((Compare-W11CatVersion -A '1.1.0' -B '1.1.0') -eq 0) 'version: 1.1.0 == 1.1.0'
    Check ((Compare-W11CatVersion -A '2.0.0' -B '1.9.9') -gt 0) 'version: 2.0.0 > 1.9.9'
    $threw = $false
    try { [void](Compare-W11CatVersion -A '1.0' -B '1.0.0') } catch { $threw = $true }
    Check $threw 'version: malformed version is rejected'
    $t0 = Get-W11CatInstallTransition -InstalledVersion '' -TargetVersion '1.1.0'
    Check ($t0.Kind -eq 'Install' -and $t0.Allowed) 'transition: fresh install allowed'
    $t1 = Get-W11CatInstallTransition -InstalledVersion '1.0.1' -TargetVersion '1.1.0'
    Check ($t1.Kind -eq 'Upgrade' -and $t1.Allowed) 'transition: older -> newer is upgrade and allowed'
    $t2 = Get-W11CatInstallTransition -InstalledVersion '1.1.0' -TargetVersion '1.1.0'
    Check ($t2.Kind -eq 'Reinstall' -and $t2.Allowed) 'transition: same version reinstall allowed'
    $t3 = Get-W11CatInstallTransition -InstalledVersion '1.1.0' -TargetVersion '1.0.1'
    Check ($t3.Kind -eq 'Downgrade' -and (-not $t3.Allowed)) 'transition: downgrade blocked by default'
    $t4 = Get-W11CatInstallTransition -InstalledVersion 'legacy' -TargetVersion '1.1.0'
    Check ($t4.Kind -eq 'Unknown' -and $t4.Allowed) 'transition: legacy non-semver install remains installable'
    Check ((Compare-W11CatVersion -A '1.1.0' -B '1.0.1') -gt 0) 'version: 1.1.0 > 1.0.1'

    Write-Output ("INSTALL_TESTS pass=" + $script:pass + " fail=" + $script:fail)
} finally {
    if ($watcherProc) { try { Stop-Process -Id $watcherProc.Id -Force -ErrorAction SilentlyContinue } catch {} }
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($script:fail -ne 0) { exit 1 }
exit 0
