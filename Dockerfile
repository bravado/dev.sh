FROM registry.gitlab.com/bravado-hub/debian:trixie

USER root

ENV TERM=xterm-256color
ENV COLORTERM=truecolor
ENV LANG=C.UTF-8
ENV PUID=1000
ENV PGID=1000
ENV NPM_CONFIG_PREFIX=/home/app/.npm/global
ENV NPM_CONFIG_CACHE=/home/app/.npm/cache
ENV PATH=/home/app/.npm/global/bin:$PATH
ARG NODE_MAJOR=24

RUN apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bash \
      bubblewrap \
      build-essential \
      bzip2 \
      ca-certificates \
      coreutils \
      curl \
      fd-find \
      git \
      gnupg \
      htop \
      inetutils-telnet \
      iproute2 \
      iputils-ping \
      jq \
      less \
      neovim \
      openssh-client \
      procps \
      python-is-python3 \
      python3 \
      python3-pip \
      python3-venv \
      ripgrep \
      sudo \
      tar \
      tmux \
      trash-cli \
      unzip \
      vim \
      wget \
      xz-utils \
      yq \
      zip

RUN mkdir -p /etc/apt/keyrings && \
    curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg && \
    chmod 644 /etc/apt/keyrings/nodesource.gpg && \
    echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" > /etc/apt/sources.list.d/nodesource.list && \
    apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      nodejs && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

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

RUN mkdir -p /home/app/.local/share /home/app/.config
