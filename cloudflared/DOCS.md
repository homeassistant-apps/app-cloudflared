# Home Assistant App : Cloudflared

Cloudflared connects your Home Assistant Instance via a secure tunnel to a domain
or subdomain at Cloudflare. This allows you to expose your Home Assistant
instance and other services to the Internet without opening ports on your router.
Additionally, you can utilize Cloudflare Zero Trust to further secure your
connection.

## Disclaimer

Please make sure you comply with the
[Cloudflare Self-Serve Subscription Agreement][cloudflare-sssa] when using this
app.

## Initial setup

### Prerequisites

1. A domain name (e.g. example.com) using Cloudflare for DNS. If you don't have
   one see [Domain name and Cloudflare set up][how-tos].
   Please be aware that domains from **Freenom** do not work anymore, so you
   have to choose / migrate to another registrar.
1. If you have not done already, [activate Websockets in Cloudflare for your
   domain][cloudflare-websockets].
1. Decide between a local tunnel (managed by the app) or a remote tunnel
   (managed in Cloudflare's interface). [Learn more][app-remote-or-local].
1. This app should be [installed][app-installation] but not started yet.

After completing the prerequisites, proceed below based on the type of tunnel you
chose.

### Local tunnel app setup (recommended)

In the following steps a Cloudflare Tunnel will be automatically created by the
app to expose your Home Assistant instance.

If you only want to expose other services, you can leave `external_hostname`
empty and set `additional_hosts` as [described below](#configuration).

1. Configure the `HTTP server` in your Home Assistant settings as
   [described below](#http-server)
1. Set `external_hostname` app option to the domain/subdomain
   you want to use for remote access e.g. `ha.example.com`
1. Start the app (this will overwrite any existing DNS entries matching
   `external_hostname` or `additional_hosts`)
1. Paste the URL from the app logs in a new tab to authenticate with Cloudflare
   If login fails or does not produce a certificate, restart the app to get a
   new authorization link.
1. Access your Home Assistant via the remote URL without port e.g.
   `https://ha.example.com/`

A tunnel should now be listed in your Cloudflare Zero Trust dashboard.
Please review the additional configuration options below.
If the local tunnel credentials are missing, the app attempts to retrieve them
from Cloudflare before creating a new tunnel. This recovery requires a tunnel
created with cloudflared 2022.3.0 or later. It is also used when creating the
tunnel fails, in case Cloudflare created the tunnel before the error.
If the tunnel was deleted in the Cloudflare Zero Trust dashboard, the app
discards its credentials on the next start, creates a new tunnel and points the
DNS entries to it.

### Remote tunnel app setup (advanced)

In the following steps you will manually create a Cloudflare Tunnel in the Zero
Trust Dashboard and provide the token to the app.

1. Configure the `HTTP server` in your Home Assistant settings as
   [described below](#http-server)
1. Create a Cloudflare Tunnel in the Cloudflare Zero Trust dashboard following
   [this how-to][app-remote-tunnel]
1. Provide your [tunnel token][create-remote-managed-tunnel], preferably in
   the [tunnel token file](#tunnel-token-file-recommended)
   (routing is managed in Cloudflare; [`post_quantum`](#option-post_quantum),
   [`run_parameters`](#option-run_parameters) and
   [`log_level`](#option-log_level) still apply)
1. Start the app, check the logs to confirm everything went as
   expected
1. Access your Home Assistant via the remote URL without port e.g.
   `https://ha.example.com/`

Your tunnel should now be associated with the Cloudflared app. Routing changes,
such as public hostnames and their services, must be made in the Cloudflare
Zero Trust dashboard. If local routing options are also set, the app warns which
options it ignores; no option values are included in the warning.

## Configuration

Routing options below apply to the local tunnel setup. For remotely managed
tunnels, configure routing in Cloudflare. The `post_quantum`, `run_parameters`
and `log_level` options also apply to remotely managed tunnels; all other
options are ignored.

- [`external_hostname`](#option-external_hostname)
- [`additional_hosts`](#option-additional_hosts)
- [`tunnel_name`](#option-tunnel_name)
- [`catch_all_service`](#option-catch_all_service)
- [`nginx_proxy_manager`](#option-nginx_proxy_manager)
- [`use_builtin_proxy`](#option-use_builtin_proxy)
- [`tunnel_token`](#option-tunnel_token)
- [`post_quantum`](#option-post_quantum)
- [`run_parameters`](#option-run_parameters)
- [`log_level`](#option-log_level)

### Overview: App configuration

**Note**: _Remember to restart the app when the configuration is changed._

Example app configuration:

```yaml
external_hostname: ha.example.com
additional_hosts:
  - hostname: router.example.com
    service: http://192.168.1.1
  - hostname: website.example.com
    service: http://192.168.1.3:8080
```

**Note**: _This is just an example, don't copy and paste it! Create your own!_

### Option: `tunnel_token`

Use a tunnel token to connect to a remotely managed Cloudflare Tunnel. When a
token is set, routing is configured in Cloudflare; local routing options are
ignored. Post-quantum cryptography, run parameters and the log level still
apply.

The app looks for the token in this order:

1. The `tunnel_token` option in the app configuration, either as plain text or
   as a [Home Assistant secret](#home-assistant-secrets) reference.
1. The [tunnel token file](#tunnel-token-file-recommended) `tunnel_token` in
   the app's own configuration folder.

If neither is set, the app sets up a
[locally managed tunnel](#local-tunnel-app-setup-recommended). Existing
configurations keep working unchanged.

#### Tunnel token file (recommended)

The token file keeps the token out of the app configuration. The token is not
shown in the app's configuration page or returned by the Supervisor API, and it
is not stored in Home Assistant's `secrets.yaml`, which Home Assistant and
other apps can read. cloudflared reads the file itself, so the token is also
not in its environment variables or command-line arguments.

1. Open the app's own configuration folder. It is the folder whose name ends
   in `_cloudflared` inside `app_configs` (formerly `addon_configs`), for
   example in the `app_configs` share of the Samba share app or in
   `/app_configs` in the Terminal & SSH app. Inside the app, this folder is
   `/config`. Home Assistant creates it when the app starts, so start the app
   once if the folder does not exist yet.
1. Create a file named `tunnel_token`, without a file extension, and paste only
   the token into it. Leading and trailing spaces and line breaks are ignored.
1. If the `tunnel_token` option is set, remove it from the app configuration
   and save. The option takes precedence over the file.
1. Restart the app. The startup log should say
   `Using the tunnel token from /config/tunnel_token.`

To migrate from the `tunnel_token` option, copy the token from the app
configuration, from `secrets.yaml` or again from the Cloudflare Zero Trust
dashboard, follow the steps above and then delete the
`cloudflared_tunnel_token` entry from `secrets.yaml` if you used one. Old
backups still contain the token, so consider rotating it in the Cloudflare
Zero Trust dashboard afterwards; then save the new token in the file.

The app does not start if the file exists but cannot be used: if it is empty, a
folder or a broken link, or if it contains more than the token, such as the
whole `cloudflared service install` command. It also does not start if it finds
`tunnel_token.txt` instead, as created by Windows Notepad. This prevents a
silent fallback to a locally managed tunnel. To switch to a locally managed
tunnel, delete the file. If the `tunnel_token` option is also set, the app uses
the option and logs a warning that the file is ignored.

With the token file, cloudflared logs `Cannot determine default configuration
path` at startup. This is expected, because the app does not use a cloudflared
configuration file for remotely managed tunnels.

The token file is not encrypted. It is included in the app's backups, and in
full Home Assistant backups, so a restored backup keeps working. Apps that can
access all app configuration folders, such as Samba share or Terminal & SSH,
can read it. Never share its contents.

#### Home Assistant secrets

Alternatively, store the token in Home Assistant's top-level `secrets.yaml`
and reference it from the `tunnel_token` option. The current config directory
is `/homeassistant`; `/config` remains available as a compatibility path:

1. Make sure Home Assistant Supervisor is version **2026.09.3 or newer**.
   Supervisor versions 2025.09.2 through 2026.09.2 could save a resolved
   secret value instead of its reference.
1. Add the token to `/homeassistant/secrets.yaml` (or the compatibility path
   `/config/secrets.yaml`):

   ```yaml
   cloudflared_tunnel_token: "paste-your-tunnel-token-here"
   ```

1. Wait about one minute for Home Assistant to reload its secrets.
1. In the app's YAML configuration, set the token, save, and restart the app:

   ```yaml
   tunnel_token: "!secret cloudflared_tunnel_token"
   ```

   In YAML mode, the quotes around the `!secret` reference are optional. The
   startup log should say `Using tunnel_token from Home Assistant secrets.`

If you entered a secret reference while running Supervisor 2025.09.2 through
2026.09.2, update Supervisor and save the reference again. The old value may
already have been stored as plain text. Consider rotating the token in the
Cloudflare Zero Trust dashboard after migrating, especially if it has appeared
in a backup or issue report.

An `Unknown secret` error usually means the name is misspelled or Home
Assistant has not reloaded the new secret yet. An error that says the secret
is empty means the corresponding value in `secrets.yaml` is blank. A token
reference beginning with `!` must use the exact form `!secret <name>`.

Home Assistant secrets reduce accidental exposure; they are not encryption.
The resolved token is still available to the app at runtime and in
`/data/options.json` and backups. It is passed to cloudflared through the
`TUNNEL_TOKEN` environment variable rather than its command-line arguments.
The `secrets.yaml` file is also included in full Home Assistant backups.

When sharing configuration for support, a `!secret` reference is safe to
share, but never include the referenced value from `secrets.yaml`.

#### Plain text

You can also paste the token directly into the `tunnel_token` option. The app
then logs a notice recommending the tunnel token file.

### Option: `external_hostname`

Set the `external_hostname` option to the domain name or subdomain that you want
to use to access Home Assistant on.

This is optional, `additional_hosts` can be used instead to only expose other
services.

```yaml
external_hostname: ha.example.com
```

### Option: `additional_hosts`

You can use the internal reverse proxy of Cloudflare Tunnel to define additional
hosts next to Home Assistant. That way, you can use the tunnel to also access
other systems like a diskstation, router or anything else.

Like the `external_hostname` option used for Home Assistant, DNS entries will
be automatically created at Cloudflare. Each hostname can only be used once in
`external_hostname` and `additional_hosts`; otherwise the app does not start.

Add the (optional) `disableChunkedEncoding` option to a hostname, to disable
chunked transfer encoding. This is useful if you are running a WSGI server,
like Proxmox for example. Visit [Cloudflare Docs][disablechunkedencoding] for
further information.

You can also add `internalOnly: true` to a hostname to refuse requests for it
from Cloudflare with a 403 Forbidden. With `use_builtin_proxy` enabled, it stays
reachable from your local network, but its name is still public: it gets a DNS
record and, with automatic HTTPS, a certificate that is listed in public
certificate transparency logs. Without the proxy, or for a service that isn't
HTTP or HTTPS, no DNS entry is created for it.

Please find below an example entry for three additional hosts:

```yaml
additional_hosts:
  - hostname: router.example.com
    service: http://192.168.1.1
  - hostname: diskstation.example.com
    service: https://192.168.1.2:5001
  - hostname: website.example.com
    service: http://192.168.1.3:8080
    disableChunkedEncoding: true
```

**Note 1**: _If you delete a hostname from the list, it will not be served
anymore. Nevertheless, you should also manually delete the DNS entry from
Cloudflare since it can not be deleted by the app._

**Note 2**: _If you want to fully delete the additional_hosts option,
you have to add an empty array in the configuration as follows:_

```yaml
additional_hosts: []
```

### Option: `tunnel_name`

The `tunnel_name` option allows changing the tunnel name to something other
than the default of `homeassistant`.

**Note**: _The tunnel name needs to be unique in your Cloudflare account._

```yaml
tunnel_name: myHomeAssistant
```

### Option: `catch_all_service`

If you want to forward all requests from any hostnames not defined in the
`external_hostname` or the `additional_hosts`, you can use this option and
define a URL to forward to. For example, this can be used for reverse proxies.

**Note**: _If you want to use the HA app [Nginx Proxy Manager][nginx_proxy_manager]
as reverse proxy, set the flag `nginx_proxy_manager` ([see
below](#option-nginx_proxy_manager)) instead. The two options are mutually
exclusive; the app refuses to start if both are set._

```yaml
catch_all_service: http://192.168.1.100
```

**Note**: _This will still route your defined `external_hostname` to Home
Assistant as well as any potential `additional_hosts` to where you defined in
the config. Any other incoming traffic will be routed to the defined service._

In order to route hostnames through the tunnel, you have to create individual
CNAME records in Cloudflare for all of them, pointing to your `external_hostname`
or directly to the tunnel URL that you can get from the CNAME entry of
`external_hostname`.

Alternatively you can add a [wildcard DNS record](https://blog.cloudflare.com/wildcard-proxy-for-everyone/)
in Cloudflare by adding a CNAME record with `*` as name.

### Option: `nginx_proxy_manager`

If you want to use Cloudflare Tunnel with the app
[Nginx Proxy Manager][nginx_proxy_manager], you can do so by setting this option.
It will automatically set the catch_all_service to the internal URL of Nginx Proxy
Manager. Do not set `catch_all_service` at the same time; the two options are
mutually exclusive and the app refuses to start if both are set.

```yaml
nginx_proxy_manager: true
```

**Note**: _As with `catch_all_service`, this will still route your defined
`external_hostname` to Home Assistant as well as any potential
`additional_hosts` to where you defined in the config. Any other incoming
traffic will be routed to Nginx Proxy Manager._

In order to route hostnames through the tunnel, you have to create individual
CNAME records in Cloudflare for all of them, pointing to your `external_hostname`
or directly to the tunnel URL that you can get from the CNAME entry of
`external_hostname`.

Alternatively you can add a [wildcard DNS record](https://blog.cloudflare.com/wildcard-proxy-for-everyone/)
in Cloudflare by adding a CNAME record with `*` as name.

Finally, you have to set-up your proxy hosts in Nginx Proxy Manager and forward
them to wherever you like.

### Option: `use_builtin_proxy`

With this option, a built-in [Caddy](https://caddyserver.com/) proxy serves
Home Assistant and your additional hosts on your local network too, so the same
URLs work at home and away. The tunnel goes through the same proxy.

```yaml
use_builtin_proxy: true
```

**Note**: _This option is disabled by default, and it is ignored when a
[tunnel token](#option-tunnel_token) is set._

Only HTTP and HTTPS services are proxied. Services such as `ssh://` or `tcp://`,
`catch_all_service` and the hosts of the Nginx Proxy Manager app are not served
on your local network.

To use it on your local network:

1. In the app's _Configuration_ tab > _Network_, click _Show disabled ports_
   and set:
   - `443/tcp` to `443`, for HTTPS with automatic certificates
   - `80/tcp` to `80`, to redirect HTTP to HTTPS
   - `443/udp` to `443`, for HTTP/3

   Another app that uses these ports, such as Nginx Proxy Manager, has to free
   them first.

1. In your local DNS server, point the `external_hostname` and each `hostname`
   of `additional_hosts` to the local IP of Home Assistant. In OpenWrt this is
   _Network_ > _DHCP and DNS_ > _DNS Records_ > _Hostnames_; in AdGuard Home,
   _Filters_ > _DNS rewrites_.

1. Override the `HTTPS` DNS record of each of these hostnames too. Cloudflare
   publishes one with its own IP addresses and, on many domains, its
   [Encrypted Client Hello][ech] key. If your DNS server passes it through,
   browsers can fail on your local network with
   `ERR_ECH_FALLBACK_CERTIFICATE_INVALID`.

   With the [OpenWrt integration][ha-openwrt] 2.6.2 or later and OpenWrt 24.10
   or later, you can set both records from Home Assistant, in its DNS tab or with
   the `openwrt.set_dns_record` action. For the `HTTPS` record, set `alpn` to
   `h2` and `h3`, and `ipv4hint` to the local IP of Home Assistant.

**Warning**: _Requests from your local network don't pass through Cloudflare, so
Cloudflare Access and security rules don't apply to them. Don't forward these
ports on your router, and check that its firewall also blocks incoming IPv6
connections to them: either would publish every hostname to the internet,
including the `internalOnly` ones._

The certificates are validated through your tunnel, so Cloudflare Access or
security rules must not block `/.well-known/acme-challenge/`.

### Option: `post_quantum`

If you want Cloudflared to use post-quantum cryptography for the tunnel,
set this flag.

**Note**: _When `post_quantum` is set, cloudflared restricts itself to QUIC
transport for the tunnel connection. This might lead to problems for some users.
Also, it will only allow post-quantum hybrid key exchanges and not fall back to
a non post-quantum connection._

```yaml
post_quantum: true
```

### Option: `run_parameters`

You can add additional run parameters to the cloudflared daemon using this
parameter. Check the [Cloudflare documentation][cloudflare-run_parameter]
for all available parameters and their explanation.

Add each option as a separate list item in the form `--name=value`. Each item
is passed as one argument without shell splitting or wildcard expansion. For example,
`"--label=home assistant"` remains a single argument.

Valid parameters to add are:

- --edge-bind-address
- --edge-ip-version
- --grace-period
- --ha-connections
- --label
- --logfile
- --loglevel
- --pidfile
- --protocol
- --region
- --retries
- --tag

Use `--label` to give this connector a recognizable name in Cloudflare. This is
useful when multiple connectors run the same tunnel. The label does not change
the tunnel name or the app's internal hostname.

**Note**: _These parameters are added to the by default present parameters
"no-autoupdate" and "metrics". Additionally, for a locally managed
tunnel "origincert" and "config" are added, while remote managed tunnels get
their token through the `TUNNEL_TOKEN` environment variable or `--token-file`.
You cannot override these parameters with this option._

**Note**: _If you are using an option that requires a path, you can use /config
as root. Inside this app, /config is the app's own configuration folder, not
the Home Assistant configuration directory. This folder can be accessed, for
example, via the VS-code app via /app_configs._

```yaml
run_parameters:
  - "--label=cloudflared-homeassistant"
  - "--region=us"
  - "--protocol=http2"
  - "--loglevel=debug"
```

### Option: `log_level`

The `log_level` option controls the level of log output by the app and can
be changed to be more or less verbose, which might be useful when you are
dealing with an unknown issue.

**Note**: _`log_level` only affects messages from the app's own scripts. The
log level of Cloudflared itself is set separately with the `run_parameters`
option `--loglevel` (Cloudflared's default is `info`). For a locally managed
tunnel, `--loglevel` also applies to the Cloudflared commands the app runs
while setting up the tunnel._

```yaml
log_level: debug
```

Possible values are:

- `trace`: Show every detail, like all called internal functions.
- `debug`: Shows detailed debug information.
- `info`: Normal (usually) interesting events.
- `notice`: Normal but significant events.
- `warning`: Exceptional occurrences that are not errors.
- `error`: Runtime errors that do not require immediate action.
- `fatal`: Something went terribly wrong. App becomes unusable.

Please note that each level automatically includes log messages from a
more severe level, e.g., `debug` also shows `info` messages. By default,
the `log_level` is set to `info`, which is the recommended setting unless
you are troubleshooting.

Configuration reads omit Bashio's debug and trace payload dumps, even at
`log_level: trace`, to keep tunnel tokens and internal service configuration
out of startup logs. App trace messages and configuration-read errors remain
available. This does not redact output from the Cloudflared binary itself;
review logs before sharing them, especially when using `--loglevel=debug`.

## Home Assistant configuration

### HTTP server

Since Home Assistant blocks requests from proxies/reverse proxies, you need to
tell your instance to allow requests from the Cloudflared app.
The app runs locally, so HA has to trust the docker network.
In order to do so, add the following in the `HTTP server` section under
`Settings - System - Network`:

**Note**: _There is usually no need to adapt anything in these lines since the IP
range of the docker network is always the same._

- `Reverse proxy - Trust X-Forwarded-For`: true
- `Reverse proxy - Add trusted proxies`: 172.30.33.0/24 and
  fd0c:ac1e:2100::/48

On startup, the app checks these settings and warns if either requirement is
missing. Trusted proxy ranges that contain these networks, such as
`172.30.0.0/16`, also count. Home Assistant's stored HTTP settings take
precedence over `configuration.yaml`.

**If you are using non-standard hosting methods of HA (e.g. Proxmox), you
might have to add another IP(range) here. Check your HA logs
after attempting to connect to find the correct IP.**

Remember to restart Home Assistant after those changes.

## Watchdog

The app reports its health to Home Assistant every 30 seconds. It reports
itself unhealthy if the tunnel

- was connected before, but has been disconnected for more than 5 minutes, or
- has not connected within 1 hour after the app started. This leaves time for
  the first-time login.

Short outages are not reported, because Cloudflared reconnects by itself. The
logs show when the app becomes unhealthy and when it is healthy again.

Home Assistant only acts on this if you turn on the `Watchdog` toggle on the
app's `Info` tab. It is off by default. With the watchdog enabled, Home
Assistant restarts the app when it reports itself unhealthy 3 times in a row,
or when it stops unexpectedly.

Home Assistant limits these restarts. If the app keeps stopping right after it
starts, Home Assistant gives up and the app stays stopped until you start it
again. Restarts because of the health check do not reach this limit, because
the timeouts above keep them several minutes apart.

With [`use_builtin_proxy`](#option-use_builtin_proxy), local access depends on
the app staying up. While DNS lookups fail, the proxy keeps serving your local
network, but each restart by the watchdog interrupts it. If DNS still answers,
for example from a cache, while Cloudflare can't be reached, the app fails to
start, local access included.

## App Wiki

For more advanced [How-Tos][how-tos] and a [Troubleshooting Section][troubleshooting],
please visit the [App Wiki on GitHub][app-wiki].

## Authors & contributors

The original setup of this repository is by [Tobias Brenner][tobias].

For a full list of all authors and contributors,
check [the contributor's page][contributors].

## License

This app is licensed under the [MIT License][license].

[app-installation]: https://github.com/homeassistant-apps/app-cloudflared#installation
[app-remote-tunnel]: https://github.com/homeassistant-apps/app-cloudflared/wiki/How-tos#how-to-configure-remote-tunnels
[app-remote-or-local]: https://github.com/homeassistant-apps/app-cloudflared/wiki/How-tos#local-vs-remote-managed-tunnels
[app-wiki]: https://github.com/homeassistant-apps/app-cloudflared/wiki
[cloudflare-sssa]: https://www.cloudflare.com/en-gb/terms/
[cloudflare-run_parameter]: https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/configure-tunnels/tunnel-run-parameters/
[cloudflare-websockets]: https://developers.cloudflare.com/network/websockets/
[contributors]: https://github.com/homeassistant-apps/app-cloudflared/graphs/contributors
[how-tos]: https://github.com/homeassistant-apps/app-cloudflared/wiki/How-tos
[nginx_proxy_manager]: https://github.com/hassio-addons/addon-nginx-proxy-manager
[tobias]: https://github.com/homeassistant-apps
[troubleshooting]: https://github.com/homeassistant-apps/app-cloudflared/wiki/Troubleshooting
[disablechunkedencoding]: https://developers.cloudflare.com/cloudflare-one/connections/connect-apps/configuration/configuration-file/ingress#disablechunkedencoding
[ech]: https://developers.cloudflare.com/ssl/edge-certificates/ech/
[ha-openwrt]: https://github.com/FaserF/ha-openwrt
[create-remote-managed-tunnel]: https://developers.cloudflare.com/cloudflare-one/connections/connect-apps/install-and-setup/tunnel-guide/#1-create-a-tunnel
[license]: https://github.com/homeassistant-apps/app-cloudflared/blob/main/LICENSE.md
