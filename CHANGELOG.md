# Changelog

## Unreleased

- `install.sh`: installs kolo-node v0.1.1's relay on Debian, Ubuntu or Fedora with systemd, as a hardened service with its own user, on UDP 443 or 7448, with the firewall opened in ufw or firewalld, only the listed device keys allowed, and prints the line for Myna. Installs the `myna-relay` tool: `allow`, `remove`, `status`, `line`, `update`, `uninstall`.
- Docker image (linux/amd64, linux/arm64, non-root, distroless) and `docker-compose.yml`, with the device keys in `MYNA_RELAY_ALLOW` and the relay key in a volume.
- End-to-end tests in Docker on Debian 13, Ubuntu 24.04 and Fedora 43 and with Docker Compose.
