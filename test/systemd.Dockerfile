# A server with systemd as PID 1, for running install.sh as on a VPS. BASE is a Debian, Ubuntu or Fedora image.
ARG BASE
FROM ${BASE}
ARG EXTRA=""
ENV container=docker
RUN if command -v apt-get >/dev/null; then \
      apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd systemd-sysv dbus $EXTRA \
      && rm -rf /var/lib/apt/lists/*; \
    else \
      dnf install -y systemd $EXTRA && dnf clean all; \
    fi
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
