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
# Nodes — derived from counts
#
# Names, AZs and static private IPs are generated in locals.tf:
#   node i of a role -> AZ (i-1) % az_count, IP <role subnet>.10 + floor((i-1)/az_count)
# With az_count = 3 that gives:
#   etcd-1..3 -> 10.30.0.10 / 10.30.4.10 / 10.30.8.10   (az0/az1/az2)
#   etcd-4    -> 10.30.0.11 (az0),  etcd-5 -> 10.30.4.11 (az1)
#   cp-1..3   -> 10.30.1.10 / 10.30.5.10 / 10.30.9.10 (with control_plane_count = 1 only cp-1 exists)
#   worker-N  -> 10.30.2.10 (az0), 10.30.6.10 (az1)
#
# Step 4 scale-up 3 -> 5 is literally `etcd_count = 5` (adds etcd-4/etcd-5);
# scale-down 5 -> 3 is `etcd_count = 3` (removes them).
#
# Cost deviations: control_plane_count = 1 (single control plane, no HA; 3 is
# the HA design) and 1 worker (the runbook lists 2); the gates adapt to the
# counts. Budget price/perf sizing: t3a.small for etcd (2 vCPU / 2 GiB) and
# t3a.medium for control plane and worker (2 vCPU / 4 GiB); all burstable with
# standard CPU credits. Quota: ap-southeast-2 Standard On-Demand is 24 vCPU;
# current 5 nodes = 10 vCPU, 3 CP = 14 vCPU, 5 etcd + 3 CP + 1 worker = 18 vCPU.
# -----------------------------------------------------------------------------

etcd_count          = 3
control_plane_count = 1
worker_count        = 1

etcd_instance_type          = "t3a.small"
etcd_volume_gb              = 20
control_plane_instance_type = "t3a.medium"
control_plane_volume_gb     = 30
worker_instance_type        = "t3a.medium"
worker_volume_gb            = 30
