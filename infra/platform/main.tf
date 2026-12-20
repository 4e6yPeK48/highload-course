variable "env" { type = string }
variable "context" { type = string }
variable "monitoring" { type = string }
variable "ingress_ip" { type = string }

provider "helm" {
  kubernetes = {
    config_path    = pathexpand("~/.kube/config")
    config_context = var.context
  }
}

locals {
  prod    = var.env == "prod"
  istio   = "https://blob.istio.io/istio-release/charts"
  version = "1.32.1"
  spread = { for app in ["istiod", "istio-ingressgateway", "cnpg"] : app => local.prod ? [{
    maxSkew           = 1
    topologyKey       = "topology.kubernetes.io/zone"
    whenUnsatisfiable = "DoNotSchedule"
    nodeTaintsPolicy  = "Honor"
    labelSelector = {
      matchLabels = app == "cnpg" ? { "app.kubernetes.io/instance" = app } : { app = app }
    }
  }] : [] }
}

resource "helm_release" "base" {
  name             = "istio-base"
  repository       = local.istio
  chart            = "base"
  version          = local.version
  namespace        = "istio-system"
  create_namespace = true
}

resource "helm_release" "pilot" {
  depends_on       = [helm_release.base]
  name             = "istiod"
  repository       = local.istio
  chart            = "istiod"
  version          = local.version
  namespace        = "istio-system"
  create_namespace = true
  values = [yamlencode({
    autoscaleEnabled          = false
    replicaCount              = local.prod ? 3 : 1
    topologySpreadConstraints = local.spread.istiod
    resources                 = { requests = local.prod ? { cpu = "500m", memory = "1024Mi" } : { cpu = "250m", memory = "256Mi" } }
    meshConfig                = { defaultInboundHttpRetryPolicy = { attempts = 0 } }
    global                    = { proxy = { startupProbe = { enabled = true } } }
  })]
}

resource "helm_release" "gateway" {
  depends_on       = [helm_release.pilot]
  name             = "istio-ingressgateway"
  repository       = local.istio
  chart            = "gateway"
  version          = local.version
  namespace        = "istio-ingress"
  create_namespace = true
  values = [yamlencode({
    podAnnotations = {
      "prometheus.io/scrape" = "false"
      "sidecar.istio.io/statsHistogramBuckets" = jsonencode({
        istio = [0.5, 1, 5, 10, 25, 50, 100, 250, 500, 600, 1000, 2500, 5000, 10000, 30000, 60000, 300000, 600000, 1800000, 3600000]
      })
    }
    autoscaling               = { enabled = false }
    replicaCount              = local.prod ? 9 : 1
    topologySpreadConstraints = local.spread.istio-ingressgateway
    podDisruptionBudget       = local.prod ? { maxUnavailable = 1 } : {}
    resources = {
      requests = local.prod ? { cpu = "2", memory = "1024Mi" } : { cpu = "250m", memory = "256Mi" }
      limits   = { cpu = "4", memory = "2048Mi" }
    }
    service = {
      type                  = "LoadBalancer"
      loadBalancerIP        = var.ingress_ip
      externalTrafficPolicy = "Local"
      healthCheckNodePort   = 30444
      ports                 = [{ name = "https", port = 443, targetPort = 443, nodePort = 30443, protocol = "TCP" }]
    }
  })]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "82.4.0"
  namespace        = "monitoring"
  create_namespace = true
  values           = [file("${path.module}/${var.monitoring}")]
}

resource "helm_release" "postgres_operator" {
  name             = "cnpg"
  repository       = "https://cloudnative-pg.github.io/charts"
  chart            = "cloudnative-pg"
  version          = "0.27.1"
  namespace        = "cnpg-system"
  create_namespace = true
  values = [yamlencode({
    replicaCount              = local.prod ? 3 : 1
    topologySpreadConstraints = local.spread.cnpg
    resources                 = { requests = local.prod ? { cpu = "250m", memory = "256Mi" } : { cpu = "100m", memory = "128Mi" } }
  })]
}
