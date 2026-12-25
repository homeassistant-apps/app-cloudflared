{
	# We don't use the admin API
	admin off
	# There is no need to persist the generate json configuration
	persist_config off
	# There is no need to attempt installing the root CA
	skip_install_trust
	# A response that never ends, like live logs, must not hold up a stop past
	# the 10 seconds that the Supervisor allows
	grace_period 1s
	servers {
		# cloudflared connects over loopback and names the visitor in this header
		trusted_proxies static 127.0.0.1/32 ::1/128
		client_ip_headers Cf-Connecting-Ip
	}
	{{ if not .auto_https }}
	# Disable automatic generation of Let's Encrypt certificates
	local_certs
	{{ else }}
	# Cloudflare terminates TLS in front of the tunnel, so the TLS-ALPN challenge
	# can never reach Caddy and only the HTTP one can pass
	cert_issuer acme {
		disable_tlsalpn_challenge
	}
	{{ end }}
	log {
		# More friendly logging format than the default json, without the request
		# headers and URI, which can carry secrets
		format filter {
			request>headers delete
			request>uri delete
			wrap console
		}
	}
}

# Used for communication between Cloudflared and Caddy
https://caddy.localhost {
  tls internal

	# Used to ensure Caddy is ready before starting Cloudflared
	respond /healthz 200

	respond 403
}

{{ define "proxy" }}
	# Only Cloudflare gets to send its headers, as an app may trust them for a login
	@lan not remote_ip 127.0.0.1 ::1
	request_header @lan -Cf-*

	reverse_proxy {{ . }} {
		header_up X-Forwarded-For {client_ip}
		# Each hostname serves its app at the root, so a URL prefix sent by the client
		# is never right. changedetection.io, for one, takes it as its cookie path
		# and keeps using it for later requests
		header_up -X-Forwarded-Prefix
		header_up -X-Ingress-Path
		{{ if hasPrefix "https://" (lower .) }}
		# Caddy would send the backend's own name, unlike cloudflared without the proxy
		header_up Host {hostport}
		transport http {
			tls_insecure_skip_verify
		}
		{{ end }}
	}
{{ end }}

{{ if .ha_external_hostname }}
{{ .ha_external_hostname }} {
	{{ template "proxy" .ha_service_url }}
}
{{ end }}

{{ range .additional_hosts }}
{{ .hostname }} {
	{{ if .internalOnly }}
	# Block connections from Cloudflared as service is internal only
	@cloudflared remote_ip 127.0.0.1 ::1
	handle @cloudflared {
		respond 403
	}
	{{ end }}
	{{ template "proxy" .service }}
}
{{ end }}
