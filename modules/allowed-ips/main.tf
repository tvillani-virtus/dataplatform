# Single source of truth for the VIRTUS public IP ranges allowed through
# service firewalls (storage, Key Vault, Databricks IP access lists, ...),
# e.g. for working in the Azure portal. Edit this list only.

locals {
  office_ranges = [
    "185.74.232.64/27",
    "5.148.1.232/29",
    "5.148.7.40/29",
    "167.98.209.0/29",
    "84.207.252.224/29",
    "83.244.205.248/29",
    "83.126.62.8/30",
    "83.126.60.36/30",
    "83.126.60.12/30",
    "31.221.106.16/29",
    "5.148.128.136/29",
    "84.207.254.240/29",
  ]

  # Single addresses inside Azure (13.87.x is Azure UK West).
  azure_hosted = [
    "13.87.88.49/32",
    "13.87.90.113/32",
    "13.87.93.175/32",
    "13.87.95.56/32",
    "20.0.229.97/32",
    "20.26.233.125/32",
    "20.49.130.93/32",
    "20.49.169.100/32",
    "20.50.110.9/32",
    "20.58.37.41/32",
    "20.68.146.37/32",
    "20.90.248.209/32",
    "20.108.185.244/32",
    "51.11.155.195/32",
    "51.104.229.42/32",
    "51.140.106.32/32",
    "51.142.244.25/32",
  ]

  cidrs = concat(local.office_ranges, local.azure_hosted)
}
