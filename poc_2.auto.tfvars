###############################################################################
# poc_2 — self-managed kubeadm + external etcd lab (Step 1)
#
# SINGLE SOURCE OF TRUTH for the whole stack.
#
# Terraform auto-loads this file, so `terraform plan` and `terraform apply` need
# no extra flags. The root module declares no defaults: every setting lives here.
#
# Values are validated by variables.tf and by the preconditions in compute.tf.
# Read those before changing the node map or the CIDR layout.
###############################################################################


# -----------------------------------------------------------------------------
# General
# -----------------------------------------------------------------------------

# Only ap-south-1 and ap-southeast-2 are permitted by the organization's
# Control Tower region-restriction control (us-east-1 is explicitly denied).
# Deployment region is ap-southeast-2 (Sydney): the Standard On-Demand vCPU
# quota was raised to 24 and the G/VT GPU quota (8 vCPU) for Step 5 is approved.
aws_region = "ap-southeast-2"

# Short prefix for resource names. NLB and target group names are capped at 32
# characters, so keep this short.
name_prefix = "poc2"

cluster_name = "poc-2-k8s"

# Step 2 target, pinned to 1.36.8 because Cilium 1.20.5 e2e-tests Kubernetes
# 1.33-1.36 only. Step 1 only records this in tags and outputs.
kubernetes_version = "1.36.8"

# Canonical Ubuntu 26.04 LTS, gp3 root volume.
node_ami_ssm_parameter = "/aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id"


# -----------------------------------------------------------------------------
# Tags — applied to every taggable resource via provider default_tags
# -----------------------------------------------------------------------------

tags = {
  Project     = "poc_2"
  Environment = "dev"
  Owner       = "kp"
  ManagedBy   = "terraform"
}


# -----------------------------------------------------------------------------
# Network
#
# 10.30.0.0/16 is deliberately distinct from poc_1's 10.20.0.0/16 so the stacks
# can be peered later without renumbering.
#
# Private subnets are /24s numbered az_index * 4 + role index:
#   etcd  az0/1/2 -> 10.30.0.0  / 10.30.4.0  / 10.30.8.0
#   cp    az0/1/2 -> 10.30.1.0  / 10.30.5.0  / 10.30.9.0
#   work  az0/1/2 -> 10.30.2.0  / 10.30.6.0  / 10.30.10.0
# Public subnets (NAT only) are 10.30.12.0, 10.30.13.0, 10.30.14.0.
# -----------------------------------------------------------------------------

vpc_name = "poc-2-vpc"
vpc_cidr = "10.30.0.0/16"
az_count = 3

# One NAT gateway keeps the lab cheap; set false for one NAT per AZ (HA, ~3x
# NAT cost). The single NAT is an egress-only failure domain.
single_nat_gateway = true

# VPC flow logs add CloudWatch ingestion/storage cost; off for the lab.
enable_flow_log = false

# SSM interface endpoints are unnecessary while the NAT provides egress. Each
# AZ creates three endpoints at roughly $0.0146/hour, so ~$32 per AZ per month.
enable_ssm_vpc_endpoints = false


# -----------------------------------------------------------------------------
# Nodes
#
# 3 dedicated external etcd members, 3 control planes, 2 standard workers.
# Instance types: t3.small for etcd (quorum members are tiny), t3.medium for
# control planes and workers (2 vCPU / 4 GiB — the same vCPU as t3.small, so
# the 16 vCPU Standard On-Demand quota is unaffected).
#
# Total: 8 nodes x 2 vCPU = 16 vCPU. The ap-southeast-2 Standard On-Demand
# quota is 24 vCPU, so the 16 vCPU baseline fits and Step 4 (20 vCPU with
# 5 etcd + 3 cp + 2 workers) fits as well.
#
# Static private IPs are .10 in each role subnet. They are the addresses Step 2
# bakes into the etcd certificates and the kubeadm configuration.
# -----------------------------------------------------------------------------

nodes = {
  etcd-1 = {
    role          = "etcd"
    az_index      = 0
    private_ip    = "10.30.0.10"
    instance_type = "t3.small"
    volume_gb     = 20
  }
  etcd-2 = {
    role          = "etcd"
    az_index      = 1
    private_ip    = "10.30.4.10"
    instance_type = "t3.small"
    volume_gb     = 20
  }
  etcd-3 = {
    role          = "etcd"
    az_index      = 2
    private_ip    = "10.30.8.10"
    instance_type = "t3.small"
    volume_gb     = 20
  }

  # Step 4A scale-up (3 -> 5 quorum). Delete these two entries for the 4C
  # 5 -> 3 scale-down. They add 4 vCPU (20 total); the ap-southeast-2 Standard
  # On-Demand quota is 24, so apply fits.
  etcd-4 = {
    role          = "etcd"
    az_index      = 0
    private_ip    = "10.30.0.11"
    instance_type = "t3.small"
    volume_gb     = 20
  }
  etcd-5 = {
    role          = "etcd"
    az_index      = 1
    private_ip    = "10.30.4.11"
    instance_type = "t3.small"
    volume_gb     = 20
  }

  cp-1 = {
    role          = "control-plane"
    az_index      = 0
    private_ip    = "10.30.1.10"
    instance_type = "t3.medium"
    volume_gb     = 30
  }
  cp-2 = {
    role          = "control-plane"
    az_index      = 1
    private_ip    = "10.30.5.10"
    instance_type = "t3.medium"
    volume_gb     = 30
  }
  cp-3 = {
    role          = "control-plane"
    az_index      = 2
    private_ip    = "10.30.9.10"
    instance_type = "t3.medium"
    volume_gb     = 30
  }

  worker-1 = {
    role          = "worker"
    az_index      = 0
    private_ip    = "10.30.2.10"
    instance_type = "t3.medium"
    volume_gb     = 30
  }
  worker-2 = {
    role          = "worker"
    az_index      = 1
    private_ip    = "10.30.6.10"
    instance_type = "t3.medium"
    volume_gb     = 30
  }
}
