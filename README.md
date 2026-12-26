# NZ:P Headless Docker Setup

One re-runnable script that sets up a dedicated [Nazi Zombies: Portable](https://docs.nzp.gay/server/server-setup)
server in Docker on a headless Ubuntu Server, aimed at LAN play (including the Vita/3DS ports).

```
sudo ./nzp-server-setup.sh
```

It installs Docker (if missing), writes `/etc/nzp-server/nzp-server.conf`, builds the image,
starts the container, and installs a daily systemd timer that rebuilds the image on a fresh base,
checks GitHub for new NZ:P builds and restarts the container only when something changed.
You never need to redeploy the script to update.

## Engines
- `ENGINE=vril` (default): the engine used by the handheld ports. Plain Quake UDP protocol on port 26000.
  Clients must run the same NZ:P nightly build as the server.
- `ENGINE=fte`: the FTEQW dedicated server from the docs for desktop/web clients (UDP 27500 / WebSocket).

## Map rotation (vril, off by default)
Not all maps are stable, so rotation only uses maps you list. Set `ROTATION_ENABLED=1` in the conf and
edit `/var/lib/nzp-server/config/map-rotation.txt` (one map per line, `#` comments, applied live).
`ROTATION_ORDER=sequential|random`. When a game ends and the server empties, the engine restarts on the next map.

## Management
`sudo nzp-server status|logs|restart|stop|update|recreate` - edit the conf, then `recreate`.
Toggles: `AUTO_UPDATE`, `HOST_AUTO_UPDATE`, `OPEN_FIREWALL` (ufw, private LAN ranges only).

## Tested / not tested
Tested natively: updater download/verify/install/idempotence, headless server start, Quake server-info reply.
Rotation: supervisor relaunch tested with the real engine; the "players left" trigger tested against a stub server only.
Not tested: the Docker build/run, systemd timer, apt/Docker install steps, and real Vita/3DS clients.
Unofficial; not affiliated with the NZ:P team.
