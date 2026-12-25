{
	# We don't use the admin API
	admin off
	# There is no need to persist the generate json configuration
	persist_config off
	# There is no need to attempt installing the root CA
	skip_install_trust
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
		# More friendly logging format than the default json
		format console
	}
}

# Used for communication between Cloudflared and Caddy
https://caddy.localhost {
  tls internal

	# Used to ensure Caddy is ready before starting Cloudflared
	respond /healthz 200

	respond 403
}

{{ if .ha_external_hostname }}
{{ .ha_external_hostname }} {
	@cloudflared remote_ip 127.0.0.1 ::1

	reverse_proxy @cloudflared {{ .ha_service_url }} {
		# https://developers.cloudflare.com/support/troubleshooting/restoring-visitor-ips/restoring-original-visitor-ips/#caddy
		header_up X-Forwarded-For {http.request.header.CF-Connecting-IP}
		# Routes here serve an app at the root of its hostname, so a client's URL
		# prefix is never right, and an app that understands X-Forwarded-Prefix
		# uses it as its cookie path. Only the Supervisor's ingress adds it.
		header_up -X-Forwarded-Prefix
		header_up -X-Ingress-Path
		{{ if hasPrefix "https://" .ha_service_url }}
		# Caddy would send the backend's own name, unlike cloudflared without the proxy
		header_up Host {hostport}
		transport http {
			tls_insecure_skip_verify
		}
		{{ end }}
	}

	reverse_proxy {{ .ha_service_url }} {
		header_up -X-Forwarded-Prefix
		header_up -X-Ingress-Path
		{{ if hasPrefix "https://" .ha_service_url }}
		header_up Host {hostport}
		transport http {
			tls_insecure_skip_verify
		}
		{{ end }}
	}
}
{{ end }}

{{ range $i, $e := .additional_hosts }}
{{ $e.hostname }} {
	@cloudflared remote_ip 127.0.0.1 ::1
	{{ if $e.internalOnly }}
	# Block connections from Cloudflared as service is internal only
	handle @cloudflared {
		respond 403
	}
	{{ else }}
	reverse_proxy @cloudflared {{ $e.service }} {
		header_up X-Forwarded-For {http.request.header.CF-Connecting-IP}
		header_up -X-Forwarded-Prefix
		header_up -X-Ingress-Path
		{{ if hasPrefix "https://" $e.service }}
		header_up Host {hostport}
		transport http {
			tls_insecure_skip_verify
		}
		{{ end }}
	}
	{{ end }}
	reverse_proxy {{ $e.service }} {
		header_up -X-Forwarded-Prefix
		header_up -X-Ingress-Path
		{{ if hasPrefix "https://" $e.service }}
		header_up Host {hostport}
		transport http {
			tls_insecure_skip_verify
		}
		{{ end }}
	}
}
{{ end }}
