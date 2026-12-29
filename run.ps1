# 吉米·智驱 v1 — Windows 拉取 / 构建 / 启动（与 run.sh 同逻辑）
#   .\run.bat                  默认（客户模式）：拉取阿里云 ACR 镜像并启动
#   .\run.bat --build          本地构建模式
#   .\run.bat 2027.1.1         切换 .env IMAGE_TAG 为指定版本并升级
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

function Get-EnvValue([string]$Name) {
    $line = Get-Content .env -Encoding UTF8 | Where-Object { $_ -match "^$Name=" } | Select-Object -First 1
    if ($line) { return ($line -replace "^$Name=", "").Trim().Trim('"').Trim("'") }
    return ""
}

function Write-EnvUtf8NoBom([string[]]$Lines) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $path = Join-Path $PSScriptRoot ".env"
    [System.IO.File]::WriteAllText($path, ($Lines -join "`n") + "`n", $utf8NoBom)
}

# --- 首次运行自动初始化 .env 并生成独立网关令牌 ---
if (-not (Test-Path .env)) {
    Copy-Item .env.example .env
    $bytes = New-Object byte[] 24
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $token = -join ($bytes | ForEach-Object { $_.ToString("x2") })
    $lines = (Get-Content .env -Encoding UTF8) -replace "^OPENCLAW_GATEWAY_TOKEN=.*", "OPENCLAW_GATEWAY_TOKEN=$token"
    Write-EnvUtf8NoBom $lines
    Write-Host "已生成 .env 并自动填入随机 OPENCLAW_GATEWAY_TOKEN。"
    Write-Host "请编辑 .env 填写模型 API Key（如 GEMINI_API_KEY / DEEPSEEK_API_KEY）后重新运行 run.bat"
    exit 1
}

# --- 参数解析（--build 与版本号自由组合）---
$ForceBuild = $false
$NewVer = ""
foreach ($arg in $args) {
    if ($arg -match "^202[0-9]\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)?$") { $NewVer = $arg }
    elseif ($arg -eq "--build" -or $arg -eq "-b") { $ForceBuild = $true }
    else { Write-Host "未知参数：$arg"; Write-Host "用法：.\run.bat [--build] [2026.12.21]"; exit 1 }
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
    Write-Host "未检测到 Docker，请先安装并启动 Docker Desktop"; exit 1
}
docker info *> $null
if ($LASTEXITCODE -ne 0) { Write-Host "Docker 未运行，请先启动 Docker Desktop"; exit 1 }

# compose 里 ${HOME} / ${USER} 在 Windows 上默认不存在，显式补齐，
# 这样 /host 挂的是你的 Windows 用户目录，与 Mac 版同构满血。
$env:HOME = $env:USERPROFILE
$env:USER = $env:USERNAME

# --- 预建持久化目录 ---
foreach ($d in ".openclaw\agy\gemini", ".openclaw\agy\config", ".openclaw\agy\local",
               ".openclaw\ssh", "Materials", "bin", "skills") {
    New-Item -ItemType Directory -Force $d | Out-Null
}

# --- 首次启动若无 SSH 密钥：生成一对并打印手动授权命令（绝不自动改宿主机）---
$SshHint = $false
if (-not (Test-Path ".openclaw\ssh\id_ed25519") -and -not (Test-Path ".openclaw\ssh\id_rsa")) {
    if (Get-Command ssh-keygen -ErrorAction SilentlyContinue) {
        ssh-keygen -t ed25519 -N '""' -C "jimi-pro-container" -f ".openclaw\ssh\id_ed25519" | Out-Null
        $SshHint = $true
    } else {
        Write-Host "未找到 ssh-keygen（Windows 可选功能 OpenSSH 客户端），跳过 SSH 密钥生成"
    }
}

$Tag = Get-EnvValue "IMAGE_TAG"
if (-not $Tag) { Write-Host ".env 缺少 IMAGE_TAG"; exit 1 }
$env:IMAGE_TAG = $Tag
$Repo = Get-EnvValue "IMAGE_REPO"
if (-not $Repo) { $Repo = "jimi-agent-pro" }
$env:IMAGE_REPO = $Repo

