terraform {
  required_version = ">= 1.12, < 2"
  backend "http" {}
  required_providers {
    yandex = {
      source  = "yandex-cloud/yandex"
      version = "0.264.0"
    }
  }
}

# TF_VAR_folder_id, YC_CLOUD_ID и ключ авторизации задаются вне репозитория.
provider "yandex" { folder_id = var.folder_id }

