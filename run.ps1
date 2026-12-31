# 吉米·智驱 v1 — Windows 拉取 / 构建 / 启动（唯一入口：双击 run.bat 或执行 .\run.bat）
#   .\run.bat                  默认（客户模式）：拉取阿里云 ACR 镜像并启动
#   .\run.bat --build          本地构建模式
#   .\run.bat --setup-ssh      引导配置 Windows OpenSSH 服务器并验证容器免密控宿主机（幂等可重跑）
#   .\run.bat --setup-sidebar  自动放行侧栏扩展来源并批准待配对的 OpenClaw Sidebar（幂等可重跑）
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

# 使用纯 .NET HttpWebRequest 探测网关 HTTP 就绪，避免在 Start-Transcript 中写入 TerminatingError 噪音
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


function Get-EnvKeysFingerprint {
    $orKey = Get-EnvValue "OPENROUTER_API_KEY"
    $dsKey = Get-EnvValue "DEEPSEEK_API_KEY"
    $gmKey = Get-EnvValue "GEMINI_API_KEY"
    $payload = "OPENROUTER_API_KEY=$orKey`nDEEPSEEK_API_KEY=$dsKey`nGEMINI_API_KEY=$gmKey`n"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($bytes)
        return (-join ($hash | ForEach-Object { $_.ToString("x2") }))
    } finally {
        $sha.Dispose()
    }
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
$KeySyncSummary = "未检查"
$SshSummary    = "未检查"
$SidebarSummary = "已自动放行来源（加载 openclaw-sidebar 填令牌后可跑 .\run.bat --setup-sidebar 自动批准配对）"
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
    $SetupSsh     = $false
    $SetupSidebar = $false
    $NewVer     = ""
    foreach ($arg in $args) {
        if ($arg -match "^202[0-9]\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)?$") { $NewVer = $arg }
        elseif ($arg -eq "--build" -or $arg -eq "-b") { $ForceBuild = $true }
        elseif ($arg -eq "--setup-ssh") { $SetupSsh = $true }
        elseif ($arg -eq "--setup-sidebar") { $SetupSidebar = $true }
        else {
            Write-Host "未知参数：$arg"
            Write-Host "用法：.\run.bat [--build] [--setup-ssh] [--setup-sidebar] [2026.12.23]"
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

    # --- 统一初始化与 .env Key 真源同步（运行中 Key 未变走无锁快路径；需同步时先平滑停容器释放 gateway.state.lock）---
    $cfg = ".openclaw\openclaw.json"
    $fpFile = ".openclaw\.env-keys.sha256"
    $curContainerStatus = (Invoke-ProcessCapture -FileName "docker" -Arguments "inspect --format `"{{.State.Status}}`" jimi-agent-pro").StdOut.Trim()
    $curKeyFp = Get-EnvKeysFingerprint
    $oldKeyFp = ""
    if (Test-Path $fpFile) { $oldKeyFp = (Get-Content $fpFile -Encoding UTF8 -Raw).Trim() }
    $needSync = $true
    $cfgHasChatComp = (Test-Path $cfg) -and ((Get-Content $cfg -Encoding UTF8 -Raw) -match '"chatCompletions"')
    $cfgHasBrowser = (Test-Path $cfg) -and ((Get-Content $cfg -Encoding UTF8 -Raw) -match '"defaultProfile"')
    $agentsMdHost = ".openclaw\workspace\AGENTS.md"
    $agentsHasProto = (Test-Path $agentsMdHost) -and ((Get-Content $agentsMdHost -Encoding UTF8 -Raw) -match 'BEGIN_OPENCLAW_BROWSER_PROTOCOL')
    if ($curContainerStatus -eq "running" -and $cfgHasChatComp -and $cfgHasBrowser -and $agentsHasProto -and (Get-Item $cfg).Length -gt 0 -and -not $ForceBuild -and -not $NewVer -and $oldKeyFp -and ($curKeyFp -eq $oldKeyFp)) {
        $needSync = $false
        $KeySyncSummary = "未变（容器运行中，.env env 引用已生效，无锁冲突）"
        Write-Host "网关运行中且 .env Key 指纹未变，跳过离线同步（零停机、无锁冲突）。"
    }
    if ($needSync) {
        if ($curContainerStatus -eq "running") {
            Write-Host "检测到配置/.env Key 变更，先平滑停止运行中的网关以释放 gateway.state.lock..."
            Invoke-ProcessCapture -FileName "docker" -Arguments "compose stop jimi-agent-pro" | Out-Null
        }
        Write-Host "正在同步 .env 模型 Key（env 引用真源）与持久化日志配置..."
    $syncKeysScript = @'
set -e
mkdir -p /var/log/openclaw
chmod 700 /var/log/openclaw
python3 - <<'PYEOF'
import hashlib, json, os, subprocess, sys

CFG = "/root/.openclaw/openclaw.json"
FP_FILE = "/root/.openclaw/.env-keys.sha256"
# Priority order: Gemini > DeepSeek > OpenRouter (onboard in reverse so highest priority becomes default primary when unset)
PROVIDERS = [
    ("openrouter", "OPENROUTER_API_KEY", "openrouter-api-key"),
    ("deepseek",   "DEEPSEEK_API_KEY",   "deepseek-api-key"),
    ("google",     "GEMINI_API_KEY",     "gemini-api-key"),
]

def run_cli(args, check=False):
    return subprocess.run(["node", "/app/openclaw.mjs"] + args, capture_output=True, text=True, check=check)

def get_cfg(key):
    p = run_cli(["config", "get", key])
    if p.returncode != 0:
        return ""
    lines = [l.strip().strip('"') for l in p.stdout.splitlines() if l.strip() and not l.startswith(("OpenClaw ", "│", "◇"))]
    val = lines[-1] if lines else ""
    return "" if val in ("undefined", "null") else val

def onboard_ref(choice):
    p = run_cli([
        "onboard", "--non-interactive", "--accept-risk",
        "--secret-input-mode", "ref", "--auth-choice", choice,
        "--gateway-bind", "lan", "--gateway-auth", "token",
        "--gateway-token-ref-env", "OPENCLAW_GATEWAY_TOKEN",
        "--skip-channels", "--skip-skills", "--skip-daemon", "--skip-health", "--skip-ui",
    ])
    if p.returncode != 0:
        sys.stderr.write(p.stderr or p.stdout)
        sys.exit(p.returncode)

def get_models_status():
    p = run_cli(["models", "status", "--json"])
    if p.returncode != 0:
        sys.stderr.write(p.stderr or p.stdout or "models status --json failed\n")
        sys.exit(p.returncode)
    idx = p.stdout.find("{")
    if idx == -1:
        return {}
    return json.loads(p.stdout[idx:])

filled = [(prov, var, choice) for (prov, var, choice) in PROVIDERS if os.environ.get(var, "").strip()]
# Compute secret-free SHA256 fingerprint of the 3 .env keys
h = hashlib.sha256()
for _, var, _ in PROVIDERS:
    h.update(f"{var}={os.environ.get(var, '').strip()}\n".encode("utf-8"))
cur_fp = h.hexdigest()
old_fp = ""
if os.path.exists(FP_FILE):
    try:
        old_fp = open(FP_FILE, "r", encoding="utf-8").read().strip()
    except Exception:
        pass

fresh = (not os.path.exists(CFG)) or (os.path.getsize(CFG) == 0)
changed_providers = []

if fresh:
    if filled:
        for prov, var, choice in filled:
            print(f"[INIT] 检测到 {var}，以原生 env 引用模式绑定 {prov}...")
            onboard_ref(choice)
            changed_providers.append(prov)
        # Fresh DeepSeek default model -> deepseek/deepseek-flash (vision-capable, ~3-4x lower cost; Pro kept optional)
        if get_cfg("agents.defaults.model.primary") == "deepseek/deepseek-v4-pro":
            run_cli(["models", "set", "deepseek/deepseek-flash"])
            print("[INIT] 默认模型已设为 deepseek/deepseek-flash（deepseek/deepseek-v4-pro 保留可选）")
    else:
        print("[INIT] 未在 .env 检测到模型 Key，调用原生 setup --baseline 生成基线配置...")
        p = run_cli(["setup", "--baseline"])
        if p.returncode != 0:
            sys.stderr.write(p.stderr or p.stdout)
            sys.exit(p.returncode)
    run_cli(["config", "set", "logging.file", "/var/log/openclaw/openclaw.log"])
    run_cli(["config", "set", "models.catalogRefresh.enabled", "false"])
else:
    # Existing openclaw.json: ensure safe logging.file if unset
    if not get_cfg("logging.file"):
        run_cli(["config", "set", "logging.file", "/var/log/openclaw/openclaw.log"])
    orig_primary = get_cfg("agents.defaults.model.primary")
    st = get_models_status()
    prov_map = {p.get("provider"): p for p in st.get("auth", {}).get("providers", [])}

    for prov, var, choice in filled:
        pinfo = prov_map.get(prov, {})
        labels = pinfo.get("profiles", {}).get("labels", []) or []
        plaintext_ids = [lbl.split("=", 1)[0] for lbl in labels if "ref(env:" not in lbl and "=" in lbl]
        has_env_ref = any("ref(env:" in lbl for lbl in labels)

        eff_kind = pinfo.get("effective", {}).get("kind", "")
        # 1. Remove any stale plaintext profiles (e.g. from r4): OpenClaw immediately falls back to live env:<VAR>
        if plaintext_ids:
            for pid in plaintext_ids:
                print(f"[KEY-SYNC] 移除旧明文档案 {pid}，恢复 .env 实时真源 (env:{var})...")
                run_cli(["models", "auth", "logout", pid, "--yes"])
            changed_providers.append(prov)
        # 2. Bind newly added key when primary was unset, or deepseek provider plugin not yet enabled
        ds_plugin_enabled = False
        if prov == "deepseek":
            try:
                cfg_obj = json.load(open(CFG, "r", encoding="utf-8"))
                ds_plugin_enabled = bool(cfg_obj.get("plugins", {}).get("entries", {}).get("deepseek", {}).get("enabled"))
            except Exception:
                ds_plugin_enabled = False
        if not plaintext_ids and not has_env_ref and eff_kind != "env" and (not orig_primary or (prov == "deepseek" and not ds_plugin_enabled)):
            print(f"[KEY-SYNC] 检测到新增 {var}，以原生 env 引用模式绑定 {prov}...")
            onboard_ref(choice)
            changed_providers.append(prov)

    # Preserve user's existing primary model if it was already configured before syncing;
    # only when orig_primary was unset (first-time key fill after baseline) default DeepSeek to deepseek/deepseek-flash
    if orig_primary and changed_providers:
        new_primary = get_cfg("agents.defaults.model.primary")
        if new_primary != orig_primary:
            run_cli(["config", "set", "agents.defaults.model.primary", orig_primary])
    elif not orig_primary and changed_providers:
        if get_cfg("agents.defaults.model.primary") == "deepseek/deepseek-v4-pro":
            run_cli(["models", "set", "deepseek/deepseek-flash"])
            print("[KEY-SYNC] 默认模型已设为 deepseek/deepseek-flash（deepseek/deepseek-v4-pro 保留可选）")

# Ensure Sidebar extension origin is allowed in gateway.controlUi.allowedOrigins (idempotent, preserves existing origins)
REQUIRED_ORIGINS = [
    "http://localhost:18789",
    "http://127.0.0.1:18789",
    "chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce",
]
try:
    cur_origins = []
    p_ao = run_cli(["config", "get", "gateway.controlUi.allowedOrigins", "--json"])
    if p_ao.returncode == 0:
        idx_a = p_ao.stdout.find("[")
        if idx_a != -1:
            parsed = json.loads(p_ao.stdout[idx_a:])
            if isinstance(parsed, list):
                cur_origins = [str(x) for x in parsed if isinstance(x, str)]
    merged_origins = list(cur_origins)
    for o in REQUIRED_ORIGINS:
        if o not in merged_origins:
            merged_origins.append(o)
    if merged_origins != cur_origins:
        run_cli(["config", "set", "gateway.controlUi.allowedOrigins", json.dumps(merged_origins), "--strict-json"])
        print("[SIDEBAR] 已自动放行扩展来源：chrome-extension://dihoglbmnfbhcdkpeldbhdaidcoigjce")
except Exception as ex:
    print(f"[SIDEBAR] allowedOrigins 同步跳过（非致命）：{ex}")

# Ensure chatCompletions HTTP endpoint is enabled for Sidebar POST /v1/chat/completions (idempotent)
try:
    if get_cfg("gateway.http.endpoints.chatCompletions.enabled") != "true":
        run_cli(["config", "set", "gateway.http.endpoints.chatCompletions.enabled", "true"])
        print("[SIDEBAR] 已自动启用 chatCompletions 接口（gateway.http.endpoints.chatCompletions.enabled=true）")
except Exception as ex:
    print(f"[SIDEBAR] chatCompletions 启用跳过（非致命）：{ex}")

# Ensure Docker browser defaults: official Chrome extension relay (profile="chrome") + Fake-IP SSRF safe (idempotent, never overwrites custom profile)
try:
    if not get_cfg("browser.enabled"):
        run_cli(["config", "set", "browser.enabled", "true"])
    if not get_cfg("browser.defaultProfile"):
        run_cli(["config", "set", "browser.defaultProfile", "chrome"])
        print("[BROWSER] 已设置默认浏览器配置 browser.defaultProfile=chrome（官方 OpenClaw Browser 扩展直连 18789）")
    if not get_cfg("browser.ssrfPolicy.allowRfc2544BenchmarkRange"):
        run_cli(["config", "set", "browser.ssrfPolicy.allowRfc2544BenchmarkRange", "true"])
    if not get_cfg("browser.extensionRelay.allowLegacyAuth"):
        run_cli(["config", "set", "browser.extensionRelay.allowLegacyAuth", "false"])
except Exception as ex:
    print(f"[BROWSER] browser 默认配置同步跳过（非致命）：{ex}")

# Seed browser control protocol into workspace AGENTS.md (idempotent, never duplicates on rerun)
AGENTS_MD = "/root/.openclaw/workspace/AGENTS.md"
PROTO_BEGIN = "<!-- BEGIN_OPENCLAW_BROWSER_PROTOCOL -->"
BROWSER_PROTO = """<!-- BEGIN_OPENCLAW_BROWSER_PROTOCOL -->
## 🌐 浏览器操控协议（OpenClaw Sidebar / 官方 Browser 扩展）

当收到网页/浏览器操作任务（或消息含 `[当前标签页：...]` 上下文）时，按以下规则执行（规则常驻系统侧，不在聊天记录中重复粘贴）：

1. **工具路由**：使用 `browser` 工具 `profile="chrome"` 经官方 OpenClaw Browser 扩展操作已共享标签页（不用容器托管浏览器，不凭记忆答页面）；无可用共享标签页时直说官方扩展未连通。`computer` 工具仅在 `browser` 的 `snapshot` + `screenshot` 都拿不到目标时兜底使用，且只限 Chrome 窗口，不操作其他 App。
2. **感知协议（混合打法，严格按顺序）**：第一步必须 `snapshot` 读取页面结构，禁止先 `screenshot`。`snapshot` 有目标元素引用就用引用动作；仅当 `snapshot` 缺内容（iframe 聊天窗、canvas、布局/图片验证码等视觉信息）时才 `screenshot` 看图，截图后能用引用动作仍优先用引用，坐标点击是最后手段。
3. **动作节奏**：一步一验证，每步只做一个动作，动作后重新 `snapshot` 确认页面到达预期状态；元素引用失效立即重新 `snapshot`，不凭旧引用硬点；页面加载等目标元素出现或网络空闲，不靠固定等待猜测。
4. **输入方式**：输入文字使用 `type` 并设置 `slowly=true` 逐字输入（尤其客服聊天框、搜索框、表单），避免整段灌入触发风控或丢字；长文分段输入（每段 ≤30 字，段间 wait 400ms）；输入后先 `snapshot` 核对文本无误再发送或提交。
5. **多轮沟通与收尾标准**：用户要求与客服/对方沟通询问时，在同一回合内自主多轮推进（发送后 wait + `snapshot` 轮询等待回复，每 15–30 秒查一次，最长 5 分钟），直到拿到具体事实或对方明确拒绝再汇报；未经用户明确要求发送的聊天消息先拟好停下确认。登录、验证码、付款、注册、承诺或提供个人信息等敏感环节必须停下汇报；做完用中文简要汇报结论与依据，没核实到的不编。
<!-- END_OPENCLAW_BROWSER_PROTOCOL -->
"""
try:
    os.makedirs(os.path.dirname(AGENTS_MD), exist_ok=True)
    cur_md = open(AGENTS_MD, "r", encoding="utf-8").read() if os.path.exists(AGENTS_MD) else ""
    if PROTO_BEGIN not in cur_md:
        if cur_md and not cur_md.endswith("\n"):
            sep = "\n\n"
        elif cur_md and not cur_md.endswith("\n\n"):
            sep = "\n"
        else:
            sep = ""
        with open(AGENTS_MD, "w", encoding="utf-8") as f:
            f.write(cur_md + sep + BROWSER_PROTO)
        print("[SIDEBAR] 已将浏览器操控协议写入 /root/.openclaw/workspace/AGENTS.md（幂等，不污染聊天记录）")
except Exception as ex:
    print(f"[SIDEBAR] workspace/AGENTS.md 写入跳过（非致命）：{ex}")

with open(FP_FILE, "w", encoding="utf-8") as f:
    f.write(cur_fp + "\n")

active_names = [prov for prov, _, _ in reversed(filled)]
if not filled:
    print("KEY_SYNC_STATUS=未配置（请在 .env 填入 GEMINI_API_KEY / DEEPSEEK_API_KEY / OPENROUTER_API_KEY 后重新运行，无需手动改配置）")
elif fresh or changed_providers or (old_fp and cur_fp != old_fp):
    print("KEY_SYNC_STATUS=已更新（.env env 引用已同步生效：" + ", ".join(active_names) + "）")
else:
    print("KEY_SYNC_STATUS=未变（.env env 引用已生效：" + ", ".join(active_names) + "）")
PYEOF

'@
        $syncRes = Invoke-ContainerScript -Script $syncKeysScript -EchoStdOut
        if ($syncRes.ExitCode -ne 0 -or -not (Test-Path $cfg) -or (Get-Item $cfg).Length -eq 0) {
            Write-Host "❌ 配置初始化/Key 同步失败（exit=$($syncRes.ExitCode)）："
            if ($syncRes.StdErr) { Write-Host $syncRes.StdErr.Trim() }
            Write-Host "请查看上方输出或 $LogPath"
            $ExitCode = 1
            return
        }
        $syncLine = ($syncRes.StdOut -split "`n" | Where-Object { $_ -match "^KEY_SYNC_STATUS=" } | Select-Object -Last 1)
        if ($syncLine) { $KeySyncSummary = ($syncLine -replace "^KEY_SYNC_STATUS=", "").Trim() }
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
        $ModelSummary = "⚠️ 尚未配置默认模型（请编辑 .env 填入 GEMINI_API_KEY / DEEPSEEK_API_KEY / OPENROUTER_API_KEY 后直接双击 run.bat，无需手动改配置）"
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


    # --- 侧栏插件配对引导与自动批准（--setup-sidebar，Base64 无引号透传）---
    if ($SetupSidebar) {
        $setupSidebarScript = @'
python3 - <<'PYEOF'
import json, subprocess

SIDEBAR_EXT_ID = "dihoglbmnfbhcdkpeldbhdaidcoigjce"

def run_cli(args):
    return subprocess.run(["node", "/app/openclaw.mjs"] + args, capture_output=True, text=True)

def is_sidebar(item):
    name = str(item.get("displayName") or "").lower()
    origin = str(item.get("browserOrigin") or "").lower()
    return ("sidebar" in name) or (SIDEBAR_EXT_ID in origin)

p = run_cli(["devices", "list", "--json"])
idx = p.stdout.find("{")
if p.returncode != 0 or idx == -1:
    print("SIDEBAR_STATUS=查询设备列表失败，请确认网关已就绪")
    raise SystemExit(0)

d = json.loads(p.stdout[idx:])
pending_sb = [x for x in (d.get("pending", []) or []) if is_sidebar(x)]
paired_sb  = [x for x in (d.get("paired", []) or []) if is_sidebar(x)]

# Pending-first: always approve ALL pending Sidebar requests even if another same-name instance is already paired
if pending_sb:
    approved = 0
    failed = 0
    for item in pending_sb:
        rid = item.get("requestId") or item.get("id")
        name = item.get("displayName") or item.get("browserOrigin") or "OpenClaw Sidebar"
        if not rid:
            failed += 1
            continue
        ap = run_cli(["devices", "approve", str(rid)])
        if ap.returncode == 0:
            approved += 1
            print(f"[SIDEBAR] ✅ 已自动批准配对请求：{rid} ({name})")
        else:
            failed += 1
            err = (ap.stderr or ap.stdout or "").strip()
            print(f"[SIDEBAR] ⚠️ 批准配对请求失败：{rid} ({err})")
    if failed > 0:
        print(f"SIDEBAR_STATUS=⚠️ 待批准 Sidebar 请求 {len(pending_sb)} 个：已批准 {approved} 个，失败 {failed} 个")
    else:
        print(f"SIDEBAR_STATUS=✅ 已自动批准 {approved} 个待配对 OpenClaw Sidebar 请求（共 {len(paired_sb) + approved} 个已配对实例）")
elif paired_sb:
    print(f"SIDEBAR_STATUS=✅ 已配对（无待批准请求，已有 {len(paired_sb)} 个 OpenClaw Sidebar 实例，幂等跳过）")
else:
    print(r"SIDEBAR_STATUS=待连接（请在 Chrome/Edge 加载 openclaw-sidebar → ⚙ 填入 .env 令牌 → 再次执行 .\run.bat --setup-sidebar）")
PYEOF
'@
        $sbLf = $setupSidebarScript.Replace("`r`n", "`n")
        $sbB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($sbLf))
        $sbRes = Invoke-ProcessCapture -FileName "docker" -Arguments "compose exec -T jimi-agent-pro sh -c `"printf %s $sbB64 | base64 -d | sh`"" -EchoStdOut
        $sbLine = ($sbRes.StdOut -split "`n" | Where-Object { $_ -match "^SIDEBAR_STATUS=" } | Select-Object -Last 1)
        if ($sbLine) { $SidebarSummary = ($sbLine -replace "^SIDEBAR_STATUS=", "").Trim() }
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
    Write-Host "Key 同步   : $KeySyncSummary"
    Write-Host "模型状态   : $ModelSummary"
    Write-Host "持久化日志 : /var/log/openclaw/openclaw.log (Docker 卷 jimi-logs)"
    Write-Host "宿主机 SSH : $SshSummary"
    Write-Host "侧栏扩展   : $SidebarSummary"
    Write-Host "安装日志   : $LogPath"
    Write-Host "=================================================================="
    if ($TranscriptStarted) {
        try { Stop-Transcript | Out-Null } catch {}
    }
}

exit $ExitCode