if ($ForceBuild) {
    docker compose build
} elseif ($Repo -match "/") {
    docker compose pull
} else {
    docker image inspect "${Repo}:${Tag}" *> $null
    if ($LASTEXITCODE -eq 0) {
        # 本地已有镜像，直接进入首次配置生成与启动
    } else {
        Write-Host "未配置远程 IMAGE_REPO 且本地不存在镜像 ${Repo}:${Tag}。"
        Write-Host "客户使用：请在 .env 中填写阿里云 ACR 地址 IMAGE_REPO 后重试；本地构建：.\run.bat --build"
        exit 1
    }
}
if ($LASTEXITCODE -ne 0) { Write-Host "镜像准备失败，查看日志：docker compose logs -f"; exit 1 }

# --- 首次启动原生生成配置：空目录无 openclaw.json 时，启动前用镜像跑一次
#     上游原生 setup --baseline（已有配置绝不触碰），再正常 up ---
$cfg = ".openclaw\openclaw.json"
if (-not (Test-Path $cfg) -or (Get-Item $cfg).Length -eq 0) {
    Write-Host "首次启动：未发现 .openclaw/openclaw.json，调用原生 setup --baseline 生成基线配置..."
    docker compose run --rm --no-deps jimi-agent-pro node /app/openclaw.mjs setup --baseline
    if ($LASTEXITCODE -ne 0) { Write-Host "基线配置生成失败，查看日志：docker compose logs -f"; exit 1 }
}

docker compose up -d --no-build
if ($LASTEXITCODE -ne 0) { Write-Host "启动失败，查看日志：docker compose logs -f"; exit 1 }

Write-Host -NoNewline "等待网关就绪"
$Ready = $false
foreach ($i in 1..60) {
    try {
        $r = Invoke-WebRequest -Uri "http://127.0.0.1:18789/" -TimeoutSec 2 -UseBasicParsing
        if ($r.StatusCode -in 200, 301, 302, 401, 403) { $Ready = $true; break }
    } catch {
        if ($_.Exception.Response -and
            [int]$_.Exception.Response.StatusCode -in 200, 301, 302, 401, 403) {
            $Ready = $true; break
        }
    }
    $status = docker inspect --format "{{.State.Status}}" jimi-agent-pro 2>$null
    $restarts = 0
    $rRaw = docker inspect --format "{{.RestartCount}}" jimi-agent-pro 2>$null
    if ($rRaw -match "^\d+$") { $restarts = [int]$rRaw }
    if ($status -eq "exited" -or $status -eq "dead" -or ($status -eq "restarting" -and $restarts -ge 2)) {
        Write-Host "`n容器异常（status=$status, restarts=$restarts），最近日志："
        docker compose logs --tail 40
        exit 1
    }
    Start-Sleep 2
    Write-Host -NoNewline "."
}
if (-not $Ready) { Write-Host "`n等待超时，查看日志：docker compose logs -f"; exit 1 }
Write-Host " OK http://localhost:18789"

if ($SshHint) {
    $pub = Join-Path $PSScriptRoot ".openclaw\ssh\id_ed25519.pub"
    Write-Host ""
    Write-Host "=================================================================="
    Write-Host "已为本机生成独立 SSH 密钥对（公钥如下）："
    Get-Content $pub -Encoding UTF8
    Write-Host ""
    Write-Host "如需启用容器通过 SSH 控制宿主机，请确认后在本机 PowerShell 执行："
    Write-Host "New-Item -ItemType Directory -Force `$HOME\.ssh | Out-Null; Get-Content `"$pub`" | Add-Content `$HOME\.ssh\authorized_keys"
    Write-Host "（若本机账号是管理员且装了 OpenSSH 服务器，可能还要写入 C:\ProgramData\ssh\administrators_authorized_keys）"
    Write-Host "=================================================================="
}
