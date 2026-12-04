# Updating rcld on this host

When the user asks to update the rcld service on this host, run:

```sh
cd /root/projects/remote-cl && make rcld && install server/rcld /usr/local/bin/rcld && systemd-run --on-active=3 systemctl restart rcld
```

The restart is scheduled three seconds after installation. This procedure applies to the systemd-managed rcld at `/usr/local/bin/rcld` on this host.
