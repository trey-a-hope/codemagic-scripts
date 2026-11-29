# Tags a Codemagic test build in GitHub and creates its pre-release.
#
# Windows (PowerShell) twin of tag_release.sh, for Codemagic Windows
# workflows, which run their scripts in PowerShell instead of bash. It does
# the same thing with the same environment variables, so either script can
# tag the same version and they agree on what already exists.
#
# Each app's Codemagic Windows workflow downloads a pinned version of it in
# its Post-publish script and runs it with the app's repo and name:
#
#   [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
#   $script = Join-Path $env:TEMP 'tag_release.ps1'
#   Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/trey-a-hope/codemagic-scripts/v1/tag_release.ps1' -OutFile $script
#   $env:GITHUB_REPOSITORY = 'trey-a-hope/<app repo>'
#   $env:APP_NAME = '<App Name>'
#   powershell -NoProfile -ExecutionPolicy Bypass -File $script
#
# It runs from $env:TEMP, so it finds the app's checkout from $CM_BUILD_DIR
# (the clone Codemagic built), falling back to the current directory.
#
# What it does, after a successful build:
#   1. Reads the version from pubspec.yaml (e.g. 26.11.7+12) and names the
#      tag v<versionName>+<versionCode> (e.g. v26.11.7+12).
#   2. Creates an annotated tag on $CM_COMMIT, the exact commit built, with
#      the app name, Codemagic build number and workflow in its message.
#   3. Creates a GitHub pre-release for the tag, titled
#      "<versionName> (<versionCode>)", whose body is release_notes.txt at
#      that commit, unchanged. release_notes.txt is the only source of
#      release notes; GitHub's generated notes are never used.
#
# It never fails the build: the build has already reached testers by the
# time it runs, so every problem is printed as a WARNING with what to fix,
# and the script exits 0.
#
# Redirects: GitHub answers 301/307 for a repo that was renamed (e.g.
# my_app -> my-app). The script follows them itself, sending the token only
# to the same API host, and prints the repo's new name so the workflow can
# be updated.
#
# Needs GITHUB_TAG_TOKEN, a fine-grained token for the app's own repo
# ($GITHUB_REPOSITORY) with Contents read and write, stored in that app's
# Codemagic environment variables as a secure variable.
# The token is only ever sent in a request header and never printed.
#
# Environment (Codemagic sets the CM_* and BUILD_NUMBER values; the
# workflow sets the rest):
#   GITHUB_REPOSITORY     owner/repo of the app, e.g. trey-a-hope/scorbord
#                         (required)
#   APP_NAME              app name for the tag message, e.g. Scorbord
#                         (optional, defaults to the repo name)
#   GITHUB_TAG_TOKEN      the token above (required)
#   CM_COMMIT             commit that was built (required)
#   CM_BUILD_STEP_STATUS  "success" when the build step passed
#   BUILD_NUMBER          Codemagic build number, for the tag message
#   CM_WORKFLOW_NAME      workflow name, for the tag message (optional)
#   CM_BUILD_DIR          the app's checkout (default: current directory)
#   GITHUB_API_URL        default https://api.github.com (tests point it at
#                         a local fake)
#
# Works in Windows PowerShell 5.1 and PowerShell 7+. Keep this file ASCII:
# Windows PowerShell 5.1 reads a BOM-less file in the system code page.

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Write-Info([string]$Message) { Write-Host "build tag: $Message" }
function Write-Warn([string]$Message) { Write-Host "WARNING (build tag): $Message" }

function Get-EnvValue([string]$Name) {
  $value = [Environment]::GetEnvironmentVariable($Name)
  if ($null -eq $value) { return '' }
  return $value
}

$script:Repo = (Get-EnvValue 'GITHUB_REPOSITORY').Trim()
$script:App = Get-EnvValue 'APP_NAME'
if (-not $script:App) { $script:App = ($script:Repo -split '/')[-1] }
$script:Api = Get-EnvValue 'GITHUB_API_URL'
if (-not $script:Api) { $script:Api = 'https://api.github.com' }
$script:Api = $script:Api.TrimEnd('/')
$script:Commit = (Get-EnvValue 'CM_COMMIT').Trim()
$script:Token = Get-EnvValue 'GITHUB_TAG_TOKEN'
$script:Http = $null

