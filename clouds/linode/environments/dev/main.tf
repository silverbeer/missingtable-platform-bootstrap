# =============================================================================
# LKE CLUSTER
# =============================================================================

# WARNING: changing k8s_version makes the provider recycle EVERY node
# (linode provider resource.go: HasChange("k8s_version") -> recycleLKECluster).
# With count = 1 that is a full outage. Bump the pool to count = 2 in a separate
# apply first, then change the version, then scale back. See decisions-log SB-1820.
resource "linode_lke_cluster" "main" {
  label       = "missingtable-dev"
  k8s_version = "1.36"
  region      = "us-east" # Newark, close to AWS us-east-2
  tags        = ["missing-table", "dev", "prod"]

  pool {
    type  = "g6-standard-2" # 2 vCPU, 4GB (equiv to DO s-2vcpu-4gb)
    count = 1
  }
}

# =============================================================================
# INGRESS CONTROLLER
# =============================================================================

resource "kubernetes_namespace_v1" "ingress_nginx" {
  metadata {
    name = "ingress-nginx"
  }

  depends_on = [linode_lke_cluster.main]
}

resource "helm_release" "ingress_nginx" {
  name       = "ingress-nginx"
  repository = "https://kubernetes.github.io/ingress-nginx"
  chart      = "ingress-nginx"
  namespace  = kubernetes_namespace_v1.ingress_nginx.metadata[0].name
  version    = "4.9.0"

  set {
    name  = "controller.service.type"
    value = "LoadBalancer"
  }

  depends_on = [kubernetes_namespace_v1.ingress_nginx]
}

# Data source to get ingress controller LoadBalancer IP
data "kubernetes_service_v1" "ingress_nginx" {
  metadata {
    name      = "ingress-nginx-controller"
    namespace = kubernetes_namespace_v1.ingress_nginx.metadata[0].name
  }

  depends_on = [helm_release.ingress_nginx]
}

# =============================================================================
# EXTERNAL SECRETS OPERATOR - Sync TLS certs from AWS Secrets Manager
# =============================================================================
resource "kubernetes_namespace_v1" "external_secrets" {
  metadata {
    name = "external-secrets"
  }

  depends_on = [linode_lke_cluster.main]
}

resource "helm_release" "external_secrets" {
  name       = "external-secrets"
  repository = "https://charts.external-secrets.io"
  chart      = "external-secrets"
  namespace  = kubernetes_namespace_v1.external_secrets.metadata[0].name
  version    = "0.9.11"

  set {
    name  = "provider.aws.region"
    value = "us-east-1"
  }

  set {
    name  = "installCRDs"
    value = true
  }

  depends_on = [kubernetes_namespace_v1.external_secrets]
}

# AWS credentials for External Secrets to read from Secrets Manager
resource "kubernetes_secret_v1" "aws_credentials" {
  metadata {
    name      = "aws-credentials"
    namespace = kubernetes_namespace_v1.external_secrets.metadata[0].name
  }

  data = {
    access-key-id     = var.aws_access_key_id
    secret-access-key = var.aws_secret_access_key
  }
}

resource "time_sleep" "wait_for_external_secrets" {
  depends_on      = [helm_release.external_secrets]
  create_duration = "30s"
}

# ClusterSecretStore - cluster-wide access to AWS Secrets Manager
resource "kubectl_manifest" "aws_secret_store" {
  yaml_body = <<YAML
    apiVersion: external-secrets.io/v1beta1
    kind: ClusterSecretStore
    metadata:
      name: aws-secrets-manager
    spec:
      provider:
        aws:
          service: SecretsManager
          region: us-east-2
          auth:
            secretRef:
              accessKeyIDSecretRef:
                name: aws-credentials
                namespace: external-secrets
                key: access-key-id
              secretAccessKeySecretRef:
                name: aws-credentials
                namespace: external-secrets
                key: secret-access-key
  YAML

  depends_on = [time_sleep.wait_for_external_secrets, kubernetes_secret_v1.aws_credentials]
}

# =============================================================================
# CERT-MANAGER - Automatic TLS certificate management via Let's Encrypt
# Replaces the previous Lambda → AWS Secrets Manager → ExternalSecret pipeline
# =============================================================================

