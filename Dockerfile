FROM registry.gitlab.com/bravado-hub/debian:trixie

USER root

ENV TERM=xterm-256color
ENV COLORTERM=truecolor
ENV LANG=C.UTF-8
ENV PUID=1000
ENV PGID=1000
ENV MISE_DATA_DIR=/home/app/.local/share/mise
ENV MISE_CACHE_DIR=/home/app/.local/share/mise/cache
ENV PATH=/home/app/.local/share/mise/shims:$PATH

RUN apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      autoconf \
      bash \
      bison \
      bubblewrap \
      build-essential \
      bzip2 \
      ca-certificates \
      coreutils \
      curl \
      fd-find \
      gettext \
      git \
      gnupg \
      htop \
      inetutils-telnet \
      iproute2 \
      iputils-ping \
      jq \
      less \
      libcurl4-openssl-dev \
      libedit-dev \
      libgd-dev \
      libicu-dev \
      libjpeg-dev \
      libonig-dev \
      libpng-dev \
      libreadline-dev \
      libsqlite3-dev \
      libssl-dev \
      libxml2-dev \
      libxslt-dev \
      libzip-dev \
      neovim \
      openssh-client \
      pkg-config \
      procps \
      python-is-python3 \
      python3 \
      python3-pip \
      python3-venv \
      ripgrep \
      re2c \
      rsync \
      sudo \
      tar \
      tmux \
      trash-cli \
      unzip \
      util-linux \
      vim \
      wget \
      xz-utils \
      yq \
      zip \
      zlib1g-dev

ENV MISE_INSTALL_PATH=/usr/local/bin/mise

RUN curl https://mise.run | sh

RUN mkdir -p /etc/apt/keyrings && \
    curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg && \
    chmod 644 /etc/apt/keyrings/docker.gpg && \
    . /etc/os-release && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list && \
    apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      docker-ce-cli \
      docker-buildx-plugin \
      docker-compose-plugin && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Optional, pinned T3 Code CLI (no SSH daemon or host service).
ARG WITH_T3=false
RUN set -eu; if [ "$WITH_T3" = true ]; then \
      case "$(dpkg --print-architecture)" in \
        amd64) arch=x64; digest=bf4f5fb427ccc44d980f67884252febc8f34f5902ac07734c1cac2b2b33f332e ;; \
        arm64) arch=arm64; digest=16e3f22dcad0a3263d8c8908961ab085a7ccdfcbc69abd9400f262a7def0f931 ;; \
        *) echo "T3 supports amd64 and arm64" >&2; exit 1 ;; \
      esac; \
      curl -fsSL "https://github.com/pingdotgg/t3code/releases/download/v0.1.17/t3-0.1.17-linux-${arch}.tar.gz" -o /tmp/t3.tar.gz; \
      printf '%s  /tmp/t3.tar.gz\n' "$digest" | sha256sum -c -; \
      mkdir -p /opt/t3code /home/app/.t3-devsh; \
      tar -xzf /tmp/t3.tar.gz --strip-components=1 -C /opt/t3code; \
      rm /tmp/t3.tar.gz; \
      printf '#!/bin/sh\nexec /opt/t3code/t3 "$@"\n' >/usr/local/bin/t3; \
      chmod 755 /usr/local/bin/t3; \
      chmod 700 /home/app/.t3-devsh; \
      /usr/local/bin/t3 --version; \
    fi

WORKDIR /home/app

ADD etc /etc

ADD usr /usr

RUN chown -R app:app /home/app

USER app

RUN mkdir -p /home/app/.local/share/mise