# The HTTP client. HttpClient (not Invoke-RestMethod) because it behaves the
# same in PowerShell 5.1 and 7: it returns every status code instead of
# throwing on 4xx, and with automatic redirects off the script can follow a
# renamed repo's redirect while keeping the token on the same host.
function Initialize-Http {
  # Windows PowerShell 5.1 still defaults to TLS 1.0, which GitHub refuses.
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  } catch { }
  Add-Type -AssemblyName System.Net.Http
  $handler = New-Object System.Net.Http.HttpClientHandler
  $handler.AllowAutoRedirect = $false
  $client = New-Object System.Net.Http.HttpClient($handler)
  $client.Timeout = [TimeSpan]::FromSeconds(60)
  $script:Http = $client
}

# One GitHub API call. Returns an object with Status (0 when the request
# itself failed), Body (the raw text) and Json (the parsed body, or $null).
# $Path is relative to the API root, e.g. /repos/owner/repo/git/refs.
function Invoke-GitHub([string]$Method, [string]$Path, $Body = $null) {
  $result = [pscustomobject]@{ Status = 0; Body = ''; Json = $null }
  $apiHost = ([Uri]$script:Api).Authority
  $url = $script:Api + $Path
  $json = $null
  if ($null -ne $Body) { $json = ConvertTo-Json -InputObject $Body -Depth 5 -Compress }

  for ($hop = 0; $hop -le 5; $hop++) {
    $request = New-Object System.Net.Http.HttpRequestMessage((New-Object System.Net.Http.HttpMethod($Method)), $url)
    $null = $request.Headers.TryAddWithoutValidation('Accept', 'application/vnd.github+json')
    $null = $request.Headers.TryAddWithoutValidation('X-GitHub-Api-Version', '2022-11-28')
    $null = $request.Headers.TryAddWithoutValidation('User-Agent', 'codemagic-tag-release')
    $null = $request.Headers.TryAddWithoutValidation('Authorization', "Bearer $($script:Token)")
    if ($null -ne $json) {
      $request.Content = New-Object System.Net.Http.StringContent($json, [Text.Encoding]::UTF8, 'application/json')
    }

    try {
      $response = $script:Http.SendAsync($request).GetAwaiter().GetResult()
    } catch {
      return $result
    }
    $status = [int]$response.StatusCode
    $location = $response.Headers.Location

    if ($status -ge 300 -and $status -lt 400 -and $null -ne $location) {
      $next = $location
      if (-not $next.IsAbsoluteUri) { $next = New-Object Uri((New-Object Uri($url)), $location) }
      if ($next.Authority -ne $apiHost) {
        $result.Status = $status
        return $result
      }
      Write-Repo-Rename $next
      $url = $next.AbsoluteUri
      $response.Dispose()
      continue
    }

    $result.Status = $status
    $result.Body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    $response.Dispose()
    if ($result.Body) {
      try { $result.Json = ConvertFrom-Json -InputObject $result.Body } catch { }
    }
    return $result
  }
  return $result
}

# Prints once that GitHub redirected the repo, so the workflow can be fixed.
$script:RenameNoted = $false
function Write-Repo-Rename([Uri]$Next) {
  if ($script:RenameNoted) { return }
  $script:RenameNoted = $true
  Write-Info "GitHub redirected $($script:Repo) to $($Next.AbsolutePath) (the repo was probably renamed). Following it; update GITHUB_REPOSITORY in the Post-publish script."
}

# A field of a parsed JSON object by dotted path, or ''.
function Get-JsonField($Object, [string]$Path) {
  $value = $Object
  foreach ($key in $Path.Split('.')) {
    if ($null -eq $value) { return '' }
    $property = $value.PSObject.Properties[$key]
    if ($null -eq $property) { return '' }
    $value = $property.Value
  }
  if ($null -eq $value) { return '' }
  return [string]$value
}

# True when the tag ref in $Response points at CM_COMMIT; warns otherwise.
function Test-ExistingTag([string]$Tag, $Response) {
  $existingSha = Get-JsonField $Response.Json 'object.sha'
  $existingType = Get-JsonField $Response.Json 'object.type'
  if ($existingType -eq 'tag') {
    # Annotated tag: follow it to the commit it points at.
    $tagObject = Invoke-GitHub 'GET' "/repos/$($script:Repo)/git/tags/$existingSha"
    if ($tagObject.Status -ne 200) {
      Write-Warn "couldn't read the tag object for $Tag (HTTP $($tagObject.Status)), so the pre-release was not checked."
      return $false
    }
    $existingSha = Get-JsonField $tagObject.Json 'object.sha'
  }
  if ($existingSha -ne $script:Commit) {
    Write-Warn "$Tag already exists on $existingSha, not on the built commit $($script:Commit). Left it where it is. Bump the version in pubspec.yaml so each build gets its own tag."
    return $false
  }
  Write-Info "$Tag already on $($script:Commit), keeping it."
  return $true
}

