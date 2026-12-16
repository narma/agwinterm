# A failed or expired download is a cache miss. Only use CI pushes in this repo,
# and compare Git trees before accepting any binaries from a previous run.
$ErrorActionPreference = 'Stop'
try {
    $run = gh run list --repo $env:GITHUB_REPOSITORY --workflow ci.yml --branch $env:DEFAULT_BRANCH `
        --event push --status success --limit 1 --json databaseId,headSha | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or -not $run.databaseId) { throw 'No successful CI push found' }

    $tree = git rev-parse HEAD:native/ghostty-vt
    if ($LASTEXITCODE -ne 0) { throw 'Could not identify local Ghostty inputs' }
    $previous = gh api "repos/$env:GITHUB_REPOSITORY/contents/native?ref=$($run.headSha)" `
        --jq '.[] | select(.name == "ghostty-vt") | .sha'
    if ($LASTEXITCODE -ne 0 -or $tree -ne $previous) {
        Write-Host 'No matching Ghostty inputs in previous CI run'
        exit 0
    }

    $staging = Join-Path $env:RUNNER_TEMP 'ghostty-restore'
    gh run download $run.databaseId --repo $env:GITHUB_REPOSITORY --name $env:ARTIFACT --dir $staging
    if ($LASTEXITCODE -ne 0) { throw 'Artifact unavailable' }
    $null = New-Item -ItemType Directory -Force -Path $env:DESTINATION
    Copy-Item -Path "$staging/*" -Destination $env:DESTINATION -Force
    Write-Host "Restored $env:ARTIFACT from CI run $($run.databaseId)"
    'restored=true' >> $env:GITHUB_OUTPUT
} catch {
    Write-Warning "Building Ghostty locally. $($_.Exception.Message)"
}
exit 0