resource "kubernetes_namespace_v1" "cert_manager" {
  metadata {
    name = "cert-manager"
  }

  depends_on = [linode_lke_cluster.main]
}

resource "helm_release" "cert_manager" {
  name       = "cert-manager"
  repository = "https://charts.jetstack.io"
  chart      = "cert-manager"
  namespace  = kubernetes_namespace_v1.cert_manager.metadata[0].name
  version    = "1.17.1"

  set {
    name  = "installCRDs"
    value = true
  }

  depends_on = [kubernetes_namespace_v1.cert_manager]
}

resource "time_sleep" "wait_for_cert_manager" {
  depends_on      = [helm_release.cert_manager]
  create_duration = "30s"
}

# ClusterIssuer - Let's Encrypt production with HTTP-01 via nginx ingress
resource "kubectl_manifest" "letsencrypt_cluster_issuer" {
  yaml_body = <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ${var.letsencrypt_email}
    privateKeySecretRef:
      name: letsencrypt-prod-key
    solvers:
      - http01:
          ingress:
            class: nginx
YAML

  depends_on = [time_sleep.wait_for_cert_manager]
}

# Certificate for missingtable.com (managed by cert-manager, auto-renews)
resource "kubectl_manifest" "missing_table_certificate" {
  yaml_body = <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: missing-table-tls
  namespace: missing-table
spec:
  secretName: missing-table-tls
  issuerRef:
    name: letsencrypt-prod
    kind: ClusterIssuer
  dnsNames:
    - missingtable.com
    - www.missingtable.com
    - api.missingtable.com
YAML

  depends_on = [kubectl_manifest.letsencrypt_cluster_issuer]
}

