# syntax=docker/dockerfile:1.7
# ==============================================================================
# 吉米·智驱 v1 (jimi-pro) — 原生优先、精简 Core、重依赖按需装
# 原则：
#   1. 上游 OpenClaw 镜像零侵入：不删 extensions/docs，不打 dist 补丁，不改 ENTRYPOINT/CMD。
#   2. 只补上游缺失且高频刚需的轻量工具；重型依赖移至 optional-packs.txt 按需安装。
#   3. 技能不进镜像，统一走挂载卷 .openclaw/workspace/skills。
#   4. 版本唯一来源：.env 的 IMAGE_TAG（构建期显式传入，无默认值防误编）。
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
    UV_INDEX_URL="https://mirrors.ustc.edu.cn/pypi/simple/" \
    UV_CONCURRENT_DOWNLOADS=8 \
    UV_HTTP_TIMEOUT=120 \
    DEBIAN_FRONTEND=noninteractive

# --- 1. 精简系统层（上游已自带 node/npm/python3/curl/git/ca-certificates）-------
# USE_CN_MIRROR=1 优先中科大 HTTPS → 清华 HTTPS → Debian 官方自动回退；禁用阿里 APT（限速 25KB/s）
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    export HTTP_PROXY= HTTPS_PROXY= http_proxy= https_proxy= && \
    APT_OPTS="-o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=5 -o Acquire::http::Pipeline-Depth=0 -o Acquire::https::Pipeline-Depth=0 -o Acquire::ForceIPv4=true" && \
    PKGS="python3-pip python3-venv zip unzip jq procps openssh-client ffmpeg fonts-wqy-microhei fontconfig" && \
    if [ "${USE_CN_MIRROR}" = "1" ]; then \
      MIRRORS="https://mirrors.ustc.edu.cn https://mirrors.tuna.tsinghua.edu.cn https://deb.debian.org"; \
    else \
      MIRRORS="https://deb.debian.org"; \
    fi && \
    INSTALLED=0 && \
    for M in $MIRRORS; do \
      echo ">>> Trying Debian APT mirror: $M" && \
      find /etc/apt/ -type f \( -name "*.list" -o -name "*.sources" \) -exec sed -i -E "s@https?://(deb.debian.org|mirrors.aliyun.com|mirrors.ustc.edu.cn|mirrors.tuna.tsinghua.edu.cn)@${M}@g" {} + && \
      if apt-get $APT_OPTS update && apt-get $APT_OPTS install -y --no-install-recommends $PKGS; then \
        INSTALLED=1 && break; \
      fi; \
      echo ">>> Mirror $M failed, trying next..."; \
    done && \
    [ "$INSTALLED" = "1" ] && \
    ln -sf /usr/bin/python3 /usr/bin/python && \
    fc-cache -f && \
    rm -rf /var/lib/apt/lists/*

# --- 2. 精简 Python Core（办公/数据/音视频刚需，其余走 optional-packs.txt）-----
RUN --mount=type=cache,target=/root/.cache/uv \
    export HTTP_PROXY= HTTPS_PROXY= http_proxy= https_proxy= && \
    if [ "${USE_CN_MIRROR}" = "1" ]; then \
      PYPI_URL="https://mirrors.ustc.edu.cn/pypi/simple/"; \
    else \
      PYPI_URL="https://pypi.org/simple"; \
    fi && \
    pip3 install --no-cache-dir uv -i "${PYPI_URL}" --break-system-packages && \
    uv pip install --system --break-system-packages --index-url "${PYPI_URL}" \
      "pandas<3.0.0" openpyxl duckdb \
      python-docx python-pptx pdfplumber Pillow \
      requests httpx beautifulsoup4 lxml \
      yt-dlp edge-tts faster-whisper \
      jinja2 python-dotenv qrcode rich

# --- 3. 业务 CLI：即梦 dreamina + Antigravity agy（均非致命，单份落盘 /usr/local/bin）
RUN (export HTTP_PROXY= HTTPS_PROXY= http_proxy= https_proxy= && \
     curl --noproxy "*" --connect-timeout 15 --max-time 180 --retry 3 --retry-delay 3 -fsSL https://jimeng.jianying.com/cli | bash && \
     if [ -f /root/.local/bin/dreamina ]; then \
       install -m 0755 /root/.local/bin/dreamina /usr/local/bin/dreamina && \
       rm -f /root/.local/bin/dreamina && \
       ln -sf /usr/local/bin/dreamina /usr/local/bin/jimeng; \
     fi) || echo "dreamina CLI 跳过（非致命）"

RUN (curl -fsSL --connect-timeout 15 --max-time 180 --retry 3 --retry-delay 3 https://antigravity.google/cli/install.sh | bash && \
     if [ -f /root/.local/bin/agy ]; then mv -f /root/.local/bin/agy /usr/local/bin/agy; fi && \
     rm -f /usr/local/bin/agy.*.old && \
     chmod 0755 /usr/local/bin/agy) || echo "agy CLI 跳过（非致命）"

# --- 4. npm 国内镜像 & 容器内置小工具脚本 --------------------------------------
RUN npm config set registry https://registry.npmmirror.com --global 2>/dev/null || \
    printf "registry=https://registry.npmmirror.com/\n" > /etc/npmrc

COPY bin/ /usr/local/bin/
RUN for tool in xdg-open dreamina-safe video-qc whisper; do \
      if [ -f "/usr/local/bin/$tool" ]; then \
        sed -i "s/\r$//" "/usr/local/bin/$tool" && chmod 0755 "/usr/local/bin/$tool"; \
      fi; \
    done && \
    [ -f /usr/local/bin/whisper ] && ln -sf /usr/local/bin/whisper /usr/local/bin/whisper-ctranslate2 || true
