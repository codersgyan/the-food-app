variable "domain" {
  description = "The API's domain. Its DNS zone must be on Cloudflare."
  type        = string
  default     = "food-api.sys0.in"
}

variable "cloudflare_zone" {
  description = "The Cloudflare zone the domain belongs to."
  type        = string
  default     = "sys0.in"
}

variable "region" {
  description = "The AWS region. ap-south-1 is Mumbai."
  type        = string
  default     = "ap-south-1"
}

variable "availability_zone" {
  description = "Every machine goes in the same zone, so the network between them is short and steady."
  type        = string
  default     = "ap-south-1a"
}

# The three machines of our design. They're small on purpose: the launch
# numbers are about 7 requests a second. Change them with TF_VAR_..., like
# TF_VAR_api_instance_type=c7g.large.

variable "proxy_instance_type" {
  description = "nginx: 1 ARM vCPU, 2 GB of memory."
  type        = string
  default     = "c7g.medium"
}

variable "api_instance_type" {
  description = "Our API server: 1 ARM vCPU, 2 GB of memory."
  type        = string
  default     = "c7g.medium"
}

variable "db_instance_type" {
  description = "Postgres: 1 ARM vCPU, 2 GB of memory. The launch data is about 200 MB, so it fits in memory."
  type        = string
  default     = "c7g.medium"
}

variable "runner_instance_type" {
  description = "The test runner: 8 ARM vCPUs, far more than the machines it tests, so it's never what slows a test down."
  type        = string
  default     = "c7g.2xlarge"
}

variable "disk_gb" {
  description = "Disk size for each machine. The first Docker build alone takes about 3 GB."
  type        = number
  default     = 20
}

variable "lifetime_hours" {
  description = "Each machine deletes itself after this many hours, in case make cloud-down never runs. The whole proof takes about 4."
  type        = number
  default     = 6
}