# Creates the annotated tag object, then the refs/tags ref pointing at it.
# Returns 0 on success, 2 when the ref already exists (another build won the
# race), 1 on any other failure.
function New-Tag([string]$Tag, [string]$Name, [string]$Code) {
  $buildNumber = Get-EnvValue 'BUILD_NUMBER'
  if (-not $buildNumber) { $buildNumber = '?' }
  $workflow = Get-EnvValue 'CM_WORKFLOW_NAME'
  if (-not $workflow) { $workflow = Get-EnvValue 'FCI_WORKFLOW_NAME' }
  if (-not $workflow) { $workflow = 'unknown' }
  $message = "$($script:App) $Name ($Code)`nCodemagic build $buildNumber, workflow $workflow"

  $tagObject = Invoke-GitHub 'POST' "/repos/$($script:Repo)/git/tags" ([ordered]@{
      tag = $Tag; message = $message; object = $script:Commit; type = 'commit' })
  if ($tagObject.Status -ne 201) {
    Write-Warn "couldn't create tag $Tag (HTTP $($tagObject.Status)): $(Get-JsonField $tagObject.Json 'message'). Check that GITHUB_TAG_TOKEN is valid and has Contents read and write."
    return 1
  }
  $sha = Get-JsonField $tagObject.Json 'sha'
  $ref = Invoke-GitHub 'POST' "/repos/$($script:Repo)/git/refs" ([ordered]@{
      ref = "refs/tags/$Tag"; sha = $sha })
  if ($ref.Status -eq 422) {
    Write-Info "$Tag was created by another build in the meantime."
    return 2
  }
  if ($ref.Status -ne 201) {
    Write-Warn "created the tag object for $Tag but couldn't add refs/tags/$Tag (HTTP $($ref.Status))."
    return 1
  }
  Write-Info "created $Tag on $($script:Commit)"
  return 0
}

# release_notes.txt at the built commit, as UTF-8 text, or ''.
function Get-ReleaseNotes([string]$Root) {
  $previousEncoding = [Console]::OutputEncoding
  $previousPreference = $ErrorActionPreference
  try {
    # git writes UTF-8; without this PowerShell decodes it in the console's
    # code page and mangles any non-ASCII character in the notes.
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $ErrorActionPreference = 'Continue'
    $lines = & git -C $Root show "$($script:Commit):release_notes.txt" 2>$null
    if ($LASTEXITCODE -ne 0 -or $null -eq $lines) { return '' }
    return (@($lines) -join "`n")
  } catch {
    return ''
  } finally {
    $ErrorActionPreference = $previousPreference
    try { [Console]::OutputEncoding = $previousEncoding } catch { }
  }
}

# Creates the pre-release from release_notes.txt at the built commit, unless
# one already exists for the tag.
function New-PreRelease([string]$Tag, [string]$Name, [string]$Code, [string]$Root) {
  $encTag = "v$Name%2B$Code"
  $existing = Invoke-GitHub 'GET' "/repos/$($script:Repo)/releases/tags/$encTag"
  if ($existing.Status -eq 200) {
    Write-Info "pre-release for $Tag already exists, keeping it."
    return
  }

  $notes = Get-ReleaseNotes $Root
  if (-not $notes -or -not $notes.Trim()) {
    Write-Warn "release_notes.txt is missing or empty at $($script:Commit), so $Tag has no pre-release. Add notes and create the release on GitHub by hand if needed."
    return
  }

  $release = Invoke-GitHub 'POST' "/repos/$($script:Repo)/releases" ([ordered]@{
      tag_name = $Tag; name = "$Name ($Code)"; body = $notes
      prerelease = $true; generate_release_notes = $false })
  if ($release.Status -ne 201) {
    Write-Warn "tagged $Tag but couldn't create its pre-release (HTTP $($release.Status)): $(Get-JsonField $release.Json 'message')."
    return
  }
  Write-Info "created pre-release $(Get-JsonField $release.Json 'html_url')"
}

