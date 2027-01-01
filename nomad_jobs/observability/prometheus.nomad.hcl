job "prometheus" {
  datacenters = ["homelab"]
  namespace   = "default"

  meta {
    version = "2027-01-01-v2"
  }

  group "prometheus" {
    volume "prometheus-data" {
      type            = "csi"
      read_only       = false
      attachment_mode = "file-system"
      access_mode     = "single-node-writer"
      source          = "prometheus-tsdb"
    }

    network {
      mode = "bridge"
      port "http" {
        to     = 9090
        static = 9090
      }
    }

    task "prometheus" {
      driver = "docker"

      kill_timeout = "2m"

      config {
        image = "prom/prometheus:v3.14.0"

        args = [
          # Read in place. A bind mount of the single file would keep showing
          # the old content after Nomad replaces it.
          "--config.file=/local/prometheus.yml",
          # data/ keeps ext4 lost+found off the TSDB root; the mount stays /prometheus.
          "--storage.tsdb.path=/prometheus/data",
          "--storage.tsdb.retention.time=15d",
          "--web.enable-lifecycle"
        ]

        ports = ["http"]
      }

      volume_mount {
        volume      = "prometheus-data"
        destination = "/prometheus"
        read_only   = false
      }

      template {
        data = <<EOF
global:
  scrape_interval: 30s
  evaluation_interval: 30s

scrape_configs:
  - job_name: "nomad-server"
    metrics_path: "/v1/metrics"
    params:
      format: ["prometheus"]
    static_configs:
      - targets: ["192.168.68.65:4646"]
        labels:
          node: "pinode1"

  - job_name: "nomad-clients"
    metrics_path: "/v1/metrics"
    params:
      format: ["prometheus"]
    static_configs:
      - targets: ["192.168.68.51:4646"]
        labels:
          node: "pinode2"
      - targets: ["192.168.68.64:4646"]
        labels:
          node: "pinode3"
      - targets: ["192.168.68.52:4646"]
        labels:
          node: "pinode4"

  - job_name: "node-exporter"
    static_configs:
      - targets: ["192.168.68.51:9100"]
        labels:
          node: "pinode2"
      - targets: ["192.168.68.64:9100"]
        labels:
          node: "pinode3"
      - targets: ["192.168.68.52:9100"]
        labels:
          node: "pinode4"

  # Game servers answer /metrics only to direct requests. Entries that do
  # not fit are skipped, because a template error would stop this task.
{{- $o := `(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])` }}
{{- $ip := printf `^%s(\.%s){3}$` $o $o }}

  - job_name: "scrapjack"
    metrics_path: "/metrics"
    static_configs:
{{- range $s := nomadService "scrapjack" }}
{{- if and (eq $s.JobID "scrapjack") (regexMatch $ip $s.Address) (ge $s.Port 1) (le $s.Port 65535) }}
{{- range $s.Tags }}
{{- if regexMatch `^index=[0-7]$` . }}
      - targets: ["{{ $s.Address }}:{{ $s.Port }}"]
        labels:
          server: "{{ add 1 (parseInt (trimPrefix `index=` .)) }}"
{{- end }}
{{- end }}
{{- end }}
{{- end }}

  - job_name: "scrapjack-tunnel"
    metrics_path: "/metrics"
    static_configs:
{{- range nomadService "scrapjack-tunnel" }}
{{- if and (eq .JobID "scrapjack-tunnel") (regexMatch $ip .Address) (ge .Port 1) (le .Port 65535) }}
      - targets: ["{{ .Address }}:{{ .Port }}"]
{{- end }}
{{- end }}
EOF
        destination   = "local/prometheus.yml"
        perms         = "0644"
        change_mode   = "signal"
        change_signal = "SIGHUP"
      }

      resources {
        # Peak RSS is 124 MiB. memory_max keeps the old 512 MiB hard limit.
        cpu        = 500
        memory     = 256
        memory_max = 512
      }
    }

    service {
      name     = "prometheus"
      port     = "http"
      provider = "nomad"

      check {
        type     = "http"
        path     = "/-/healthy"
        interval = "10s"
        timeout  = "2s"
      }
    }
  }

  group "grafana" {
    volume "grafana-data" {
      type            = "csi"
      read_only       = false
      attachment_mode = "file-system"
      access_mode     = "single-node-writer"
      source          = "grafana-db"
    }

    network {
      mode = "bridge"
      port "http" {
        to     = 3000
        static = 3000
      }
    }

    task "grafana" {
      driver = "docker"

      config {
        image = "grafana/grafana:13.2.0"
        ports = ["http"]

        volumes = [
          "local/provisioning/datasources:/etc/grafana/provisioning/datasources:ro",
          "local/provisioning/dashboards:/etc/grafana/provisioning/dashboards:ro"
        ]
      }

      volume_mount {
        volume      = "grafana-data"
        destination = "/var/lib/grafana"
        read_only   = false
      }

      template {
        data = <<EOF
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    url: http://{{ range nomadService "prometheus" }}{{ .Address }}:{{ .Port }}{{ end }}
    isDefault: true
EOF
        destination = "local/provisioning/datasources/prometheus.yml"
      }

      template {
        data = <<EOF
apiVersion: 1
providers:
  - name: 'homelab'
    type: file
    disableDeletion: false
    updateIntervalSeconds: 30
    options:
      path: /etc/grafana/provisioning/dashboards
EOF
        destination = "local/provisioning/dashboards/provider.yml"
      }

      template {
        data            = file("grafana/dashboards/infrastructure.json")
        destination     = "local/provisioning/dashboards/infrastructure.json"
        left_delimiter  = "[["
        right_delimiter = "]]"
      }

      template {
        data            = file("grafana/dashboards/scrapjack.json")
        destination     = "local/provisioning/dashboards/scrapjack.json"
        left_delimiter  = "[["
        right_delimiter = "]]"
      }

      resources {
        # OOM-killed once when 512 MiB was the hard limit. Peak RSS was 497 MiB.
        cpu        = 300
        memory     = 512
        memory_max = 768
      }
    }

    service {
      name     = "grafana"
      port     = "http"
      provider = "nomad"

      check {
        type     = "http"
        path     = "/api/health"
        interval = "10s"
        timeout  = "2s"
      }
    }
  }
}
