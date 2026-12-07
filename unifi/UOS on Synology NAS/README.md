# UniFi OS Server on Synology NAS

This guide describes how to run UniFi OS Server on Synology DSM using Container Manager (Docker Compose), including optional migration from a legacy self-hosted UniFi Network Controller.

The deployment uses the community-maintained [lemker/unifi-os-server](https://github.com/lemker/unifi-os-server) image. This is not an officially supported Ubiquiti Docker deployment.

## Prerequisites

- Synology NAS with Container Manager and Docker Compose support.
- Compatible CPU architecture and sufficient RAM and persistent storage for UniFi OS Server.
- Administrative access to DSM and optionally SSH.
- Working internet connectivity for cloud sign-in and updates.
- A backup of your existing controller, if migrating.

## 1. Prepare persistent storage

Enable SSH temporarily in DSM under **Control Panel → Terminal & SNMP**, connect to the NAS and run:

```bash
sudo -i
mkdir -p /volume1/docker/unifi-os-server
cd /volume1/docker/unifi-os-server
mkdir -p persistent var-log data srv var-lib-unifi var-lib-mongodb etc-rabbitmq-ssl
```

Adjust `/volume1` if your Docker shared folder resides on another volume. Keep these directories separate from the legacy controller's storage.

## 2. Prepare the macvlan network

The deployment used on my Synology NAS attaches UniFi OS Server to an existing external Docker macvlan network named `macvlan_net`. This gives the container its own LAN address and bypasses Docker bridge NAT, which caused outbound connectivity problems during my installation.

Inspect the existing network before deploying:

```bash
docker network inspect macvlan_net
```

If it does not exist, identify the correct LAN interface and gateway with `ip -4 addr` and `ip route`. Create the network only if no compatible network already exists. Example (adjust the interface, subnet and gateway):

```bash
docker network create -d macvlan \
  --subnet=192.168.2.0/24 \
  --gateway=192.168.2.1 \
  -o parent=eth0 macvlan_net
```

Synology may use `ovs_eth0`, `bond0` or another parent interface. Reserve the container address outside the DHCP pool and verify it is unused. If Docker reports `Pool overlaps`, inspect existing networks instead of creating a duplicate:

```bash
docker network inspect $(docker network ls -q) \
  --format '{{.Name}} | {{.Driver}} | {{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}}'
```

Reuse a compatible existing macvlan network; do not delete networks used by other containers. An external network is managed separately from the Compose project.

## 3. Docker Compose configuration

Create a Container Manager project named `unifi-os-server`, using `/docker/unifi-os-server` as its project directory. Alternatively, save the following as `docker-compose.yaml` in the directory created earlier.

This is the corrected YAML used on my NAS:

```yaml
services:
  unifi-os-server:
    image: ghcr.io/lemker/unifi-os-server:latest
    container_name: unifi-os-server
    hostname: unifi-os-server
    restart: unless-stopped

    cgroup: host

    cap_add:
      - NET_RAW
      - NET_ADMIN

    dns:
      - 1.1.1.1
      - 8.8.8.8

    environment:
      - UOS_SYSTEM_IP=192.168.2.25
      - HARDWARE_PLATFORM=synology
      - TZ=Europe/Amsterdam

    networks:
      unifi-lan:
        ipv4_address: 192.168.2.25

    tmpfs:
      - /run:exec
      - /run/lock
      - /tmp:exec
      - /var/lib/journal
      - /var/opt/unifi/tmp:size=64m

    volumes:
      - /sys/fs/cgroup:/sys/fs/cgroup:rw
      - /volume1/docker/unifi-os-server/persistent:/persistent
      - /volume1/docker/unifi-os-server/var-log:/var/log
      - /volume1/docker/unifi-os-server/data:/data
      - /volume1/docker/unifi-os-server/srv:/srv
      - /volume1/docker/unifi-os-server/var-lib-unifi:/var/lib/unifi
      - /volume1/docker/unifi-os-server/var-lib-mongodb:/var/lib/mongodb
      - /volume1/docker/unifi-os-server/etc-rabbitmq-ssl:/etc/rabbitmq/ssl

networks:
  unifi-lan:
    external: true
    name: macvlan_net
```

### Adapt the configuration to your network

| Setting | Value in my deployment | Purpose |
| --- | --- | --- |
| `ipv4_address` | `192.168.2.25` | Actual container LAN address |
| `UOS_SYSTEM_IP` | `192.168.2.25` | Advertised device inform host |
| External network | `macvlan_net` | Existing Docker macvlan network |
| `TZ` | `Europe/Amsterdam` | Time zone |

> **Important:** Keep `UOS_SYSTEM_IP` aligned with the reachable inform endpoint for your devices. In this deployment both the advertised inform host and the container LAN IP are `192.168.2.25`. When adapting the example, update both values together unless you deliberately use a separate reachable hostname or endpoint.

Use DNS resolvers permitted by your network. Adjust the storage paths and static IP to suit your NAS.

### Start UniFi OS Server

If migrating, export the legacy controller backup first (see section 4). In Container Manager, build and start the project, or use SSH:

```bash
cd /volume1/docker/unifi-os-server
docker compose config
docker compose pull
docker compose up -d
docker compose logs -f --tail=100
```

From another LAN device, open **https://192.168.2.25** and complete the initial setup wizard. A self-signed certificate warning may appear; verify the destination before proceeding.

### Why macvlan instead of bridge or host networking?

- Macvlan gives UniFi OS Server its own LAN IP, with native HTTPS on TCP 443 and device inform on TCP 8080. No Docker port mappings are required.
- The upstream bridge configuration uses `11443:443`, so port 11443 is the published host GUI port, not the native service port. Bridge networking normally uses Docker NAT; this was problematic in my installation.
- Host networking cannot remap ports and may conflict with DSM on TCP 443. Combining host networking with `NET_ADMIN` also exposes the host network stack to container-level administration.

Macvlan normally prevents direct communication between the NAS host and its macvlan container without an additional host-side interface. Test from another LAN device. Review LAN firewall policies and exposed services, since macvlan traffic may bypass the usual DSM firewall path. Do not expose the container directly to the internet.

## 4. Optional: migrate an existing Network Controller

1. In the legacy Network application, download a Network backup (`.unf`) from the Backups section under Settings. Record its Network version and device SSH credentials.
2. Retain the old container and all its data. Stop it and disable automatic restart before starting a replacement that uses the same IP and ports.
3. Initialize UniFi OS Server. Ensure its Network application version is equal to or newer than the version that created the backup.
4. Restore the `.unf` backup using the Network application's backup/restore settings (menu names vary by release). Complete any required OS account setup first.
5. Check sites, Wi-Fi networks, VLANs and device settings. Configure new OS-level accounts, remote access and backup settings as required; a Network backup is not a full UniFi OS backup.

### When the controller IP stays the same

Devices should normally reconnect to the restored controller through the existing inform endpoint on TCP 8080. Verify this before attempting to adopt or reset devices.

### When the controller IP changes

For example, when moving from `192.168.2.9` to `192.168.2.25` (assuming the container IP is also the reachable inform endpoint):

- Ensure `UOS_SYSTEM_IP` points to the new controller address (`192.168.2.25` in this example).
- Check the restored Network application's Inform Host override and correct any stale address.
- If both controllers can safely run simultaneously on distinct IPs without port conflicts, temporarily start the old controller and set its **Override Inform Host** to the new address. Allow devices to receive the updated configuration, then stop the old controller again.
- For remaining devices that support SSH, use their existing device SSH credentials:

```bash
ssh DEVICE_USER@DEVICE_IP
info
set-inform http://192.168.2.25:8080/inform
info
```

Do not factory-reset or forget devices as a first step. The original USW-Flex-Mini does not provide normal SSH access; use provisioning through the old controller where possible. DHCP Option 43 or discovery tools may assist adoption, but may not override an existing inform address. Reset and re-adopt only as a last resort.

A stable local DNS name such as `unifi.home.arpa` can simplify future migrations, provided all managed devices can resolve it.

## 5. Troubleshooting outbound connectivity

If the setup wizard reports no internet connection, test inside the container:

```bash
docker exec unifi-os-server ip route
docker exec unifi-os-server cat /etc/resolv.conf
docker exec unifi-os-server ping -c 3 1.1.1.1
docker exec unifi-os-server getent hosts account.ui.com
docker exec unifi-os-server curl -4 -Iv --connect-timeout 10 https://account.ui.com
docker exec unifi-os-server date -u
docker exec unifi-os-server systemctl --failed
```

A failed ping alone does not establish that HTTPS is blocked. If IP connectivity works but name resolution fails, consider explicitly configuring permitted DNS resolvers in Compose:

```yaml
    dns:
      - 1.1.1.1
      - 8.8.8.8
```

If both IP and HTTPS connectivity fail in bridge mode, inspect the NAS routing, forwarding and NAT rules:

```bash
sysctl net.ipv4.ip_forward
iptables -t nat -L POSTROUTING -n -v
iptables -L FORWARD -n -v
ip route
```

Check for subnet overlap and DSM firewall restrictions. Do not indiscriminately disable the firewall or modify host firewall rules. Compare connectivity with a separate test container on the same Docker network. Macvlan is an alternative if bridge networking cannot be made reliable.

Inspect internal service errors with:

```bash
docker exec unifi-os-server journalctl -b --no-pager -n 200
```

## 6. Validation and maintenance

- Confirm all devices are online and remain connected after a container restart.
- Verify Wi-Fi, VLANs, guest networks, and remote access if enabled.
- Check that automatic backups are configured and export a fresh backup.
- Restrict management ports to trusted networks; do not forward them directly to the internet.
- Review the security implications of writable host cgroups and additional capabilities.
- Back up persistent data before updating. Consider pinning a tested image tag or digest instead of using `latest` indefinitely.

To update the container:

```bash
docker compose pull
docker compose up -d
```

Review upstream release notes and validate operation after updates. Network application updates and container image updates are separate concerns.

## 7. Rollback

Stop the new server without deleting its persistent storage:

```bash
docker compose down
```

Restore the old container's previous restart policy and start it. For example, if it previously used `unless-stopped`:

```bash
docker update --restart=unless-stopped unifi-controller-1
docker start unifi-controller-1
```

If device inform addresses have changed, redirect devices back to the original controller as necessary. A rollback is not guaranteed after device firmware or configuration changes.

## References

- [Community Docker image and documentation](https://github.com/lemker/unifi-os-server)
- [Upstream Docker Compose](https://github.com/lemker/unifi-os-server/blob/main/docker-compose.yaml)
- [Ubiquiti: Self-Hosting UniFi](https://help.ui.com/hc/en-us/articles/34210126298775-Self-Hosting-UniFi)
- [Ubiquiti: Required Ports Reference](https://help.ui.com/hc/en-us/articles/218506997-Required-Ports-Reference)
- [Docker macvlan networking](https://docs.docker.com/engine/network/drivers/macvlan/)

**Note:** The main Compose example reproduces the configuration reported as used on my Synology NAS. Adapt it to your environment, verify that the inform address is reachable from your devices, and consult the current upstream documentation before deploying. The configuration has not been independently reproduced on another NAS.