# =============================================================================
# EXTERNAL SECRET - Sync Missing Table app secrets (Supabase, database)
# =============================================================================
resource "kubectl_manifest" "missing_table_app_external_secret" {
  yaml_body = <<YAML
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: missing-table-app-secrets
  namespace: missing-table
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: aws-secrets-manager
    kind: ClusterSecretStore
  target:
    name: missing-table-secrets
  data:
    - secretKey: database-url
      remoteRef:
        key: missing-table-app-secrets
        property: database_url
    - secretKey: supabase-url
      remoteRef:
        key: missing-table-app-secrets
        property: supabase_url
    - secretKey: supabase-anon-key
      remoteRef:
        key: missing-table-app-secrets
        property: supabase_anon_key
    - secretKey: supabase-service-key
      remoteRef:
        key: missing-table-app-secrets
        property: supabase_service_key
    - secretKey: supabase-jwt-secret
      remoteRef:
        key: missing-table-app-secrets
        property: supabase_jwt_secret
    - secretKey: service-account-secret
      remoteRef:
        key: missing-table-app-secrets
        property: service_account_secret
    - secretKey: telegram-bot-token
      remoteRef:
        key: missing-table-app-secrets
        property: telegram_bot_token
    - secretKey: email-inbound-webhook-secret
      remoteRef:
        key: missing-table-app-secrets
        property: email_inbound_webhook_secret
    - secretKey: resend-api-key
      remoteRef:
        key: missing-table-app-secrets
        property: resend_api_key
    # VAPID keypair + subject for Web Push notifications (SB-50, SB-51).
    # vapid_public_key is non-secret but stored here for one-place lookup.
    # Populate the three properties in the AWS Secrets Manager
    # `missing-table-app-secrets` entry — see SB-50 ticket for the
    # generation command.
    - secretKey: vapid-public-key
      remoteRef:
        key: missing-table-app-secrets
        property: vapid_public_key
    - secretKey: vapid-private-key
      remoteRef:
        key: missing-table-app-secrets
        property: vapid_private_key
    - secretKey: vapid-subject
      remoteRef:
        key: missing-table-app-secrets
        property: vapid_subject
    # Cloudflare R2 — match photos (SB-31) and the Android APK (SB-313). These four
    # were added to the live ExternalSecret with `kubectl patch` on 2026-07-25 and
    # never reached this file, so an apply would have dropped them (codified in SB-1144).
    - secretKey: r2-account-id
      remoteRef:
        key: missing-table-app-secrets
        property: r2_account_id
    - secretKey: r2-access-key-id
      remoteRef:
        key: missing-table-app-secrets
        property: r2_access_key_id
    - secretKey: r2-secret-access-key
      remoteRef:
        key: missing-table-app-secrets
        property: r2_secret_access_key
    - secretKey: r2-bucket
      remoteRef:
        key: missing-table-app-secrets
        property: r2_bucket
    # Gemini API key for MT AI (SB-1144). Set with missing-table's
    # scripts/set-google-api-key-aws-secret.sh; the backend reads it as GOOGLE_API_KEY.
    - secretKey: google-api-key
      remoteRef:
        key: missing-table-app-secrets
        property: google_api_key
    # App Store Connect API key - TestFlight beta invites (SB-1314, SB-1414).
    # Set with missing-table's scripts/set-asc-aws-secret.sh BEFORE applying:
    # a mapped property missing from AWS fails the whole ExternalSecret sync.
    - secretKey: asc-key-id
      remoteRef:
        key: missing-table-app-secrets
        property: asc_key_id
    - secretKey: asc-issuer-id
      remoteRef:
        key: missing-table-app-secrets
        property: asc_issuer_id
    - secretKey: asc-private-key
      remoteRef:
        key: missing-table-app-secrets
        property: asc_private_key
    - secretKey: asc-external-group-id
      remoteRef:
        key: missing-table-app-secrets
        property: asc_external_group_id
    # FCM HTTP v1 service-account JSON - Android push (SB-1463, SB-1465).
    # Set with this repo's scripts/set-fcm-aws-secret.sh BEFORE applying:
    # a mapped property missing from AWS fails the whole ExternalSecret sync.
    - secretKey: fcm-service-account-json
      remoteRef:
        key: missing-table-app-secrets
        property: fcm_service_account_json
    # Bearer for sb-support-api (sb-agents on this cluster, SB-1570); the backend
    # reads it as MT_AI_SB_AGENTS_TOKEN. Set with sb-agents'
    # helm/sb-agents/set-aws-secret.sh BEFORE applying (see FCM note above).
    - secretKey: sb-agents-token
      remoteRef:
        key: missing-table-app-secrets
        property: sb_agents_api_token
    # Discord webhook for the MLS NEXT Fest scores channel, read by sb-notify
    # as SB_NOTIFY_DISCORD_FEST_WEBHOOK (SB-1853). Already in AWS SM; any new
    # sb-notify webhook must be added there BEFORE it is mapped here.
    - secretKey: sb-notify-discord-fest-webhook
      remoteRef:
        key: missing-table-app-secrets
        property: sb_notify_discord_fest_webhook
    # Slack #mt-admin-new-users webhook: new invite and app access requests,
    # read by sb-notify as SB_NOTIFY_SLACK_ADMIN_WEBHOOK (MT SB-1959). Already
    # in AWS SM (stored 2026-12-02).
    - secretKey: sb-notify-slack-admin-webhook
      remoteRef:
        key: missing-table-app-secrets
        property: sb_notify_slack_admin_webhook
    # Instagram posting (MT SB-2017/2018/2019). Already in AWS SM; the backend
    # reads them as INSTAGRAM_ACCESS_TOKEN / INSTAGRAM_USER_ID (optional refs).
    - secretKey: instagram-access-token
      remoteRef:
        key: missing-table-app-secrets
        property: instagram_access_token
    - secretKey: instagram-user-id
      remoteRef:
        key: missing-table-app-secrets
        property: instagram_user_id
YAML

  depends_on = [kubectl_manifest.aws_secret_store]
}

