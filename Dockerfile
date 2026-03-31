FROM registry.gitlab.com/bravado-hub/debian:bullseye

USER root

RUN export DEBIAN_FRONTEND=noninteractive && \
	curl -sL https://dl.yarnpkg.com/debian/pubkey.gpg | apt-key add - && \
	echo "deb https://dl.yarnpkg.com/debian/ stable main" > /etc/apt/sources.list.d/yarn.list && \
	curl -sL https://deb.nodesource.com/setup_24.x | bash - && \
	apt-get install -y --no-install-recommends graphviz nodejs vim yarn git tmux make && \
	apt-get clean && rm -rf /var/lib/apt/lists/* && rm -rf /tmp/*

USER app
