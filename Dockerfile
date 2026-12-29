# syntax=docker/dockerfile:1.7
# ==============================================================================
# 吉米·智驱 v1 (jimi-pro) — 原生优先、增强只做加法
# 原则：
#   1. 上游 OpenClaw 镜像原封不动：不删 extensions/docs，不打 dist 补丁，
#      不设 ENTRYPOINT/CMD，继承上游原生入口。首次空目录的 openclaw.json
#      由 run.sh / run.ps1 在启动前调用原生 `setup --baseline` 生成。
#   2. 本文件只叠加一层 core 工具，重依赖走可选工具包按需装。
#   3. 技能不进镜像：挂载/复制到 workspace/skills。
#   4. 版本号只有一个来源：.env 里的 IMAGE_TAG（compose / CI 显式传入，不设默认值防误编）。
#   5. 构建期通过 USE_CN_MIRROR 分流（本地=1 走国内源，GitHub Actions=0 走海外官方源）；
#      运行期 ENV 保持国内源供中国客户直接使用。
# ==============================================================================
ARG OPENCLAW_VER
ARG UPSTREAM_REGISTRY=ghcr.io
FROM ${UPSTREAM_REGISTRY}/openclaw/openclaw:${OPENCLAW_VER}

ARG USE_CN_MIRROR=1

USER root

ENV TZ=Asia/Shanghai \
    HF_ENDPOINT="https://hf-mirror.com" \
    PIP_BREAK_SYSTEM_PACKAGES=1 \
    PYTHONUNBUFFERED=1 \
    UV_INDEX_URL="https://mirrors.aliyun.com/pypi/simple/" \
    UV_CONCURRENT_DOWNLOADS=8 \
    UV_HTTP_TIMEOUT=120 \
    DEBIAN_FRONTEND=noninteractive

# --- core 系统工具（USE_CN_MIRROR=1 切中科大源；=0 走 Debian 官方源）----------
RUN export HTTP_PROXY= HTTPS_PROXY= http_proxy= https_proxy= && \
    if [ "${USE_CN_MIRROR}" = "1" ]; then \
      find /etc/apt/ -type f -exec sed -i -E "s@https?://(deb.debian.org|mirrors.aliyun.com|mirrors.tuna.tsinghua.edu.cn)@http://mirrors.ustc.edu.cn@g" {} + ; \
    fi && \
    apt-get -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=3 update && \
    apt-get -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=3 install -y --no-install-recommends \
    python3 python3-pip python3-venv \
    wget curl zip unzip jq procps openssh-client ca-certificates \
    ffmpeg imagemagick pandoc poppler-utils \
    libgl1 libglib2.0-0 shared-mime-info \
    fonts-noto-cjk fonts-noto-color-emoji fontconfig && \
    ln -sf /usr/bin/python3 /usr/bin/python && \
    fc-cache -f && \
    rm -rf /var/lib/apt/lists/*

# --- core Python 包（USE_CN_MIRROR=1 走阿里云；=0 走官方 PyPI）----------------
RUN export HTTP_PROXY= HTTPS_PROXY= http_proxy= https_proxy= && \
    if [ "${USE_CN_MIRROR}" = "1" ]; then \
      PYPI_URL="https://mirrors.aliyun.com/pypi/simple/"; \
    else \
      PYPI_URL="https://pypi.org/simple"; \
    fi && \
    pip3 install --no-cache-dir uv -i "${PYPI_URL}" --break-system-packages && \
    uv pip install --system --no-cache --break-system-packages \
    --index-url "${PYPI_URL}" \
    "pandas<3.0.0" numpy openpyxl xlsxwriter \
    python-docx python-pptx pdfplumber pymupdf pypdf \
    Pillow opencv-python-headless \
    requests httpx beautifulsoup4 lxml \
    yt-dlp edge-tts faster-whisper pydub soundfile \
    qrcode jinja2 python-dotenv loguru tqdm rich \
    duckdb polars pyarrow && \
    rm -rf /root/.cache

# --- DuckDB CLI + 即梦 CLI（非致命，失败跳过）--------------------------------
RUN raw_arch=$(dpkg --print-architecture) && \
    case "$raw_arch" in arm64) duck_arch="aarch64" ;; *) duck_arch="$raw_arch" ;; esac && \
    (wget -q --tries=3 --timeout=20 -O /tmp/duckdb.zip \
      "https://github.com/duckdb/duckdb/releases/download/v1.1.3/duckdb_cli-linux-${duck_arch}.zip" && \
     unzip -o /tmp/duckdb.zip -d /usr/local/bin && \
     chmod 0755 /usr/local/bin/duckdb) || echo "duckdb CLI 跳过" && \
    rm -f /tmp/duckdb.zip && \
    (export HTTP_PROXY= HTTPS_PROXY= http_proxy= https_proxy= && \
     curl --noproxy "*" --connect-timeout 15 --max-time 180 --retry 3 --retry-delay 3 -fsSL https://jimeng.jianying.com/cli | bash) \
     || echo "dreamina CLI 跳过（非致命）" && \
    if [ -f /root/.local/bin/dreamina ]; then \
      install -m 0755 /root/.local/bin/dreamina /usr/local/bin/dreamina && \
      ln -sf /usr/local/bin/dreamina /usr/local/bin/jimeng; \
    fi

# --- Antigravity CLI (agy)：原生 antigravity 插件驱动它，登录态在 .openclaw/agy
# 直接装到 /usr/local/bin（单份二进制，避免 /root/.local/bin 与 /usr/local/bin 重复占 700MB 及自更新分裂）
# 非致命：装不上只警告，构建不失败；装好后 agy 在 PATH 里供插件调用。
RUN (curl -fsSL --connect-timeout 15 --max-time 180 --retry 3 --retry-delay 3 https://antigravity.google/cli/install.sh | bash -s -- -d /usr/local/bin && \
     rm -f /root/.local/bin/agy /usr/local/bin/agy.*.old && \
     chmod 0755 /usr/local/bin/agy) \
     || echo "agy CLI 跳过（非致命，antigravity 通道暂不可用）"

# --- npm 走国内镜像：运行期装原生插件不卡 -------------------------------------
RUN npm config set registry https://registry.npmmirror.com --global 2>/dev/null || \
    printf "registry=https://registry.npmmirror.com/\n" > /etc/npmrc

# 工具脚本（随包走不进技能层）
COPY bin/ /usr/local/bin/
RUN for tool in xdg-open dreamina-safe video-qc whisper; do \
        if [ -f "/usr/local/bin/$tool" ]; then \
            sed -i 's/\r$//' "/usr/local/bin/$tool" && chmod 0755 "/usr/local/bin/$tool"; \
        fi; \
    done && \
    if [ -f /usr/local/bin/whisper ]; then \
        ln -sf /usr/local/bin/whisper /usr/local/bin/whisper-ctranslate2; \
    fi

# 不设 ENTRYPOINT/CMD：继承上游原生
#   ENTRYPOINT tini -s -- node /app/docker-entrypoint.mjs
#   CMD        node openclaw.mjs gateway