function Invoke-Main {
  # 1. Only after a successful build.
  $buildStatus = Get-EnvValue 'CM_BUILD_STEP_STATUS'
  if ($buildStatus -ne 'success') {
    if (-not $buildStatus) { $buildStatus = 'unset' }
    Write-Info "build step status is '$buildStatus', not 'success', so no tag."
    return
  }
  if ($script:Repo -notmatch '^[^/\s]+/[^/\s]+$') {
    Write-Warn "GITHUB_REPOSITORY is not set to owner/repo (got '$($script:Repo)'). Set it in the Post-publish script, e.g. `$env:GITHUB_REPOSITORY = 'trey-a-hope/scorbord'. No tag."
    return
  }
  $buildDir = Get-EnvValue 'CM_BUILD_DIR'
  if (-not $buildDir) { $buildDir = '.' }
  try {
    $root = (Resolve-Path -LiteralPath $buildDir).ProviderPath
  } catch {
    Write-Warn "CM_BUILD_DIR '$buildDir' doesn't exist. No tag."
    return
  }
  $pubspec = Join-Path $root 'pubspec.yaml'
  if (-not (Test-Path -LiteralPath $pubspec -PathType Leaf)) {
    Write-Warn "no pubspec.yaml in $root. Set CM_BUILD_DIR to the app's checkout or run the script from it. No tag."
    return
  }
  if (-not $script:Token) {
    Write-Warn "GITHUB_TAG_TOKEN is not set. Add it in Codemagic ($($script:App) app, Environment variables, Secure) and import its group in this workflow. The build itself shipped."
    return
  }
  if (-not $script:Commit) {
    Write-Warn "CM_COMMIT is not set, so the built commit is unknown. No tag."
    return
  }

  # 2. The version from pubspec.yaml: "version: 26.11.6+11".
  $version = ''
  foreach ($line in [IO.File]::ReadAllLines($pubspec)) {
    if ($line -match '^version:\s*([^\s#]*)') {
      $version = $Matches[1] -replace "[`"']", ''
      break
    }
  }
  $plus = $version.IndexOf('+')
  if ($plus -ge 0) {
    $name = $version.Substring(0, $plus)
    $code = $version.Substring($plus + 1)
  } else {
    $name = $version
    $code = $version
  }
  if ($name -notmatch '^[0-9]+(\.[0-9]+)*$' -or $code -notmatch '^[0-9]+$') {
    Write-Warn "couldn't read 'version: <name>+<code>' from pubspec.yaml (got '$version'). No tag."
    return
  }
  $tag = "v$name+$code"
  $refPath = "/repos/$($script:Repo)/git/ref/tags/v$name%2B$code"
  Write-Info "tagging $($script:Commit) as $tag"

  Initialize-Http

  # 3. Idempotent: an existing tag on this commit is fine; on another commit
  # it is left alone.
  $existing = Invoke-GitHub 'GET' $refPath
  switch ($existing.Status) {
    200 {
      if (-not (Test-ExistingTag $tag $existing)) { return }
    }
    404 {
      $created = New-Tag $tag $name $code
      if ($created -eq 2) {
        # The other workflow tagged this version first.
        $existing = Invoke-GitHub 'GET' $refPath
        if ($existing.Status -ne 200) {
          Write-Warn "couldn't re-read $tag after another build created it (HTTP $($existing.Status))."
          return
        }
        if (-not (Test-ExistingTag $tag $existing)) { return }
      } elseif ($created -ne 0) {
        return
      }
    }
    { $_ -eq 401 -or $_ -eq 403 } {
      Write-Warn "GitHub refused the token (HTTP $($existing.Status)). It may have expired or lack Contents read and write on $($script:Repo). Renew GITHUB_TAG_TOKEN in Codemagic."
      return
    }
    default {
      Write-Warn "couldn't check for $tag on GitHub (HTTP $($existing.Status)). No tag."
      return
    }
  }

  New-PreRelease $tag $name $code $root
}

try {
  Invoke-Main
} catch {
  Write-Warn "unexpected error, so the tag or pre-release may be missing: $($_.Exception.Message)"
} finally {
  if ($null -ne $script:Http) { $script:Http.Dispose() }
}
exit 0
