# 吉米·智驱 v1 — Windows 拉取 / 构建 / 启动（唯一入口：双击 run.bat 或执行 .\run.bat）
#   .\run.bat                  默认（客户模式）：拉取阿里云 ACR 镜像并启动
#   .\run.bat --build          本地构建模式
#   .\run.bat --setup-ssh      引导配置 Windows OpenSSH 服务器并验证容器免密控宿主机（幂等可重跑）
#   .\run.bat 2026.12.23       切换 .env IMAGE_TAG 为指定版本并升级
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

$LogPath = Join-Path $PSScriptRoot "install.log"
$TranscriptStarted = $false
try {
    Start-Transcript -Path $LogPath -Append -Force | Out-Null
    $TranscriptStarted = $true
} catch {
    # 个别受限终端不支持 Transcript 时不阻断主流程
}

# 直接使用 .NET Process 启动外部原生命令：
#   1. 彻底避免 PowerShell 5.1 将正常 stderr（如 docker 进度行）包装为 NativeCommandError 污染 install.log；
#   2. 严格按真实 ExitCode 判定，不受 $ErrorActionPreference="Stop" 干扰；
#   3. 统一以 UTF-8 读取 stdout / stderr，避免中文乱码。
function Invoke-ProcessCapture {
    param(
        [Parameter(Mandatory=$true)][string]$FileName,
        [Parameter(Mandatory=$true)][string]$Arguments,
        [switch]$EchoStdOut
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = $Arguments
    $psi.WorkingDirectory = $PSScriptRoot
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardOutputEncoding = $utf8
    $psi.StandardErrorEncoding  = $utf8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $rc = $proc.ExitCode
    $proc.Dispose()

    if ($EchoStdOut -and $stdout) {
        Write-Host $stdout.TrimEnd()
    }
    $combined = @($stdout, $stderr) | Where-Object { $_ -and $_.Trim() -ne "" }
    return [pscustomobject]@{
        ExitCode = $rc
        StdOut   = $stdout
        StdErr   = $stderr
        Output   = ($combined -join "`n")
    }
}

# 通过纯 ASCII Base64 将多行 shell 脚本传入容器执行：
#   彻底杜绝 Windows PowerShell 5.1 向 docker.exe 传参时剥离内层双引号导致 sh -c 截断报错。
function Invoke-ContainerScript {
    param(
        [Parameter(Mandatory=$true)][string]$Script,
        [switch]$EchoStdOut
    )
    $lf = $Script.Replace("`r`n", "`n")
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($lf))
    $argsStr = "compose run -T --rm --no-deps jimi-agent-pro sh -c `"printf %s $b64 | base64 -d | sh`""
    return Invoke-ProcessCapture -FileName "docker" -Arguments $argsStr -EchoStdOut:$EchoStdOut
}

# 执行需要实时回显进度的 docker compose 命令（如 pull / build / up），防止 stderr 进度触发 NativeCommandError
function Invoke-DockerStream {
    param([Parameter(Mandatory=$true)][string[]]$DockerArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $global:LASTEXITCODE = 0
        & docker @DockerArgs
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
}

# 使用纯 .NET HttpWebRequest 探测网关 HTTP 就绪，避免 Invoke-WebRequest 在 Start-Transcript 中写入 TerminatingError 噪音
function Test-GatewayHttpReady {
    param([string]$Url = "http://127.0.0.1:18789/", [int]$TimeoutMs = 2000)
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = "GET"
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.AllowAutoRedirect = $false
        $resp = $req.GetResponse()
        try {
            $code = [int]$resp.StatusCode
            return ($code -in 200, 301, 302, 401, 403)
        } finally {
            $resp.Close()
        }
    } catch [System.Net.WebException] {
        if ($_.Exception.Response) {
            try {
                $code = [int]$_.Exception.Response.StatusCode
                return ($code -in 200, 301, 302, 401, 403)
            } finally {
                $_.Exception.Response.Close()
            }
        }
        return $false
    } catch {
        return $false
    }
}

function Get-EnvValue([string]$Name) {
    if (-not (Test-Path .env)) { return "" }
    $line = Get-Content .env -Encoding UTF8 | Where-Object { $_ -match "^$Name=" } | Select-Object -First 1
    if ($line) {
        $val = ($line -replace "^$Name=", "") -replace "\s+#.*$", ""
        return $val.Trim().Trim('"').Trim("'")
    }
    return ""
}

function Write-EnvUtf8NoBom([string[]]$Lines) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $path = Join-Path $PSScriptRoot ".env"
    [System.IO.File]::WriteAllText($path, ($Lines -join "`n") + "`n", $utf8NoBom)
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p  = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Add-LineIdempotent([string]$FilePath, [string]$KeyLine) {
    $dir = Split-Path -Parent $FilePath
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    $trimmed = $KeyLine.Trim()
    $existing = @()
    if (Test-Path $FilePath) {
        $existing = @(Get-Content $FilePath -Encoding UTF8 | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    }
    if ($existing -contains $trimmed) {
        return "EXISTS"
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $newLines = @($existing) + @($trimmed)
    [System.IO.File]::WriteAllText($FilePath, ($newLines -join "`r`n") + "`r`n", $utf8NoBom)
    return "ADDED"
}

function Setup-HostSsh([string]$PubKeyPath) {
    if (-not (Test-Path $PubKeyPath)) {
        Write-Host "[SSH] 未找到公钥文件：$PubKeyPath"
        return "MISSING_PUBKEY"
    }
    $pubKey = (Get-Content $PubKeyPath -Encoding UTF8 -Raw).Trim()
    if (-not $pubKey) {
        Write-Host "[SSH] 公钥文件为空：$PubKeyPath"
        return "EMPTY_PUBKEY"
    }

    # 1. 检测 OpenSSH Server (sshd)
    $sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $sshd) {
        Write-Host "[SSH] 未检测到 Windows OpenSSH 服务器 (sshd)。"
        if (Test-IsAdmin) {
            Write-Host "[SSH] 正在尝试安装并启动 OpenSSH Server（需要联网）..."
            try {
                Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 | Out-Null
                Set-Service -Name sshd -StartupType Automatic
                Start-Service -Name sshd
                $sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
            } catch {
                Write-Host "[SSH] 自动安装 OpenSSH Server 失败：$($_.Exception.Message)"
                Write-Host "[SSH] 请在 Windows「设置 → 系统 → 可选功能」安装 OpenSSH 服务器，然后重跑 .\run.bat --setup-ssh"
                return "SSHD_INSTALL_FAILED"
            }
        } else {
            Write-Host "[SSH] 请以「管理员身份」运行 PowerShell，执行："
            Write-Host "      Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0"
            Write-Host "      Set-Service -Name sshd -StartupType Automatic; Start-Service sshd"
            Write-Host "      然后再次执行 .\run.bat --setup-ssh"
            return "NEED_ADMIN_FOR_SSHD"
        }
    } elseif ($sshd.Status -ne "Running") {
        if (Test-IsAdmin) {
            Set-Service -Name sshd -StartupType Automatic -ErrorAction SilentlyContinue
            Start-Service -Name sshd -ErrorAction SilentlyContinue
            $sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
        }
        if (-not $sshd -or $sshd.Status -ne "Running") {
            Write-Host "[SSH] sshd 服务未运行，请以管理员身份执行：Start-Service sshd"
            return "SSHD_NOT_RUNNING"
        }
    }

    # 2. 区分管理员账号与普通账号写入对应 authorized_keys（幂等去重并显式汇报 EXISTS / ADDED）
    $isAdmin = Test-IsAdmin
    $inAdminGroup = $false
    try {
        $who = Invoke-ProcessCapture -FileName "whoami" -Arguments "/groups"
        if ($who.Output -match "S-1-5-32-544") { $inAdminGroup = $true }
    } catch {}

    $keyState = "UNKNOWN"
    if ($inAdminGroup) {
        $authFile = "C:\ProgramData\ssh\administrators_authorized_keys"
        if (-not $isAdmin) {
            Write-Host "[SSH] 当前账号属于 Administrators 组，Windows sshd 会读取："
            Write-Host "      $authFile"
            Write-Host "[SSH] 请右键「以管理员身份运行」终端并执行：.\run.bat --setup-ssh"
            return "NEED_ADMIN_FOR_AUTH_FILE"
        }
        $keyState = Add-LineIdempotent -FilePath $authFile -KeyLine $pubKey
        if ($keyState -eq "EXISTS") {
            Write-Host "[SSH] 管理员公钥文件 $authFile 状态：EXISTS（公钥已存在，未重复追加，幂等跳过）"
        } else {
            Write-Host "[SSH] 管理员公钥文件 $authFile 状态：ADDED（已新增写入公钥）"
        }
        Invoke-ProcessCapture -FileName "icacls" -Arguments "`"$authFile`" /inheritance:r /grant `"SYSTEM:(F)`" /grant `"Administrators:(F)`"" | Out-Null
    } else {
        $authFile = Join-Path $env:USERPROFILE ".ssh\authorized_keys"
        $keyState = Add-LineIdempotent -FilePath $authFile -KeyLine $pubKey
        if ($keyState -eq "EXISTS") {
            Write-Host "[SSH] 用户公钥文件 $authFile 状态：EXISTS（公钥已存在，未重复追加，幂等跳过）"
        } else {
            Write-Host "[SSH] 用户公钥文件 $authFile 状态：ADDED（已新增写入公钥）"
        }
    }

    # 3. 容器内实测免密 SSH 到宿主机
    Write-Host "[SSH] 正在验证容器 → 宿主机免密连接 ($env:USERNAME@host.docker.internal)..."
    $targetHost = "$($env:USERNAME)@host.docker.internal"
    $probe = Invoke-ProcessCapture -FileName "docker" -Arguments "compose exec -T jimi-agent-pro ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=6 `"$targetHost`" hostname"
    if ($probe.ExitCode -eq 0) {
        $hostResp = $probe.StdOut.Trim()
        Write-Host "[SSH] ✅ 验证通过！宿主机响应：$hostResp（公钥状态：$keyState）"
        return "OK (key=$keyState, host=$hostResp)"
    } else {
        Write-Host "[SSH] ⚠️ 验证未通过（exit=$($probe.ExitCode)，key=$keyState）：$($probe.Output.Trim())"
        Write-Host "[SSH] 请检查 Windows 防火墙是否放行 22 端口，并确认 sshd 服务已启动。"
        return "VERIFY_FAILED (key=$keyState)"
    }
}

