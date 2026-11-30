# The local Mac window is the owner: only vsock and guest loopback reach local-proxy.conf. Drop whatever identity
# the caller sent. Each location then names the owner the way its upstream knows it (written by wizard-local-routes):
# Serve's routes like Tailscale Serve does (owner.conf), the Agent Service behind the shell port and the apps origin
# by its own owner list (shell-owner.conf, try-wizard#208).
# Host is set by each location (the shell and /apps/ keep the window's; Serve's routes follow $wz_serve_host).
proxy_set_header Forwarded "";
proxy_set_header X-Forwarded-For $wz_device_hop;
proxy_set_header X-Forwarded-Host "";
proxy_set_header X-Forwarded-Proto "";
proxy_set_header CF-Access-Jwt-Assertion "";
proxy_set_header CF-Connecting-IP "";
proxy_set_header Tailscale-User-Name "";
proxy_set_header Tailscale-User-Profile-Pic "";
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection $connection_upgrade;