# =============================================================================
# EXTERNAL SECRET - GHCR Image Pull Credentials for missing-table
# =============================================================================
resource "kubectl_manifest" "missing_table_ghcr_external_secret" {
  yaml_body = <<YAML
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: missing-table-ghcr
  namespace: missing-table
spec:
  refreshInterval: 24h
  secretStoreRef:
    name: aws-secrets-manager
    kind: ClusterSecretStore
  target:
    name: missing-table-ghcr
    template:
      type: kubernetes.io/dockerconfigjson
      data:
        .dockerconfigjson: '{"auths":{"ghcr.io":{"username":"silverbeer","password":"{{ .ghcr_pat }}","auth":"{{ printf "silverbeer:%s" .ghcr_pat | b64enc }}"}}}'
  data:
    - secretKey: ghcr_pat
      remoteRef:
        key: missing-table-app-secrets
        property: ghcr_pat
YAML

  depends_on = [kubectl_manifest.aws_secret_store]
}

# Certificate for qualityplaybook.dev (managed by cert-manager, auto-renews)
resource "kubectl_manifest" "qualityplaybook_certificate" {
  yaml_body = <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: qualityplaybook-tls
  namespace: qualityplaybook
spec:
  secretName: qualityplaybook-tls
  issuerRef:
    name: letsencrypt-prod
    kind: ClusterIssuer
  dnsNames:
    - qualityplaybook.dev
    - www.qualityplaybook.dev
YAML

  depends_on = [kubernetes_namespace_v1.qualityplaybook, kubectl_manifest.letsencrypt_cluster_issuer]
}

resource "kubernetes_namespace_v1" "qualityplaybook" {
  metadata {
    name = "qualityplaybook"
  }

  depends_on = [linode_lke_cluster.main]
}

# =============================================================================
# MYRUNSTREAK - Frontend on Kubernetes via ArgoCD
# =============================================================================

resource "kubernetes_namespace_v1" "myrunstreak" {
  metadata {
    name = "myrunstreak"
  }

  depends_on = [linode_lke_cluster.main]
}

# The myrunstreak TLS Certificate and app ExternalSecret are not managed here:
# the myrunstreak Helm chart (ArgoCD app "myrunstreak", selfHeal on) owns them.
# cert-manager generates the Certificate from the chart's Ingress, and the chart's
# ExternalSecret carries more keys than this stack ever had. Both were removed
# from this stack in SB-1719 to stop the two owners overwriting each other.
# The namespace above and the ghcr pull secret below stay here.

resource "kubectl_manifest" "myrunstreak_ghcr_external_secret" {
  yaml_body = <<YAML
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: myrunstreak-ghcr
  namespace: myrunstreak
spec:
  refreshInterval: 24h
  secretStoreRef:
    name: aws-secrets-manager
    kind: ClusterSecretStore
  target:
    name: myrunstreak-ghcr
    template:
      type: kubernetes.io/dockerconfigjson
      data:
        .dockerconfigjson: '{"auths":{"ghcr.io":{"username":"silverbeer","password":"{{ .ghcr_pat }}","auth":"{{ printf "silverbeer:%s" .ghcr_pat | b64enc }}"}}}'
  data:
    - secretKey: ghcr_pat
      remoteRef:
        key: missing-table-app-secrets
        property: ghcr_pat
YAML

  depends_on = [kubectl_manifest.aws_secret_store, kubernetes_namespace_v1.myrunstreak]
}

resource "kubectl_manifest" "argocd_app_myrunstreak" {
  yaml_body = <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: myrunstreak
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/silverbeer/myrunstreak.run
    targetRevision: main
    path: helm/myrunstreak
    helm:
      valueFiles:
        - values.yaml
  destination:
    server: https://kubernetes.default.svc
    namespace: myrunstreak
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
YAML

  depends_on = [helm_release.argocd, kubernetes_namespace_v1.myrunstreak]
}

# sb-agents: MT app chat path (SB-1570). Chart, secrets (ESO) and pull secret
# live in the sb-agents repo; runbook docs/notes/deploy-lke.md there.
resource "kubectl_manifest" "argocd_app_sb_agents" {
  yaml_body = <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: sb-agents
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/silverbeer/sb-agents
    targetRevision: main
    path: helm/sb-agents
    helm:
      valueFiles:
        - values.yaml
  destination:
    server: https://kubernetes.default.svc
    namespace: sb-agents
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
YAML

  depends_on = [helm_release.argocd]
}

