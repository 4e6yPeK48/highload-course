terraform {
  required_version = ">= 1.12, < 2"
  backend "http" {}
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
  }
}
