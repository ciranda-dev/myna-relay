# Myna relay

Your own relay for [Myna](https://myna.ciranda.dev), on a small server of yours: one command installs it, or one Docker Compose file runs it.

## What a relay is, and when you need one

Myna connects your devices **directly**, peer to peer. Some networks block direct connections between two devices: strict home routers, some mobile carriers, office networks that only let traffic out. When both of your devices sit on networks like these, they find each other but cannot connect, and Myna tells you so.

A relay is a server with a public address that passes the encrypted traffic between your devices when the direct path fails.

- It **cannot read your data** or pretend to be one of your devices: your devices keep their end-to-end encrypted connection through it.
- It **can see** which of your devices talk, when, and how much.
- It is **optional** and used only when the direct path fails. Most people never need one.
- It is **yours**: it runs on your server, and it lets in only the devices you list. Myna has no relay of its own and never sends your data through Ciranda.

## What you need

- A small Linux server with a public IPv4 address. The cheapest plan of most providers is enough: 1 GB of memory, about $4 to $5 a month. The relay itself uses little; up to 6 of your devices can use it, 4 pairs at a time.
- For the one-command install: Debian, Ubuntu or Fedora with systemd, on x86_64 or ARM64 (tested on Debian 13, Ubuntu 24.04 and Fedora 43). For Docker: any server with Docker and Docker Compose.
- Your devices' keys. On a computer that has your Myna account, run `myna relay show` in a terminal (`myna-app.myna relay show` if you installed the snap). It lists one key of 64 characters per device. Only these devices may use the relay. Myna's window shows the same keys, in **Settings > Devices > Show your devices' keys**, but in Myna 0.1.0 only once a relay is saved.

## Install with one command

Connect to your server (for example `ssh root@your-server`) and run, with your devices' keys at the end:

```sh
curl -fsSL https://raw.githubusercontent.com/ciranda-dev/myna-relay/main/install.sh | sudo bash -s -- KEY1 KEY2
```

Without keys at the end, it asks you to paste them. It takes a minute or two, then prints the line to paste in Myna:

```text
Your relay is running. In Myna, open Settings > Devices > Add your relay, and paste:

    203.0.113.10:443@6f1c...e93a
```

You can read the script before you run it: [install.sh](install.sh), or `curl -fsSLO https://raw.githubusercontent.com/ciranda-dev/myna-relay/main/install.sh`, then `sudo bash install.sh KEY1 KEY2`. It:

1. installs the relay, [kolo-node](https://github.com/ciranda-dev/kolo-node) v0.1.1 and its `relay` command. kolo-node publishes no ready-made binaries yet, so the script builds that exact version with Go from go.dev, checks Go's download against its published checksum, and Go checks every module it fetches against its public checksum database. Go is removed afterwards;
2. creates a system user and a locked-down systemd service, `myna-relay`, that starts with the server;
3. listens on UDP port 443 if it is free, or 7448 otherwise, and opens that port in ufw or firewalld when one is running. If your provider has its own firewall (a "firewall" or "security group" page), allow that UDP port there too;
4. lets only your devices' keys use the relay. The relay makes its own key once and keeps it, so the line for Myna never changes.

Run the same command again at any time: it keeps your key, port and devices.

## Or with Docker

```sh
git clone https://github.com/ciranda-dev/myna-relay.git
cd myna-relay
echo "MYNA_RELAY_ALLOW=KEY1 KEY2" > .env
docker compose up -d
docker compose logs relay
```

The log shows the same line to paste in Myna. The relay's key stays in the Docker volume `relay`, so the line stays the same as long as you keep that volume. The image is small, runs as a non-root user with a read-only file system, and is built for x86_64 and ARM64.

In `.env` you can also set `MYNA_RELAY_PORT` (443 by default; use 7448 if another program already uses UDP port 443) and `MYNA_RELAY_HOST` (the address or DNS name shown in the line; by default the relay asks Amazon's checkip service for your server's public address).

## Add it in Myna

In Myna, open **Settings > Devices > Add your relay**, paste the line and press **Test**. Do it on each device that cannot connect directly; once your devices are connected, Myna keeps the relay the same on all of them. Myna's guide has the details: [Your own relay](https://github.com/ciranda-dev/myna/blob/main/docs/relay.md).

## Add or remove a device

A new device needs its key on the list before it can link through the relay. Its link screen in Myna shows its key once you add the relay there.

```sh
sudo myna-relay allow KEY       # let a device use the relay
sudo myna-relay remove KEY      # stop a device from using it
sudo myna-relay status          # is it running, which devices, the line for Myna
sudo myna-relay line            # just the line
```

With Docker, change the keys in `.env` and run `docker compose up -d` again.

## Update

```sh
sudo myna-relay update
```

With Docker: `git pull` and `docker compose up -d --build`.

## Remove

```sh
sudo myna-relay uninstall           # keeps the relay's key and your device list, for a later install
sudo myna-relay uninstall --purge   # deletes everything
```

With Docker: `docker compose down`, and `docker compose down -v` to delete the key too.

## Details

| | |
|---|---|
| Program | `/usr/local/libexec/myna-relay/kolo-node`, run as `kolo-node relay -config /etc/myna-relay/config.json` |
| Settings | `/etc/myna-relay/`: `config.json`, `allow.txt` (your devices' keys), `host`, `relay.pub` (the relay's public key) |
| Relay key | `/var/lib/myna-relay/relay.key`, readable only by the `myna-relay` user |
| Logs | `journalctl -u myna-relay` (no addresses or keys of your devices) |
| Limits | 16 connections, 8 from one address, 4 relayed pairs, 64 KiB windows, at most 720 MB of memory |

The limits follow [kolo-relay's sizing guide](https://github.com/ciranda-dev/kolo-relay/blob/main/docs/limits.md). The relay runs on a Linux server because it needs a public address; your devices can be on macOS, Windows or Linux.

## Development

```sh
shellcheck install.sh test/run.sh
go vet ./... && go test ./...
test/run.sh            # end to end in Docker: Debian, Ubuntu, Fedora and Docker Compose
```

`test/run.sh` runs `install.sh` in systemd containers, then connects two [kolo-swarm](https://github.com/ciranda-dev/kolo-swarm) nodes that cannot reach each other directly through the relay, and checks that a key not on the list is refused; then the same with the Docker image.

## Help

For help or a question, write to support@ciranda.dev. For a bug or an idea, open an issue. For a security problem, see [SECURITY.md](SECURITY.md).

## License

[AGPL-3.0-only](LICENSE). kolo-node, which this installs, is MIT or Apache-2.0. The Capy and Myna names and logos are Ciranda's ([TRADEMARKS.md](TRADEMARKS.md)): a fork must use its own. Contributions are accepted under the [CLA](CLA.md).

---

Built by [Ciranda](https://ciranda.dev) · [LinkedIn](https://www.linkedin.com/company/cirandalabs) · [X](https://x.com/cirandalabs) · [Bluesky](https://bsky.app/profile/cirandalabs.bsky.social) · [YouTube](https://www.youtube.com/@cirandalabs) · [GitHub](https://github.com/ciranda-dev)