# =============================================================================
# MONITORING - Grafana Cloud Observability
# =============================================================================

resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    name = "monitoring"
  }

  depends_on = [linode_lke_cluster.main]
}

# Sync Grafana Cloud credentials from AWS Secrets Manager
#
# TODO(SB-1695): nothing reads the resulting `grafana-cloud-credentials`
# Secret. The k8s-monitoring release below takes its Grafana Cloud URLs,
# usernames and token straight from TF vars (var.grafana_cloud_*), and its only
# link to this resource is the depends_on ordering. Decide whether to switch the
# Alloy release to this Secret or drop it when the release moves to
# sb-observability (SB-1695). Left in place deliberately: removing it here
# would be a destroy in the Linode plan.
resource "kubectl_manifest" "grafana_cloud_external_secret" {
  yaml_body = <<YAML
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: grafana-cloud-credentials
  namespace: monitoring
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: aws-secrets-manager
    kind: ClusterSecretStore
  target:
    name: grafana-cloud-credentials
  data:
    - secretKey: prometheus-host
      remoteRef:
        key: grafana-cloud-credentials
        property: prometheus_endpoint
    - secretKey: prometheus-username
      remoteRef:
        key: grafana-cloud-credentials
        property: prometheus_username
    - secretKey: loki-host
      remoteRef:
        key: grafana-cloud-credentials
        property: loki_endpoint
    - secretKey: loki-username
      remoteRef:
        key: grafana-cloud-credentials
        property: loki_username
    - secretKey: access-token
      remoteRef:
        key: grafana-cloud-credentials
        property: access_token
YAML

  depends_on = [
    kubectl_manifest.aws_secret_store,
    kubernetes_namespace_v1.monitoring
  ]
}

# =============================================================================
# GRAFANA KUBERNETES MONITORING
# Deploys: Grafana Alloy, kube-state-metrics, node-exporter
# Sends metrics and logs to Grafana Cloud
# =============================================================================

resource "helm_release" "grafana_k8s_monitoring" {
  name       = "grafana-k8s-monitoring"
  repository = "https://grafana.github.io/helm-charts"
  chart      = "k8s-monitoring"
  namespace  = kubernetes_namespace_v1.monitoring.metadata[0].name
  version    = "2.0.6"

  depends_on = [kubectl_manifest.grafana_cloud_external_secret]

  # Using yamlencode() for type-safe YAML generation
  # Avoids issues like numbers being parsed as scientific notation
  values = [yamlencode({
    cluster = {
      name = "missingtable-dev-lke"
    }

    # Destinations - where to send telemetry
    destinations = [
      {
        name = "prometheus"
        type = "prometheus"
        url  = var.grafana_cloud_prometheus_url
        auth = {
          type     = "basic"
          username = var.grafana_cloud_prometheus_username
          password = var.grafana_cloud_access_token
        }
      },
      {
        name = "loki"
        type = "loki"
        url  = var.grafana_cloud_loki_url
        auth = {
          type     = "basic"
          username = var.grafana_cloud_loki_username
          password = var.grafana_cloud_access_token
        }
      }
    ]

    # Metrics collection
    clusterMetrics = { enabled = true }
    nodeMetrics    = { enabled = true }

    # Scrape application metrics from annotated pods. k8s-monitoring v2 matches
    # the k8s.grafana.com/* annotations (not prometheus.io/*), e.g.
    #   k8s.grafana.com/scrape: "true"
    #   k8s.grafana.com/metrics.portNumber: "8000"
    #   k8s.grafana.com/metrics.path: "/metrics"
    # The chart's discovery rules attach no namespace or pod label, so every
    # dashboard and alert filtering on namespace="missing-table" matched
    # nothing (SB-1720). Map them from the pod metadata here.
    annotationAutodiscovery = {
      enabled             = true
      namespaces          = ["missing-table", "qualityplaybook", "myrunstreak"]
      extraDiscoveryRules = <<-EOT
        rule {
          source_labels = ["__meta_kubernetes_namespace"]
          target_label  = "namespace"
        }
        rule {
          source_labels = ["__meta_kubernetes_pod_name"]
          target_label  = "pod"
        }
      EOT
    }

    # Log collection - only from our app namespaces
    podLogs = {
      enabled    = true
      namespaces = ["missing-table", "qualityplaybook", "myrunstreak", "monitoring"]

      # Drop noisy logs to save free tier quota
      extraLogProcessingStages = <<-EOT
        // Drop health check logs
        stage.drop {
          source      = ""
          expression  = ".*GET /health.*"
          drop_counter_reason = "health_check"
        }
        stage.drop {
          source      = ""
          expression  = ".*GET /healthz.*"
          drop_counter_reason = "health_check"
        }
        stage.drop {
          source      = ""
          expression  = ".*GET /ready.*"
          drop_counter_reason = "readiness_probe"
        }
        stage.drop {
          source      = ""
          expression  = ".*GET /livez.*"
          drop_counter_reason = "liveness_probe"
        }
        // Drop debug level logs
        stage.drop {
          source      = ""
          expression  = ".*level=debug.*"
          drop_counter_reason = "debug_logs"
        }
      EOT
    }

    # Cluster events (pod restarts, etc.)
    clusterEvents = { enabled = true }

    # Disable traces for now (defer for later)
    applicationObservability = { enabled = false }

    # Enable Alloy collectors
    alloy-metrics   = { enabled = true }
    alloy-logs      = { enabled = true }
    alloy-singleton = { enabled = true }
  })]
}

