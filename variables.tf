variable "aws_region" {
  description = "AWS region for every resource. Only ap-south-1 and ap-southeast-2 are permitted by the organization's Control Tower region-restriction control."
  type        = string

  validation {
    condition     = contains(["ap-south-1", "ap-southeast-2"], var.aws_region)
    error_message = "aws_region must be ap-south-1 or ap-southeast-2: other regions are denied by the organization's Control Tower region-restriction control."
  }
}

variable "name_prefix" {
  description = "Short prefix for resource names (NLB names are limited to 32 characters). Lowercase letters and digits only."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,14}$", var.name_prefix))
    error_message = "name_prefix must be 2-15 characters of lowercase letters and digits, starting with a letter."
  }
}

variable "cluster_name" {
  description = "Kubernetes cluster name. Used in resource names and in the kubernetes.io/cluster tags that Step 2 relies on."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]{0,36})[a-z0-9]$", var.cluster_name))
    error_message = "cluster_name must be 2-38 characters of lowercase letters, digits and hyphens, starting and ending with an alphanumeric character."
  }
}

variable "kubernetes_version" {
  description = "Kubernetes version the cluster targets in Step 2. Pinned to the 1.36 line because Cilium 1.20.5 e2e-tests Kubernetes 1.33-1.36; 1.37 is outside that matrix."
  type        = string

  validation {
    condition     = can(regex("^1\\.36(\\.[0-9]{1,2})?$", var.kubernetes_version))
    error_message = "kubernetes_version must be 1.36 or 1.36.<patch>, the Cilium 1.20.5-tested line for this stack."
  }
}

variable "node_ami_ssm_parameter" {
  description = "SSM public parameter that resolves to the node AMI id. The default value in poc_2.auto.tfvars is the Ubuntu 26.04 LTS gp3 image."
  type        = string

  validation {
    condition     = can(regex("^/aws/service/canonical/ubuntu/server/[0-9]{2}\\.04/stable/current/amd64/hvm/ebs-gp3/ami-id$", var.node_ami_ssm_parameter))
    error_message = "node_ami_ssm_parameter must be a Canonical Ubuntu LTS gp3 AMI parameter path, for example /aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id."
  }
}

# ------------------------------------------------------------------------------
# Network
# ------------------------------------------------------------------------------

variable "vpc_name" {
  description = "Name of the VPC, also used for its supporting resource names."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,30}[a-z0-9]$", var.vpc_name))
    error_message = "vpc_name must be 3-32 characters of lowercase letters, digits and hyphens, starting and ending with an alphanumeric character."
  }
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC. /16 to /20 inclusive: the layout carves /24 subnets out of it, so anything smaller than /20 cannot hold nine private and three public subnets."
  type        = string

  validation {
    condition     = can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/(1[6-9]|20)$", var.vpc_cidr)) && can(cidrhost(var.vpc_cidr, 0))
    error_message = "vpc_cidr must be a valid IPv4 CIDR with a prefix length between /16 and /20 (for example 10.30.0.0/16)."
  }
}

variable "az_count" {
  description = "Number of availability zones to spread subnets and nodes across. The NLB needs at least two."
  type        = number

  validation {
    condition     = contains([2, 3], var.az_count)
    error_message = "az_count must be 2 or 3."
  }
}

variable "single_nat_gateway" {
  description = "Use one NAT gateway for all private subnets (cheaper, single egress failure domain) instead of one per AZ."
  type        = bool
}

variable "enable_flow_log" {
  description = "Enable VPC flow logs to CloudWatch Logs. Adds CloudWatch ingestion and storage cost."
  type        = bool
}

variable "enable_ssm_vpc_endpoints" {
  description = "Create SSM, SSM Messages and EC2 Messages interface endpoints. Not required while the NAT gateway provides egress; costs roughly $32 per AZ per month."
  type        = bool
}

# ------------------------------------------------------------------------------
# Nodes
#
# Nodes are derived from counts in locals.tf: etcd-1..N, cp-1..N, worker-1..N.
# Node i of a role sits in AZ (i-1) % az_count and gets the static private IP
# <role subnet>.10 + floor((i-1)/az_count). With az_count = 3:
#   etcd-1..3 -> 10.30.0.10 / 10.30.4.10 / 10.30.8.10 (az0/1/2)
#   etcd-4    -> 10.30.0.11 (az0)     etcd-5 -> 10.30.4.11 (az1)
# Scaling the quorum is therefore just changing etcd_count.
# ------------------------------------------------------------------------------

variable "etcd_count" {
  description = "Number of dedicated external etcd members. 3 or 5 (odd quorum). 3 -> 5 adds etcd-4 (10.30.0.11, az0) and etcd-5 (10.30.4.11, az1); 5 -> 3 removes them."
  type        = number

  validation {
    condition     = contains([3, 5], var.etcd_count)
    error_message = "etcd_count must be 3 or 5."
  }
}

variable "control_plane_count" {
  description = "Number of control-plane nodes: 1 (single control plane, no HA) or 3 (HA, all are NLB targets)."
  type        = number

  validation {
    condition     = contains([1, 3], var.control_plane_count)
    error_message = "control_plane_count must be 1 or 3."
  }
}

variable "worker_count" {
  description = "Number of standard worker nodes: 1 or 2."
  type        = number

  validation {
    condition     = contains([1, 2], var.worker_count)
    error_message = "worker_count must be 1 or 2."
  }
}

variable "etcd_instance_type" {
  description = "Instance type for the etcd members (for example t3a.small)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9]*\\.[a-z0-9]+$", var.etcd_instance_type))
    error_message = "etcd_instance_type must look like t3a.small or m6i.large."
  }
}

variable "etcd_volume_gb" {
  description = "Root volume size in GB for each etcd member (20-100)."
  type        = number

  validation {
    condition     = var.etcd_volume_gb >= 20 && var.etcd_volume_gb <= 100
    error_message = "etcd_volume_gb must be between 20 and 100."
  }
}

variable "control_plane_instance_type" {
  description = "Instance type for the control-plane nodes (for example t3a.medium)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9]*\\.[a-z0-9]+$", var.control_plane_instance_type))
    error_message = "control_plane_instance_type must look like t3a.medium or m6i.large."
  }
}

variable "control_plane_volume_gb" {
  description = "Root volume size in GB for each control-plane node (20-100)."
  type        = number

  validation {
    condition     = var.control_plane_volume_gb >= 20 && var.control_plane_volume_gb <= 100
    error_message = "control_plane_volume_gb must be between 20 and 100."
  }
}

variable "worker_instance_type" {
  description = "Instance type for the worker nodes (for example t3a.medium)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9]*\\.[a-z0-9]+$", var.worker_instance_type))
    error_message = "worker_instance_type must look like t3a.medium or m6i.large."
  }
}

variable "worker_volume_gb" {
  description = "Root volume size in GB for each worker node (20-100)."
  type        = number

  validation {
    condition     = var.worker_volume_gb >= 20 && var.worker_volume_gb <= 100
    error_message = "worker_volume_gb must be between 20 and 100."
  }
}

# ------------------------------------------------------------------------------
# Tags
# ------------------------------------------------------------------------------

variable "tags" {
  description = "Tags applied to every taggable resource through the provider default_tags."
  type        = map(string)

  validation {
    condition     = length(var.tags) > 0 && alltrue([for k, _ in var.tags : can(regex("^[A-Za-z0-9 _.:/=+-]{1,128}$", k))])
    error_message = "tags must contain at least one entry and tag keys must be 1-128 characters using only letters, digits, spaces, and _ . : / = + - characters."
  }
}
