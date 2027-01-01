# Feeds the firewall of the sj-game and sj-tunnel networks on each client.
# Nomad renders the current game servers, clients and Prometheus address
# into this task's directory. The root service sj-firewall-feed on the host
# (bootstrap/nomad/roles/sj_firewall) reads that file, checks it and loads
# it. The container itself only waits: it has no network and no token.
# The job, group, task and file names must match the host's config.json.
job "sj-firewall" {
  datacenters = ["homelab"]
  namespace   = "default"
  type        = "system"

  meta {
    version = "2027-01-01"
  }

  group "feed" {
    task "feed" {
      driver = "docker"
      user   = "65534:65534"

      config {
        image           = "busybox:1.37.0"
        command         = "/bin/sh"
        args            = ["-c", "trap 'exit 0' TERM INT; while :; do sleep 3600 & wait $!; done"]
        network_mode    = "none"
        readonly_rootfs = true
        cap_drop        = ["all"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 16
      }

      # Entries of other jobs under the same service name are left out, and
      # so are IPv6 addresses. The host checks every line again.
      template {
        data        = <<EOF
{{- $o := `(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])` -}}
{{- $ip := printf `^%s(\.%s){3}$` $o $o -}}
sj-firewall 1
{{ range nomadService "scrapjack" -}}
{{- if and (eq .JobID "scrapjack") (regexMatch $ip .Address) -}}
game {{ .Address }}:{{ .Port }}
{{ end -}}
{{- end -}}
{{ range nomadService "node-exporter" -}}
{{- if and (eq .JobID "node-exporter") (regexMatch $ip .Address) -}}
client {{ .Address }}
{{ end -}}
{{- end -}}
{{ range nomadService "prometheus" -}}
{{- if and (eq .JobID "prometheus") (regexMatch $ip .Address) -}}
prometheus {{ .Address }}
{{ end -}}
{{- end -}}
end
EOF
        destination = "local/sj-firewall.feed"
        change_mode = "noop"
        perms       = "0644"

        wait {
          min = "200ms"
          max = "1s"
        }
      }

      resources {
        cpu    = 20
        memory = 16
      }
    }
  }
}