# Grafana dashboards, alert rules, contact points and the notification policy
# live in silverbeer/sb-observability (stacks/grafana-cloud) since SB-1693.
# This stack still ships the Alloy collectors above.

# =============================================================================
# ARGOCD - GitOps Continuous Delivery
# =============================================================================

resource "kubernetes_namespace_v1" "argocd" {
  metadata {
    name = "argocd"
  }

  depends_on = [linode_lke_cluster.main]
}

resource "helm_release" "argocd" {
  name       = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  namespace  = kubernetes_namespace_v1.argocd.metadata[0].name
  version    = "7.7.5"

  # Server configuration for ingress
  set {
    name  = "server.insecure"
    value = "true"
  }

  set {
    name  = "configs.params.server\\.insecure"
    value = "true"
  }

  depends_on = [kubernetes_namespace_v1.argocd]
}

# Ingress for ArgoCD UI
resource "kubectl_manifest" "argocd_ingress" {
  yaml_body = <<YAML
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: argocd-server-ingress
  namespace: argocd
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "true"
    nginx.ingress.kubernetes.io/backend-protocol: "HTTP"
spec:
  ingressClassName: nginx
  tls:
  - hosts:
    - argocd.missingtable.com
    secretName: argocd-tls
  rules:
  - host: argocd.missingtable.com
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: argocd-server
            port:
              number: 80
YAML

  depends_on = [helm_release.argocd]
}

# Certificate for ArgoCD (managed by cert-manager, auto-renews)
resource "kubectl_manifest" "argocd_certificate" {
  yaml_body = <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: argocd-tls
  namespace: argocd
spec:
  secretName: argocd-tls
  issuerRef:
    name: letsencrypt-prod
    kind: ClusterIssuer
  dnsNames:
    - argocd.missingtable.com
YAML

  depends_on = [helm_release.argocd, kubectl_manifest.letsencrypt_cluster_issuer]
}

# =============================================================================
# ARGOCD APPLICATIONS
# =============================================================================

resource "kubectl_manifest" "argocd_app_missing_table" {
  yaml_body = <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: missing-table
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/silverbeer/missing-table
    targetRevision: main
    path: helm/missing-table
    helm:
      valueFiles:
        - values-prod.yaml
  destination:
    server: https://kubernetes.default.svc
    namespace: missing-table
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
YAML

  depends_on = [helm_release.argocd]
}

resource "kubectl_manifest" "argocd_app_qualityplaybook" {
  yaml_body = <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: qualityplaybook
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/silverbeer/qualityplaybook.dev
    targetRevision: main
    path: helm/qualityplaybook
  destination:
    server: https://kubernetes.default.svc
    namespace: qualityplaybook
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
YAML

  depends_on = [helm_release.argocd]
}
