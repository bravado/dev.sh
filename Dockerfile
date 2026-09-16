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

WORKDIR /home/app

ADD etc /etc

ADD usr /usr

RUN chown -R app:app /home/app

USER app

RUN mkdir -p /home/app/.local/share/mise
