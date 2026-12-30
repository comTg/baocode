ARG UBUNTU_VERSION=20.04
FROM ubuntu:${UBUNTU_VERSION}

ARG EDITION=standard
COPY install-tools.sh /tmp/install-release-tools.sh
RUN bash /tmp/install-release-tools.sh "$EDITION" \
    && rm /tmp/install-release-tools.sh \
    && rm -rf /var/lib/apt/lists/*