$SummaryStatus = "FAILED"
$ModelSummary  = "未检查"
$SshSummary    = "未检查"
$ExitCode      = 1

try {
    # --- 首次运行自动初始化 .env 并生成独立网关令牌 ---
    if (-not (Test-Path .env)) {
        Copy-Item .env.example .env
        $bytes = New-Object byte[] 24
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $token = -join ($bytes | ForEach-Object { $_.ToString("x2") })
        $lines = (Get-Content .env -Encoding UTF8) -replace "^OPENCLAW_GATEWAY_TOKEN=.*", "OPENCLAW_GATEWAY_TOKEN=$token"
        Write-EnvUtf8NoBom $lines
        Write-Host "✅ 已生成 .env 并自动填入本机独立随机 OPENCLAW_GATEWAY_TOKEN。"
        Write-Host "下一步：请用记事本打开 .env，填入至少一个模型 API Key："
        Write-Host "  - GEMINI_API_KEY=...    （推荐）"
        Write-Host "  - DEEPSEEK_API_KEY=...  （国内直连）"
        Write-Host "  - OPENROUTER_API_KEY=...（可选）"
        Write-Host "保存后，再次双击 run.bat 即可自动完成初始化与启动。"
        $SummaryStatus = "INIT_ENV_ONLY"
        $ExitCode = 1
        return
    }

    # --- 参数解析（--build / --setup-ssh / 版本号自由组合）---
    $ForceBuild = $false
    $SetupSsh   = $false
    $NewVer     = ""
    foreach ($arg in $args) {
        if ($arg -match "^202[0-9]\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)?$") { $NewVer = $arg }
        elseif ($arg -eq "--build" -or $arg -eq "-b") { $ForceBuild = $true }
        elseif ($arg -eq "--setup-ssh") { $SetupSsh = $true }
        else {
            Write-Host "未知参数：$arg"
            Write-Host "用法：.\run.bat [--build] [--setup-ssh] [2026.12.23]"
            $ExitCode = 1
            return
        }
    }
    if ($NewVer) {
        $content = @(Get-Content .env -Encoding UTF8)
        if ($content -match "^IMAGE_TAG=") {
            $content = $content -replace "^IMAGE_TAG=.*", "IMAGE_TAG=$NewVer"
        } else {
            $content += "IMAGE_TAG=$NewVer"
        }
        Write-EnvUtf8NoBom $content
        Write-Host "已切换版本到 $NewVer（.env IMAGE_TAG）"
    }

    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Write-Host "❌ 未检测到 Docker，请先安装并启动 Docker Desktop。"
        $ExitCode = 1
        return
    }
    $infoRes = Invoke-ProcessCapture -FileName "docker" -Arguments "info"
    if ($infoRes.ExitCode -ne 0) {
        Write-Host "❌ Docker 未运行，请先启动 Docker Desktop，待任务栏鲸鱼图标稳定后重试。"
        $ExitCode = 1
        return
    }

    # compose 里 ${HOME} / ${USER} 在 Windows 上默认不存在，显式补齐
    $env:HOME = $env:USERPROFILE
    $env:USER = $env:USERNAME

    # --- 预建持久化目录 ---
    foreach ($d in ".openclaw\agy\gemini", ".openclaw\agy\config", ".openclaw\agy\local",
                   ".openclaw\ssh", "Materials", "bin", "skills") {
        New-Item -ItemType Directory -Force $d | Out-Null
    }

    $Tag = Get-EnvValue "IMAGE_TAG"
    if (-not $Tag) { Write-Host "❌ .env 缺少 IMAGE_TAG"; $ExitCode = 1; return }
    $env:IMAGE_TAG = $Tag
    $Repo = Get-EnvValue "IMAGE_REPO"
    if (-not $Repo) { $Repo = "jimi-agent-pro" }
    $env:IMAGE_REPO = $Repo

    # --- 拉取 / 本地构建 / 检查本地镜像（仅按 ExitCode 判定，不因 stderr 误崩）---
    if ($ForceBuild) {
        $imgRc = Invoke-DockerStream -DockerArgs @("compose", "build")
    } elseif ($Repo -match "/") {
        Write-Host "正在拉取镜像 ${Repo}:${Tag} ..."
        $imgRc = Invoke-DockerStream -DockerArgs @("compose", "pull")
    } else {
        $inspectRes = Invoke-ProcessCapture -FileName "docker" -Arguments "image inspect `"${Repo}:${Tag}`""
        if ($inspectRes.ExitCode -eq 0) {
            $imgRc = 0
        } else {
            Write-Host "❌ 未配置远程 IMAGE_REPO 且本地不存在镜像 ${Repo}:${Tag}。"
            Write-Host "客户使用：请在 .env 中填写阿里云 ACR 地址 IMAGE_REPO 后重试；本地构建：.\run.bat --build"
            $SummaryStatus = "MISSING_IMAGE"
            $ExitCode = 1
            return
        }
    }
    if ($imgRc -ne 0) {
        Write-Host "❌ 镜像准备失败，请查看网络或执行：docker compose logs -f"
        $ExitCode = 1
        return
    }

    # --- 初始化容器 SSH 命名卷（jimi-ssh，原生 0700/0600，Base64 无引号透传防 PS5.1 截断）---
    $sshInitScript = @'
set -e
mkdir -p /root/.ssh /root/.openclaw/ssh
chmod 700 /root/.ssh
if [ ! -f /root/.ssh/id_ed25519 ] && [ ! -f /root/.ssh/id_rsa ]; then
  if [ -f /root/.openclaw/ssh/id_ed25519 ]; then
    cp /root/.openclaw/ssh/id_ed25519 /root/.ssh/id_ed25519
    [ -f /root/.openclaw/ssh/id_ed25519.pub ] && cp /root/.openclaw/ssh/id_ed25519.pub /root/.ssh/id_ed25519.pub
    chmod 600 /root/.ssh/id_ed25519
    [ -f /root/.ssh/id_ed25519.pub ] && chmod 644 /root/.ssh/id_ed25519.pub
    echo SSH_MIGRATED
  else
    ssh-keygen -t ed25519 -N "" -C "jimi-pro-container" -f /root/.ssh/id_ed25519 >/dev/null
    chmod 600 /root/.ssh/id_ed25519
    chmod 644 /root/.ssh/id_ed25519.pub
    cp /root/.ssh/id_ed25519.pub /root/.openclaw/ssh/id_ed25519.pub
    echo SSH_CREATED
  fi
else
  chmod 600 /root/.ssh/id_ed25519 2>/dev/null || true
  [ -f /root/.ssh/id_ed25519.pub ] && cp /root/.ssh/id_ed25519.pub /root/.openclaw/ssh/id_ed25519.pub
  echo SSH_OK
fi
'@
    $sshInit = Invoke-ContainerScript -Script $sshInitScript
    if ($sshInit.ExitCode -ne 0) {
        Write-Host "⚠️ 容器 SSH 密钥卷初始化出现警告（exit=$($sshInit.ExitCode)）：$($sshInit.Output)"
    }

    # --- 首次空目录原生初始化 openclaw.json（Base64 无引号透传防 PS5.1 截断）---
    $cfg = ".openclaw\openclaw.json"
    if (-not (Test-Path $cfg) -or (Get-Item $cfg).Length -eq 0) {
        Write-Host "首次启动：正在初始化 .openclaw/openclaw.json（自动绑定模型、持久化日志与本地模型目录）..."
        $initScript = @'
set -e
mkdir -p /var/log/openclaw
chmod 700 /var/log/openclaw
if [ -n "${GEMINI_API_KEY:-}" ]; then
  echo "[INIT] 检测到 GEMINI_API_KEY，调用原生 onboard 绑定默认 Gemini 模型..."
  node /app/openclaw.mjs onboard --non-interactive --accept-risk \
    --auth-choice gemini-api-key --gemini-api-key "$GEMINI_API_KEY" \
    --gateway-bind lan --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
    --skip-channels --skip-skills --skip-daemon --skip-health --skip-ui
elif [ -n "${DEEPSEEK_API_KEY:-}" ]; then
  echo "[INIT] 检测到 DEEPSEEK_API_KEY，调用原生 onboard 绑定默认 DeepSeek 模型..."
  node /app/openclaw.mjs onboard --non-interactive --accept-risk \
    --auth-choice deepseek-api-key --deepseek-api-key "$DEEPSEEK_API_KEY" \
    --gateway-bind lan --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
    --skip-channels --skip-skills --skip-daemon --skip-health --skip-ui
elif [ -n "${OPENROUTER_API_KEY:-}" ]; then
  echo "[INIT] 检测到 OPENROUTER_API_KEY，调用原生 onboard 绑定默认 OpenRouter 模型..."
  node /app/openclaw.mjs onboard --non-interactive --accept-risk \
    --auth-choice openrouter-api-key --openrouter-api-key "$OPENROUTER_API_KEY" \
    --gateway-bind lan --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
    --skip-channels --skip-skills --skip-daemon --skip-health --skip-ui
else
  echo "[INIT] 未在 .env 检测到模型 Key，调用原生 setup --baseline 生成基线配置..."
  node /app/openclaw.mjs setup --baseline
fi
node /app/openclaw.mjs config set logging.file /var/log/openclaw/openclaw.log >/dev/null
node /app/openclaw.mjs config set models.catalogRefresh.enabled false >/dev/null
'@
        $initRes = Invoke-ContainerScript -Script $initScript -EchoStdOut
        if ($initRes.ExitCode -ne 0 -or -not (Test-Path $cfg) -or (Get-Item $cfg).Length -eq 0) {
            Write-Host "❌ 首次初始化失败（exit=$($initRes.ExitCode)），未能生成 .openclaw/openclaw.json："
            if ($initRes.StdErr) { Write-Host $initRes.StdErr.Trim() }
            Write-Host "请查看上方输出或 $LogPath"
            $ExitCode = 1
            return
        }
    } else {
        # 已有配置不覆盖用户设置，仅确保安全日志卷目录存在且未设置 logging.file 时补齐
        $logFixScript = @'
mkdir -p /var/log/openclaw
chmod 700 /var/log/openclaw
CUR=$(node /app/openclaw.mjs config get logging.file 2>/dev/null || true)
if [ -z "$CUR" ] || [ "$CUR" = "undefined" ] || [ "$CUR" = "null" ]; then
  node /app/openclaw.mjs config set logging.file /var/log/openclaw/openclaw.log >/dev/null 2>&1 || true
fi
'@
        Invoke-ContainerScript -Script $logFixScript | Out-Null
    }

    $upRc = Invoke-DockerStream -DockerArgs @("compose", "up", "-d", "--no-build")
    if ($upRc -ne 0) {
        Write-Host "❌ 启动失败，请查看日志：docker compose logs -f"
        $ExitCode = 1
        return
    }

    Write-Host "正在等待网关就绪 (http://127.0.0.1:18789)..."
    $Ready = $false
    foreach ($i in 1..60) {
        if (Test-GatewayHttpReady -Url "http://127.0.0.1:18789/" -TimeoutMs 2000) {
            $Ready = $true
            break
        }
        $stRes = Invoke-ProcessCapture -FileName "docker" -Arguments "inspect --format `"{{.State.Status}}`" jimi-agent-pro"
        $rcRes = Invoke-ProcessCapture -FileName "docker" -Arguments "inspect --format `"{{.RestartCount}}`" jimi-agent-pro"
        $status = $stRes.StdOut.Trim()
        $restarts = 0
        if ($rcRes.StdOut.Trim() -match "^\d+$") { $restarts = [int]$rcRes.StdOut.Trim() }
        if ($status -eq "exited" -or $status -eq "dead" -or ($status -eq "restarting" -and $restarts -ge 2)) {
            Write-Host "❌ 容器异常（status=$status, restarts=$restarts），最近日志："
            Invoke-DockerStream -DockerArgs @("compose", "logs", "--tail", "40") | Out-Null
            $ExitCode = 1
            return
        }
        if (($i % 5) -eq 0) {
            Write-Host "  ...等待网关启动中（已等待 $($i * 2)s）"
        }
        Start-Sleep 2
    }
    if (-not $Ready) {
        Write-Host "❌ 等待网关就绪超时，请查看日志：docker compose logs -f"
        $ExitCode = 1
        return
    }
    Write-Host "✅ 网关已就绪：http://localhost:18789"

    # --- 检查默认模型是否已配置 ---
    $mRes = Invoke-ProcessCapture -FileName "docker" -Arguments "compose exec -T jimi-agent-pro node /app/openclaw.mjs config get agents.defaults.model.primary"
    $primaryModel = ($mRes.StdOut -split "`n" | Where-Object { $_ -and $_ -notmatch "OpenClaw " -and $_ -notmatch "^[│◇]" } | Select-Object -Last 1)
    if ($primaryModel) { $primaryModel = $primaryModel.Trim().Trim('"') }
    if ($primaryModel -and $primaryModel -ne "undefined" -and $primaryModel -ne "null") {
        $ModelSummary = "已配置默认模型：$primaryModel"
    } else {
        $ModelSummary = "⚠️ 尚未配置默认模型（请编辑 .env 填入 GEMINI_API_KEY / DEEPSEEK_API_KEY 后删除 .openclaw/openclaw.json 重跑，或执行：docker compose exec jimi-agent-pro openclaw onboard）"
    }

    # --- 检查 / 引导配置容器 SSH 控制宿主机（--setup-ssh 优先执行，重跑显式输出 EXISTS 幂等状态）---
    $pub = Join-Path $PSScriptRoot ".openclaw\ssh\id_ed25519.pub"
    if ($SetupSsh) {
        $res = Setup-HostSsh -PubKeyPath $pub
        $SshSummary = "引导结果：$res"
    } else {
        $targetHost = "$($env:USERNAME)@host.docker.internal"
        $sshProbe = Invoke-ProcessCapture -FileName "docker" -Arguments "compose exec -T jimi-agent-pro ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=4 `"$targetHost`" hostname"
        if ($sshProbe.ExitCode -eq 0) {
            $SshSummary = "✅ 容器 → 宿主机免密 SSH 已通 ($($sshProbe.StdOut.Trim()))"
        } else {
            $SshSummary = "未授权（如需容器 SSH 控宿主机，请以管理员身份执行：.\run.bat --setup-ssh）"
        }
    }

    $SummaryStatus = "OK"
    $ExitCode = 0
}
finally {
    Write-Host ""
    Write-Host "=================================================================="
    Write-Host "吉米·智驱 v1 运行摘要"
    Write-Host "------------------------------------------------------------------"
    Write-Host "运行状态   : $SummaryStatus"
    Write-Host "镜像版本   : $($env:IMAGE_REPO):$($env:IMAGE_TAG)"
    Write-Host "访问地址   : http://localhost:18789"
    Write-Host "网关令牌   : $(Join-Path $PSScriptRoot '.env') (OPENCLAW_GATEWAY_TOKEN)"
    Write-Host "模型状态   : $ModelSummary"
    Write-Host "持久化日志 : /var/log/openclaw/openclaw.log (Docker 卷 jimi-logs)"
    Write-Host "宿主机 SSH : $SshSummary"
    Write-Host "安装日志   : $LogPath"
    Write-Host "=================================================================="
    if ($TranscriptStarted) {
        try { Stop-Transcript | Out-Null } catch {}
    }
}

exit $ExitCode
