mock_provider "helm" {}
variables {
  ingress_ip = "192.0.2.10"
}
run "releases" {
  command = plan
  assert {
    condition     = var.context == "board-${var.env}" && var.monitoring == "monitoring-values-${var.env}.yaml"
    error_message = "The monitoring profile must match the kubeconfig context."
  }
}
