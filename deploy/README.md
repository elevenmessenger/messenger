# Single-machine bootstrap

Reference systemd units for running the messenger behind the `lchat` router on one
box (see `docs/instance-router.md`). Until `lchat bootstrap` writes these itself,
install them by hand.

```sh
# 1. binary + dirs
scp lchat root@<box>:/opt/lchat/lchat
ssh root@<box> 'mkdir -p /opt/lchat /data && install -d -m0710 /run/lchat'

# 2. units + runtime dir (persist /run/lchat across reboots)
scp deploy/systemd/*.service root@<box>:/etc/systemd/system/
ssh root@<box> 'printf "d /run/lchat 0710 root root -\n" > /etc/tmpfiles.d/lchat.conf && systemctl daemon-reload'

# 3. start the router (binds :80 + :443, autocert HTTP-01)
ssh root@<box> 'systemctl enable --now lchat-router'

# 4. add an instance (mints token + env file, starts it, registers + reloads)
ssh root@<box> '/opt/lchat/lchat add-instance chat.example.com'
```

- `lchat-router.service` — the front door.
- `lchat@.service` — an instance template; `systemctl start lchat@<host>` (usually
  via `add-instance`) runs one instance on `/run/lchat/<host>.sock`, reading its
  token + config from `/data/<host>.env`.
- Runs as root here so it can bind :80/:443; for a non-root user add
  `AmbientCapabilities=CAP_NET_BIND_SERVICE` to the router unit and a dedicated
  `User=`/`Group=` with matching ownership on `/run/lchat` + `/data`.
